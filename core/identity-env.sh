#!/usr/bin/env bash
# core/identity-env.sh — put the current tree's gh identity into the agent's
# shell. The zone comes from HOOK_CWD via ~/.config/agent-identity.env; the core
# emits
#   env<TAB>GH_CONFIG_DIR=<that zone's gh config dir>
# and, on a session start, one context line naming the active identity.
# Outside every zone, or without the machine config, it emits nothing: gh stays
# logged out there by design (fail-closed identity), and the guard forbids the
# "fixes" (gh auth login, git config user.*).
#
# Claude Code: SessionStart (all sources) + CwdChanged → the adapter appends the
# env line to CLAUDE_ENV_FILE, which is sourced before every Bash call.
# Cursor: sessionStart `env` reaches hook processes only, so the Cursor side is
# a preToolUse command rewrite (Phase 3 adapter, same core via updated_command).
# Input: HOOK_CWD, HOOK_EVENT (SessionStart | CwdChanged | preToolUse | ...),
#        HOOK_COMMAND (Cursor rewrite only). Output: core protocol.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cwd="${HOOK_CWD:-$PWD}"; event="${HOOK_EVENT:-}"; cmd="${HOOK_COMMAND:-}"
hook_identity_available || exit 0
zone=$(hook_zone_for_path "$cwd")
[ "$zone" != unknown ] || exit 0
dir=$(hook_expand_tilde "$(hook_zone_var "$zone" GH_CONFIG_DIR)")
[ -n "$dir" ] && [ -d "$dir" ] || exit 0

case "$event" in
  preToolUse|beforeShellExecution)
    # Cursor rewrite: only commands that invoke gh, and only when the line does
    # not already set GH_CONFIG_DIR. (The env line below is still emitted; it
    # is harmless for a permission event.)
    if [ -n "$cmd" ] \
       && hook_cmd_matches "$(hook_code_only "$cmd")" '(direnv[[:space:]]+exec[[:space:]]+[^[:space:]]+[[:space:]]+)?gh' \
       && ! printf '%s' "$cmd" | grep -Eq '(^|[;&|[:space:]])(export[[:space:]]+)?GH_CONFIG_DIR='; then
      printf 'updated_command\texport GH_CONFIG_DIR=%q; %s\n' "$dir" "$cmd"
    fi
    ;;
esac
printf 'env\tGH_CONFIG_DIR=%s\n' "$dir"
case "$event" in
  SessionStart|sessionStart|'')
    printf 'context\t[identity] %s tree: gh uses %s (GitHub %s); commits are %s. Identity follows the repo location — never run gh auth login/switch or set git user.* to change it.\n' \
      "$zone" "$dir" "$(hook_zone_var "$zone" GH_USER)" "$(hook_zone_var "$zone" EMAIL)"
    ;;
esac
exit 0
