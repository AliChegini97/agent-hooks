#!/usr/bin/env bash
# core/identity-env.sh — put the current tree's gh identity into the agent's
# shell. The zone comes from HOOK_CWD via ~/.config/agent-identity.env; the core
# emits
#   env<TAB>GH_CONFIG_DIR=<that zone's gh config dir>
# and, on a session start, one context line naming the active identity.
# Without the machine config it emits nothing. Outside every zone:
#   - SessionStart: nothing (an inherited direnv value is never clobbered; gh
#     stays logged out there by design — fail-closed identity, and the guard
#     forbids the "fixes": gh auth login, git config user.*);
#   - CwdChanged: an EMPTY assignment, so leaving a tree logs gh out instead of
#     carrying the previous tree's identity along.
#
# Claude Code: SessionStart (all sources) + CwdChanged → the adapter appends the
# env line to CLAUDE_ENV_FILE (docs: available to SessionStart, Setup,
# CwdChanged and FileChanged hooks; sourced into subsequent Bash commands).
# Cursor: sessionStart `env` reaches hook processes only, so the Cursor side is
# a preToolUse rewrite (adapters/cursor/identity-rewrite.sh): a command that
# invokes gh — directly, on any line, or inside a one-level `sh -c`/`eval`/
# `ssh` body — becomes `export GH_CONFIG_DIR=<dir>; <cmd>`, only when the
# command's TARGET directory (`cd <dir> && gh …`) is in the same tree as the
# session; otherwise nothing, and the identity guard decides. Multi-line
# commands are emitted as one updated_command record per line (CONTRACT.md).
# A script that calls gh internally (`./release.sh`) is not rewritten: gh then
# runs logged out, the fail-closed default.
# Input: HOOK_CWD, HOOK_EVENT (SessionStart | CwdChanged | preToolUse | …),
#        HOOK_COMMAND (rewrite only). Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cwd="${HOOK_CWD:-$PWD}"; event="${HOOK_EVENT:-}"; cmd="${HOOK_COMMAND:-}"
hook_identity_available || exit 0

zone_dir() {   # $1 zone → gh config dir if it exists, else ""
  local d; d=$(hook_expand_tilde "$(hook_zone_var "$1" GH_CONFIG_DIR)")
  [ -n "$d" ] && [ -d "$d" ] && printf '%s' "$d"
}

case "$event" in
  preToolUse|beforeShellExecution)
    [ -n "$cmd" ] || exit 0
    code=$(hook_code_only "$cmd")
    nested=$(hook_shell_bodies "$cmd" | while IFS= read -r b; do hook_code_only "$b"; printf '\n'; done)
    gh_re='(direnv[[:space:]]+exec[[:space:]]+[^[:space:]]+[[:space:]]+)?gh'
    hook_cmd_matches "$code" "$gh_re" || hook_cmd_matches "$nested" "$gh_re" || exit 0
    printf '%s' "$code" | grep -Eq '(^|[;&|[:space:]])(export[[:space:]]+)?GH_CONFIG_DIR=' && exit 0
    # Rewrite only when the command's target directory is in the SAME tree as
    # the session; `cd <other tree> && gh …` gets no identity here and the
    # identity guard denies it.
    tz=$(hook_zone_for_path "$(hook_target_dir "$cmd" "$cwd")")
    [ "$tz" != unknown ] && [ "$tz" = "$(hook_zone_for_path "$cwd")" ] || exit 0
    dir=$(zone_dir "$tz"); [ -n "$dir" ] || exit 0
    printf 'export GH_CONFIG_DIR=%q; %s\n' "$dir" "$cmd" | awk '{ print "updated_command\t" $0 }'
    printf 'env\tGH_CONFIG_DIR=%s\n' "$dir"
    exit 0
    ;;
esac

zone=$(hook_zone_for_path "$cwd")
if [ "$zone" = unknown ]; then
  case "$event" in CwdChanged) printf 'env\tGH_CONFIG_DIR=\n' ;; esac
  exit 0
fi
dir=$(zone_dir "$zone"); [ -n "$dir" ] || exit 0
printf 'env\tGH_CONFIG_DIR=%s\n' "$dir"
case "$event" in
  SessionStart|sessionStart|'')
    printf 'context\t[identity] %s tree: gh uses %s (GitHub %s); commits are %s. Identity follows the repo location — never run gh auth login/switch or set git user.* to change it.\n' \
      "$zone" "$dir" "$(hook_zone_var "$zone" GH_USER)" "$(hook_zone_var "$zone" EMAIL)"
    ;;
esac
exit 0
