#!/usr/bin/env bash
# Claude Code SessionStart adapter → core/snapshot.sh
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || exit 0
hook_read_payload
HOOK_PLATFORM=claude HOOK_CWD=$(hook_cwd) HOOK_SOURCE=$(hook_source)
export HOOK_PLATFORM HOOK_CWD HOOK_SOURCE
claude_emit_session "$(hook_core snapshot)"
exit 0
