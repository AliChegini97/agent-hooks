#!/usr/bin/env bash
# core/tool-path.sh — the path-typed side of the identity and secrets guards for
# NON-shell editor tools (Read, Grep, ListDir, Write, Edit, Delete, …). Cursor's
# beforeReadFile fires for the Read tool only, so without this a Grep over
# ~/.ssh or a Write to another tree's gitconfig fragment passes untouched.
# Claude Code needs no adapter: its Read(...) deny rules also govern Grep, Glob
# and LS, and the Edit(...) mirror (docs/secret-paths-claude.md) covers
# Write/Edit/MultiEdit/NotebookEdit.
#
# Rules — path = HOOK_FILE_PATH, tool = HOOK_TOOL_NAME, zone = HOOK_CWD's tree:
#   1. every tool: a path under ANOTHER zone's identity files (gitconfig
#      fragment, gh config dir, SSH key and its .pub) → deny. Outside every
#      zone all zones' files are foreign.
#   2. write-like tools (write|edit|delete|remove|rename|move|create|replace in
#      the tool name): ANY zone's identity files and ~/.gitconfig (the includeIf
#      router) → deny; credential paths from config/secret-paths.txt → deny,
#      except the **/.env* entries — an agent may create or edit a .env file;
#      reading one stays denied.
#   3. read-like tools: credential paths → deny; content-search tools
#      (grep|search|find in the name) whose path is an ANCESTOR of a protected
#      directory (~, ~/.config, …) → deny, because the search would traverse it.
# Shell tools are allowed here — secrets-shell.sh and identity.sh own them.
# Input: HOOK_TOOL_NAME, HOOK_FILE_PATH, HOOK_CWD. Output: core protocol.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

tool=$(printf '%s' "${HOOK_TOOL_NAME:-}" | tr '[:upper:]' '[:lower:]')
path="${HOOK_FILE_PATH:-}"; cwd="${HOOK_CWD:-$PWD}"
case "$tool" in ''|shell|bash|*shell*) printf 'decision\tallow\n'; exit 0 ;; esac
[ -n "$path" ] || { printf 'decision\tallow\n'; exit 0; }

case "$tool" in *write*|*edit*|*delete*|*remove*|*rename*|*move*|*create*|*replace*) mode=write ;; *) mode=read ;; esac
case "$tool" in *grep*|*search*|*find*) searching=1 ;; *) searching=0 ;; esac

deny() { printf 'decision\tdeny\nreason\t%s\n' "$1"; exit 0; }

# Absolute form: ~, $HOME and ${HOME} spellings, relative paths against the cwd.
abs="$path"
case "$abs" in
  '$HOME'|'${HOME}') abs="${HOME:-}" ;;
  '$HOME/'*) abs="${HOME:-}/${abs#\$HOME/}" ;;
  '${HOME}/'*) abs="${HOME:-}/${abs#\$\{HOME\}/}" ;;
  '~'*) abs=$(hook_expand_tilde "$abs") ;;
  /*) ;;
  *) abs="$cwd/$abs" ;;
esac
real=$(hook_realpath_or_raw "$abs")

# 1 + 2a: identity files of the zones.
if hook_identity_available; then
  zone=$(hook_zone_for_path "$cwd")
  for z in $(hook_zones); do
    if [ "$mode" != write ] && [ "$z" = "$zone" ]; then continue; fi
    for key in GITCONFIG GH_CONFIG_DIR SSH_KEY; do
      f=$(hook_expand_tilde "$(hook_zone_var "$z" "$key")"); [ -n "$f" ] || continue
      if hook_path_under "$real" "$f" || { [ "$key" = SSH_KEY ] && [ "$real" = "$(hook_realpath_or_raw "$f.pub")" ]; }; then
        if [ "$z" = "$zone" ]; then
          deny "Blocked $tool on $path: the $z tree's identity file ($key). Identity files are managed by hand, never by an agent."
        else
          deny "Blocked $tool on $path: identity file of the $z tree ($key); this session is in the $zone tree."
        fi
      fi
    done
  done
fi
if [ "$mode" = write ] && [ -n "${HOME:-}" ] && [ "$real" = "$(hook_realpath_or_raw "$HOME/.gitconfig")" ]; then
  deny "Blocked $tool on ~/.gitconfig: it routes git identity (includeIf); never edit it from an agent."
fi

# 2b + 3a: credential paths (one secrets-read call, batch mode).
r=$(HOOK_FILE_PATHS="$abs" HOOK_CWD="$cwd" bash "$AGENT_HOOKS_ROOT/core/secrets-read.sh" 2>/dev/null | head -1)
dec=$(printf '%s' "$r" | cut -f2); entry=$(printf '%s' "$r" | cut -f3)
if [ "$dec" = deny ]; then
  case "$mode:$entry" in
    'write:**/.env'*) ;;   # creating or editing a .env is allowed; reading it is not
    *) deny "Blocked $tool on $path: credential path (matches $entry in config/secret-paths.txt)." ;;
  esac
fi

# 3b: a content search rooted above a protected directory would read it.
if [ "$searching" = 1 ]; then
  list="$AGENT_HOOKS_ROOT/config/secret-paths.txt"
  if [ "$real" = / ]; then prefix=""; else prefix="$real"; fi
  if [ -r "$list" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in '~/'*'/**') ;; *) continue ;; esac
      line="${line%"${line##*[! ]}"}"; d=$(hook_expand_tilde "${line%/\*\*}")
      for e in $(compgen -G "$d" 2>/dev/null); do
        [ -d "$e" ] || continue
        case "$(hook_realpath_or_raw "$e")" in "$prefix"/*)
          deny "Blocked $tool over $path: the search would traverse $e (protected by config/secret-paths.txt). Search a narrower directory." ;;
        esac
      done
    done < "$list"
  fi
fi
printf 'decision\tallow\n'
exit 0
