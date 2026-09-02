#!/usr/bin/env bash
# Claude Code PostToolUse(Edit|MultiEdit|Write) adapter → core/format.sh
# Findings reach the model only via exit 2 + stderr (the edit already landed;
# nothing is undone). Every other path exits 0 so a broken tool never blocks.
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || exit 0
hook_read_payload
HOOK_PLATFORM=claude HOOK_FILE_PATH=$(hook_file_path) HOOK_CWD=$(hook_cwd) HOOK_TOOL_NAME=$(hook_tool_name)
export HOOK_PLATFORM HOOK_FILE_PATH HOOK_CWD HOOK_TOOL_NAME
claude_emit_block_if "$(hook_core format)" context
exit 0
