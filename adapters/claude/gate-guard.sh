#!/usr/bin/env bash
# Claude Code PreToolUse(Bash) adapter → core/gate.sh (SHIP GATE)
# Known limitation: Claude has no failClosed; any internal error here allows.
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || exit 0
hook_read_payload
HOOK_PLATFORM=claude HOOK_COMMAND=$(hook_command) HOOK_CWD=$(hook_cwd) HOOK_TOOL_NAME=$(hook_tool_name)
export HOOK_PLATFORM HOOK_COMMAND HOOK_CWD HOOK_TOOL_NAME
claude_emit_pretool "$(hook_core gate)"
exit 0
