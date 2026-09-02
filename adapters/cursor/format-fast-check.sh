#!/usr/bin/env bash
# Cursor afterFileEdit adapter → core/format.sh
# Findings are returned as {additional_context}; any internal error exits 0
# with no output (afterFileEdit has no permission to grant, so silence = allow).
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || exit 0
hook_read_payload
HOOK_PLATFORM=cursor HOOK_FILE_PATH=$(hook_file_path) HOOK_CWD=$(hook_cwd) HOOK_TOOL_NAME=$(hook_tool_name)
export HOOK_PLATFORM HOOK_FILE_PATH HOOK_CWD HOOK_TOOL_NAME
cursor_emit_context "$(hook_core format)"
exit 0
