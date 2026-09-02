#!/usr/bin/env bash
# Claude Code SessionStart + CwdChanged adapter → core/identity-env.sh
# Appends `export GH_CONFIG_DIR=…` to CLAUDE_ENV_FILE (sourced before every Bash
# call); prints the identity context line on session start.
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || exit 0
hook_read_payload
HOOK_PLATFORM=claude HOOK_CWD=$(hook_cwd) HOOK_EVENT=$(hook_json '.hook_event_name // empty')
export HOOK_PLATFORM HOOK_CWD HOOK_EVENT
claude_emit_session "$(hook_core identity-env)"
exit 0
