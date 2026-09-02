#!/usr/bin/env bash
# core/secrets-shell.sh — the shell-side twin of secrets-read: a command whose
# arguments name a credential path (config/secret-paths.txt) is denied; a bare
# .env file is `ask` (one click for legitimate local dev); the keychain readers
# (`security find-*-password … -w|-g`, `security dump-keychain`) and `sudo` at
# a command position are denied. Every path-looking token of the command
# (quotes kept, comments and heredoc bodies dropped) is run through
# core/secrets-read.sh, so the two guards can never disagree about a path.
# Claude Code's Read(...) deny rules already cover cat/head of denied paths from
# Bash; this core adds the keychain, sudo, exfiltration-by-argument (`curl -d
# @~/.netrc`) and glob (`~/.ssh/*`) cases, and gives Cursor a shell guard at all.
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }

deny() { printf 'decision\tdeny\nreason\t%s\n' "$1"; exit 0; }
ask()  { printf 'decision\task\nreason\t%s\n' "$1"; exit 0; }

code=$(hook_code_only "$cmd")
view=$(hook_code_view "$cmd")
CMDPOS='(^|[;&|(`]|&&|\|\|)[[:space:]]*'      # true command positions only (not after plain whitespace)
WRAP='((env|command|nice|time|exec|nohup)[[:space:]]+)*'

if printf '%s' "$code" | grep -Eq "${CMDPOS}${WRAP}sudo([[:space:]]|$)"; then
  deny "Blocked: sudo is not available to the agent. Say what needs elevated rights and let the user run it."
fi
if printf '%s' "$code" | grep -Eq '(^|[;&|(`[:space:]]|\$\()security[[:space:]]+(find-(generic|internet)-password([[:space:]][^;&|]*)?[[:space:]](-w|-g)([[:space:];&|)>`]|$)|dump-keychain)'; then
  deny "Blocked: reading passwords/tokens out of the keychain (security … -w/-g, dump-keychain) is not allowed."
fi

# Path-looking tokens: contain a slash, or start with ~, or are a .env* file.
SECRETS_READ="$AGENT_HOOKS_ROOT/core/secrets-read.sh"
[ -f "$SECRETS_READ" ] || { printf 'decision\tallow\n'; exit 0; }
tokens=$(printf '%s' "$view" | tr ' \t;&|()<>=' '\n' | sed -E 's/^[@"'"'"']+//; s/["'"'"']+$//' | grep -E '/|^~|^\.env' | sort -u)
while IFS= read -r tok; do
  [ -n "$tok" ] || continue
  case "$tok" in http://*|https://*|git@*|ssh://*|-*) continue ;; esac
  res=$(HOOK_FILE_PATH="$tok" HOOK_CWD="$cwd" bash "$SECRETS_READ" 2>/dev/null) || continue
  [ "$(hook_decision "$res")" = deny ] || continue
  entry=$(hook_field "$res" reason | head -1 | sed -nE 's/.*\(matches ([^ ]+) in .*/\1/p')
  case "$entry" in
    '**/.env'*) ask "[secrets-guard] $tok is an environment file (matches $entry). Confirm if this local .env is meant to be read; never paste its contents into a commit, PR, or chat." ;;
    *)          deny "Blocked: $tok is a credential path (matches $entry in agent-hooks/config/secret-paths.txt). The agent must not read, copy, or send it." ;;
  esac
done <<EOF
$tokens
EOF

printf 'decision\tallow\n'
exit 0
