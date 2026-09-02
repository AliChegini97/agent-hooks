#!/usr/bin/env bash
# core/secrets-read.sh — deny reads of credential paths (.env files, ~/.ssh,
# ~/.aws, gh/kube/docker/npm/pypi/claude/codex credential files). The list is
# config/secret-paths.txt, shared with the Claude permissions.deny mirror
# (docs/secret-paths-claude.md); `!entry` lines are exceptions that win over
# file-pattern entries (never over protected directories).
# A path is tested in three spellings so a symlink, a `..` segment or a
# nonexistent file under ~/.ssh cannot dodge the list: the kernel's view of the
# raw path (symlinks resolved before `..` applies), its lexical normalisation
# (works for missing files), and the realpath of that.
#
# Modes:
#   HOOK_FILE_PATH=<path>            → core protocol (decision/reason), one path
#   HOOK_FILE_PATHS=<newline list>   → batch: one line per path
#                                      `path<TAB>allow|deny<TAB>entry<TAB>exists(0|1)`
#                                      (used by core/secrets-shell.sh — one fork
#                                      for a whole command instead of one per token)
# Relative paths resolve against HOOK_CWD.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cwd="${HOOK_CWD:-$PWD}"

# ~, ~/x, $HOME, $HOME/x, ${HOME}, ${HOME}/x → $HOME[/x]  (hook_expand_tilde only knows ~)
expand_home() {
  local p="${1-}"
  case "$p" in
    '$HOME'|'${HOME}') p="${HOME:-}" ;;
    '$HOME/'*) p="${HOME:-}/${p#\$HOME/}" ;;
    '${HOME}/'*) p="${HOME:-}/${p#\$\{HOME\}/}" ;;
    *) p=$(hook_expand_tilde "$p") ;;
  esac
  printf '%s' "$p"
}
# Collapse `.`, `..`, empty segments and a trailing slash — purely lexical, no
# filesystem access, so it also works for paths that do not exist.
lexical_normalize() {
  local rest="${1-}" seg out=""
  while [ -n "$rest" ]; do
    seg="${rest%%/*}"
    if [ "$seg" = "$rest" ]; then rest=""; else rest="${rest#*/}"; fi
    case "$seg" in
      ''|'.') ;;
      '..') out="${out%/*}" ;;
      *) out="$out/$seg" ;;
    esac
  done
  printf '%s' "${out:-/}"
}
cwd=$(expand_home "$cwd"); cwd="${cwd%/}"

# match_entry <entry> <abs path>: entry syntax per config/secret-paths.txt.
# Glob characters in the entry are honoured by `case` (unquoted pattern).
match_entry() {
  local e="$1" p="$2" pat d
  case "$e" in
    '**/'*)
      pat="${e#\*\*/}"
      case "$pat" in
        */*) case "$p" in $pat|*/$pat) return 0 ;; esac ;;   # multi-segment suffix
        *)   case "${p##*/}" in $pat) return 0 ;; esac ;;     # basename
      esac ;;
    *'/**')
      d="${e%/\*\*}"
      case "$p" in $d|$d/*) return 0 ;; esac ;;
    *)
      case "$p" in $e) return 0 ;; esac ;;
  esac
  return 1
}
home_real=$(realpath -q "${HOME:-/nonexistent}" 2>/dev/null) || home_real=""
CANDIDATES=""
# match_any <entry>: entry (tilde-expanded, plus the realpath($HOME) spelling
# when $HOME is itself a symlink) against every candidate spelling of the path.
match_any() {
  local e="$1" variants v c
  variants=$(expand_home "$e")
  case "$e" in '~/'*) [ -n "$home_real" ] && [ "$home_real" != "${HOME:-}" ] && variants="$variants
$home_real/${e#\~/}" ;; esac
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      match_entry "$v" "$c" && return 0
    done <<EOC
$CANDIDATES
EOC
  done <<EOV
$variants
EOV
  return 1
}

LIST="$AGENT_HOOKS_ROOT/config/secret-paths.txt"
if [ -r "$LIST" ]; then
  entries=$(cat "$LIST" 2>/dev/null)
else
  # List unreadable: fall back to the original hook's hardcoded surfaces rather
  # than silently allowing everything.
  entries='**/.env
**/.env.*
!**/.env.example
!**/.env.sample
!**/.env.template
~/.ssh/**
~/.aws/**'
fi

# decide <path> → "allow|deny<TAB>entry<TAB>exists"
decide() {
  local raw lex canon canon_raw line exists=0
  raw=$(expand_home "${1-}"); raw="${raw%/}"; [ -n "$raw" ] || raw="/"
  case "$raw" in /*) ;; *) raw="${cwd:-$PWD}/$raw" ;; esac
  canon_raw=$(hook_realpath_or_raw "$raw")
  lex=$(lexical_normalize "$raw")
  canon=$(hook_realpath_or_raw "$lex")
  CANDIDATES="$canon_raw
$lex
$canon"
  { [ -e "$canon_raw" ] || [ -e "$lex" ] || [ -e "$canon" ]; } && exists=1
  # Pass 1: protected DIRECTORIES (entries ending in /**) — nothing inside them is
  # ever exempt, so `~/.ssh/.env.example` is still a read of ~/.ssh.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*|'!'*) continue ;; esac
    line="${line%"${line##*[! ]}"}"
    case "$line" in *'/**') match_any "$line" && { printf 'deny\t%s\t%s' "$line" "$exists"; return 0; } ;; esac
  done <<EOL
$entries
EOL
  # Pass 2: exceptions (`!entry`) win over the remaining file-pattern entries.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '!'*) ;; *) continue ;; esac
    match_any "${line#!}" && { printf 'allow\t%s\t%s' "$line" "$exists"; return 0; }
  done <<EOL
$entries
EOL
  # Pass 3: first matching file-pattern deny entry.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*|'!'*|*'/**') continue ;; esac
    line="${line%"${line##*[! ]}"}"
    match_any "$line" && { printf 'deny\t%s\t%s' "$line" "$exists"; return 0; }
  done <<EOL
$entries
EOL
  printf 'allow\t\t%s' "$exists"
}

if [ -n "${HOOK_FILE_PATHS:-}" ]; then
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    printf '%s\t%s\n' "$p" "$(decide "$p")"
  done <<EOP
$HOOK_FILE_PATHS
EOP
  exit 0
fi

file="${HOOK_FILE_PATH:-}"
[ -n "$file" ] || { printf 'decision\tallow\n'; exit 0; }
r=$(decide "$file")
dec="${r%%	*}"; rest="${r#*	}"; entry="${rest%%	*}"
if [ "$dec" = deny ]; then
  printf 'decision\tdeny\nreason\tBlocked read of credential path: %s (matches %s in config/secret-paths.txt)\n' "$file" "$entry"
else
  printf 'decision\tallow\n'
fi
exit 0
