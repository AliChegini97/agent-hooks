#!/usr/bin/env bash
# Claude Code Stop adapter → core/retro.sh (follow-up reaches the model via exit 2 + stderr)
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || exit 0
hook_read_payload
HOOK_PLATFORM=claude HOOK_CWD=$(hook_cwd) HOOK_STOP_ACTIVE=$(hook_json '.stop_hook_active // empty') HOOK_STOP_STATUS=""
export HOOK_PLATFORM HOOK_CWD HOOK_STOP_ACTIVE HOOK_STOP_STATUS
claude_emit_block_if "$(hook_core retro)" followup
exit 0
