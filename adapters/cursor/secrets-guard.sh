#!/usr/bin/env bash
# Cursor beforeReadFile adapter → core/secrets-read.sh (registered failClosed in
# cursor-starter/hooks.json). No Claude adapter exists: Claude mirrors the same
# list as Read(...) rules under permissions.deny — see docs/secret-paths-claude.md.
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || { printf '{"permission":"allow"}\n'; exit 0; }
hook_read_payload
HOOK_PLATFORM=cursor HOOK_FILE_PATH=$(hook_file_path) HOOK_CWD=$(hook_cwd) HOOK_TOOL_NAME=$(hook_tool_name)
export HOOK_PLATFORM HOOK_FILE_PATH HOOK_CWD HOOK_TOOL_NAME
cursor_emit_permission "$(hook_core secrets-read)"
exit 0
