#!/usr/bin/env bash
# core/secrets-read.sh — deny reads of credential paths (.env files, ~/.ssh,
# ~/.aws, gh/kube/docker/npm/pypi/claude/codex credential files). The list is
# config/secret-paths.txt, shared with the Claude permissions.deny mirror
# (docs/secret-paths-claude.md); `!entry` lines are exceptions that win.
# The path is tested in three spellings so a symlink, a `..` segment or a
# nonexistent file under ~/.ssh cannot dodge the list: the raw string (tilde /
# $HOME expanded, made absolute against HOOK_CWD), its lexical normalisation
# (`.`/`..`/`//` collapsed — BSD realpath prints nothing for missing paths), and
# hook_realpath_or_raw of that (symlinks resolved when the file exists).
# Input: HOOK_FILE_PATH, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

file="${HOOK_FILE_PATH:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$file" ] || { printf 'decision\tallow\n'; exit 0; }

# ~, ~/x, $HOME, $HOME/x, ${HOME}, ${HOME}/x → $HOME[/x]  (hook_expand_tilde only knows ~)
expand_home() {
  local p="${1-}"
  case "$p" in
    '$HOME'|'${HOME}') p="$HOME" ;;
    '$HOME/'*) p="$HOME/${p#\$HOME/}" ;;
    '${HOME}/'*) p="$HOME/${p#\$\{HOME\}/}" ;;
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
raw=$(expand_home "$file"); raw="${raw%/}"; [ -n "$raw" ] || raw="/"
case "$raw" in /*) ;; *) raw="${cwd:-$PWD}/$raw" ;; esac
# Spellings tested: the kernel's view of the raw path (symlinks resolved BEFORE
# `..` is applied, so `lnk/../.ssh/key` cannot climb out through a symlink), the
# lexical normalisation (works for nonexistent files), and its realpath. The
# un-normalised raw string is deliberately NOT a candidate: `~/.ssh/../Documents/x`
# is not a read of ~/.ssh.
canon_raw=$(hook_realpath_or_raw "$raw")
lex=$(lexical_normalize "$raw")
canon=$(hook_realpath_or_raw "$lex")
candidates="$canon_raw
$lex
$canon"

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
# match_any <entry>: entry (tilde-expanded, plus the realpath($HOME) spelling
# when $HOME is itself a symlink) against every candidate spelling of the path.
home_real=$(realpath -q "$HOME" 2>/dev/null) || home_real=""
match_any() {
  local e="$1" variants v c
  variants=$(expand_home "$e")
  case "$e" in '~/'*) [ -n "$home_real" ] && [ "$home_real" != "$HOME" ] && variants="$variants
$home_real/${e#\~/}" ;; esac
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      match_entry "$v" "$c" && return 0
    done <<EOC
$candidates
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

deny_with() {
  printf 'decision\tdeny\nreason\tBlocked read of credential path: %s (matches %s in config/secret-paths.txt)\n' "$file" "$1"
  exit 0
}
# Pass 1: protected DIRECTORIES (entries ending in /**) — nothing inside them is
# ever exempt, so `~/.ssh/.env.example` is still a read of ~/.ssh.
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in ''|'#'*|'!'*) continue ;; esac
  line="${line%"${line##*[! ]}"}"   # trim trailing spaces
  case "$line" in *'/**') match_any "$line" && deny_with "$line" ;; esac
done <<EOL
$entries
EOL
# Pass 2: exceptions (`!entry`) win over the remaining file-pattern entries.
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in '!'*) ;; *) continue ;; esac
  if match_any "${line#!}"; then printf 'decision\tallow\n'; exit 0; fi
done <<EOL
$entries
EOL
# Pass 3: first matching file-pattern deny entry.
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in ''|'#'*|'!'*|*'/**') continue ;; esac
  line="${line%"${line##*[! ]}"}"
  match_any "$line" && deny_with "$line"
done <<EOL
$entries
EOL

printf 'decision\tallow\n'
exit 0
