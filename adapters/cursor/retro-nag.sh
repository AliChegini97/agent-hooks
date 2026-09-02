#!/usr/bin/env bash
# Cursor stop adapter → core/retro.sh ({followup_message}; hooks.json loop_limit 1)
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || exit 0
hook_read_payload
HOOK_PLATFORM=cursor HOOK_CWD=$(hook_cwd) HOOK_STOP_STATUS=$(hook_json '.status // empty') HOOK_STOP_ACTIVE=""
export HOOK_PLATFORM HOOK_CWD HOOK_STOP_STATUS HOOK_STOP_ACTIVE
cursor_emit_followup "$(hook_core retro)"
exit 0
