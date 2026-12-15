#!/usr/bin/env bash
# core/attribution.sh — deny `git commit` / `gh pr create|new|edit` whose text carries
# AI attribution, inline or inside a message file (-F/--file/--body-file/-t/
# --template). Markers: config/attribution-markers.txt (one list, both tools).
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }

# Gate 1: only commands that create/edit a commit or PR (quoted text and heredoc
# bodies are ignored for this test, so a heredoc that writes a file is not a commit).
is_target=0
hook_is_git_subcommand "$cmd" 'commit' && is_target=1
# `gh pr create|new|edit`, with any option words around `pr` (`gh pr -R o/r new`,
# `gh pr --title x create`). Tested on the raw command OR its
# command-substitution-masked form, as the publish gate does: a substitution
# with a blank in an option value (`-R $(echo o/r)`) is one word only when masked.
{ hook_is_gh_pr_subcommand "$cmd" '(create|new|edit)' \
    || hook_is_gh_pr_subcommand "$(hook_mask_cmdsubs "$cmd")" '(create|new|edit)'; } && is_target=1
[ "$is_target" = 1 ] || { printf 'decision\tallow\n'; exit 0; }

MARKERS="$AGENT_HOOKS_ROOT/config/attribution-markers.txt"
has_marker() {   # $1 lowercased text
  local pat
  [ -r "$MARKERS" ] || return 1
  while IFS= read -r pat || [ -n "$pat" ]; do
    case "$pat" in ''|'#'*) continue ;; esac
    printf '%s' "$1" | grep -Eq -- "$pat" && return 0
  done < "$MARKERS"
  return 1
}
msg='BLOCKED: commit/PR text contains AI attribution (Co-Authored-By trailer, "Generated with <tool>", Cursor/Claude footer). Strip it and retry — no-attribution is a standing rule.'

# Gate 2: markers in the command text itself.
lower=$(printf '%s' "$cmd" | tr '[:upper:]' '[:lower:]')
if has_marker "$lower"; then
  printf 'decision\tdeny\nreason\t%s\n' "$msg"; exit 0
fi

# Gate 3: markers inside message files. Normalise --flag=value to --flag value,
# then take the token after each message-file flag. Quoted paths with spaces
# truncate here — the resulting path will not exist and allows, which is the
# right failure mode for this hook.
files=$(printf '%s' "$cmd" \
  | sed -E 's/--(file|body-file|template)=/--\1 /g' \
  | tr -s '[:space:]' '\n' \
  | awk 'prev == "-F" || prev == "--file" || prev == "--body-file" || prev == "-t" || prev == "--template" { print } { prev = $0 }' 2>/dev/null) || files=""
if [ -n "$files" ]; then
  base=$(hook_target_dir "$cmd" "$cwd" 'commit')
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    f=${f#\"}; f=${f%\"}; f=${f#\'}; f=${f%\'}
    case "$f" in ''|-*) continue ;; esac
    f=$(hook_expand_tilde "$f")
    path="$f"
    [ -f "$path" ] || case "$f" in /*) ;; *) path="$base/$f" ;; esac
    [ -f "$path" ] && [ -r "$path" ] || continue
    flower=$(head -c 65536 "$path" 2>/dev/null | tr '[:upper:]' '[:lower:]') || continue
    if has_marker "$flower"; then
      printf 'decision\tdeny\nreason\t%s\n' "$msg (in message file $f)"; exit 0
    fi
  done <<EOF
$files
EOF
fi

printf 'decision\tallow\n'
exit 0
