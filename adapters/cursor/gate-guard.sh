#!/usr/bin/env bash
# Cursor beforeShellExecution adapter → core/gate.sh (ship gate)
# Registered with failClosed: true in hooks.json, so a decision is emitted on
# every path — including a missing lib.
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || { printf '{"permission":"allow"}\n'; exit 0; }
hook_read_payload
HOOK_PLATFORM=cursor HOOK_COMMAND=$(hook_command) HOOK_CWD=$(hook_cwd) HOOK_TOOL_NAME=$(hook_tool_name)
export HOOK_PLATFORM HOOK_COMMAND HOOK_CWD HOOK_TOOL_NAME
cursor_emit_permission "$(hook_core gate)"
exit 0
