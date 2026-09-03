#!/usr/bin/env bash
# core/worktree.sh — keep worktrees and clones inside the identity tree they
# belong to. Active only with ~/.config/agent-identity.env.
#   git [opts] worktree add [opts] <path> …  → <path> (resolved against the
#       command's target directory) must be in the SAME zone as the repo the
#       command runs in; a repo outside every zone has no policy.
#   git [opts] clone [opts] <url> [<dir>]    → the resulting directory must be in
#       the same zone as the session's directory; outside every zone (the
#       clone would fail closed on its first commit) it is denied too.
# Why: git identity follows the repo's .git location (includeIf gitdir:), so a
# worktree or clone under /tmp or ~/.cursor has NO identity and invites the
# "fixes" the identity guard exists to stop. `<repo>/.claude/worktrees/…` is
# inside the tree and therefore fine.
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }
hook_identity_available || { printf 'decision\tallow\n'; exit 0; }
deny() { printf 'decision\tdeny\nreason\t%s\n' "$1"; exit 0; }

view=$(hook_code_view "$cmd" | tr '\n' ';')
TOK='("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:];&|]+)'
unquote() { local t="$1"; t=${t#\"}; t=${t%\"}; t=${t#\'}; t=${t%\'}; printf '%s' "$t"; }
# resolve <path-token> <base> → canonical absolute path (missing tails allowed)
resolve() {
  local p; p=$(unquote "$1")
  case "$p" in '$HOME/'*) p="${HOME:-}/${p#\$HOME/}" ;; '${HOME}/'*) p="${HOME:-}/${p#\$\{HOME\}/}" ;; esac
  p=$(hook_expand_tilde "$p")
  case "$p" in /*) ;; *) p="$2/$p" ;; esac
  hook_realpath_or_raw "$p"
}

# ---------------------------------------------------------------- git worktree add
if hook_is_git_subcommand "$cmd" 'worktree[[:space:]]+add'; then
  args=$(printf '%s' "$view" | grep -oE "(^|[;&|(\`[:space:]])git[[:space:]]+${GIT_OPTS_RE}worktree[[:space:]]+add[[:space:]]+[^;&|]*" | head -1 | sed -E 's/.*worktree[[:space:]]+add[[:space:]]+//')
  base=$(hook_target_dir "$cmd" "$cwd" 'worktree')
  src=$(hook_zone_for_path "$base")
  path=""; skip=0
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$t" in
      -b|-B|--reason|--orphan) skip=1; continue ;;
      -*) continue ;;
    esac
    path="$t"; break
  done <<EOF
$(printf '%s' "$args" | grep -oE "$TOK")
EOF
  if [ -n "$path" ] && [ "$src" != unknown ]; then
    dst=$(resolve "$path" "$base"); dz=$(hook_zone_for_path "$dst")
    [ "$dz" = "$src" ] || deny "Blocked: worktree $dst would be outside the '$src' tree its repo lives in (git identity follows the repo location; a worktree under /tmp or ~/.cursor has none). Create it inside $(hook_zone_var "$src" ROOT) — e.g. a sibling directory or <repo>/.claude/worktrees/."
  fi
fi

# ---------------------------------------------------------------- git clone
if hook_is_git_subcommand "$cmd" 'clone'; then
  args=$(printf '%s' "$view" | grep -oE "(^|[;&|(\`[:space:]])git[[:space:]]+${GIT_OPTS_RE}clone[[:space:]]+[^;&|]*" | head -1 | sed -E 's/.*[[:space:]]clone[[:space:]]+//')
  base=$(hook_target_dir "$cmd" "$cwd" 'clone')
  src=$(hook_zone_for_path "$base")
  url=""; dir=""; skip=0
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    case "$t" in
      -b|--branch|--depth|-o|--origin|--reference|--reference-if-able|--separate-git-dir|--template|-c|--config|-j|--jobs|--filter|-u|--upload-pack|--shallow-since|--shallow-exclude) skip=1; continue ;;
      -*) continue ;;
    esac
    if [ -z "$url" ]; then url="$t"; else dir="$t"; break; fi
  done <<EOF
$(printf '%s' "$args" | grep -oE "$TOK")
EOF
  if [ -n "$url" ]; then
    if [ -z "$dir" ]; then
      name=$(unquote "$url"); name="${name%/}"; name="${name%.git}"; name="${name##*/}"; name="${name##*:}"
      dst=$(resolve "$name" "$base")
    else
      dst=$(resolve "$dir" "$base")
    fi
    dz=$(hook_zone_for_path "$dst")
    if [ "$dz" = unknown ]; then
      deny "Blocked: cloning into $dst would put the repo outside every identity tree — its first commit would fail with 'Author identity unknown'. Clone under the tree you are working in instead."
    elif [ "$src" != unknown ] && [ "$dz" != "$src" ]; then
      deny "Blocked: cloning into the '$dz' tree from a '$src' session. Start a session in that tree to work there."
    fi
  fi
fi

printf 'decision\tallow\n'
exit 0
