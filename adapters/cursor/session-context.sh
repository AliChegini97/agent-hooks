#!/usr/bin/env bash
# Cursor sessionStart adapter → core/snapshot.sh
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || { printf '{}\n'; exit 0; }
hook_read_payload
# `.source` only (not hook_source): Cursor sends no source, and its composer_mode
# fallback would read as a non-startup session and suppress the fetch (F27).
HOOK_PLATFORM=cursor HOOK_CWD=$(hook_cwd) HOOK_SOURCE=$(hook_json '.source // empty')
export HOOK_PLATFORM HOOK_CWD HOOK_SOURCE
cursor_emit_context "$(hook_core snapshot)"
exit 0
