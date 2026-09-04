#!/usr/bin/env bash
# Cursor preToolUse (Shell) adapter → core/identity-env.sh
# Cursor's sessionStart `env` never reaches the Shell tool, and only preToolUse
# can rewrite a command, so this is how gh gets the tree's GH_CONFIG_DIR in
# Cursor: `gh …` becomes `export GH_CONFIG_DIR=<zone dir>; gh …`. Non-Shell
# tools, non-gh commands, commands that already set GH_CONFIG_DIR, and
# directories outside every zone pass through untouched. The zone dir lives
# under ~/.config/gh*, a credential path; core/secrets-shell.sh (which runs
# next, on beforeShellExecution) exempts exactly this assignment.
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh" || { printf '{"permission":"allow"}\n'; exit 0; }
hook_read_payload
tool=$(hook_tool_name)
case "$tool" in Shell|shell|Bash|bash) ;; *) printf '{"permission":"allow"}\n'; exit 0 ;; esac
HOOK_PLATFORM=cursor HOOK_EVENT=preToolUse HOOK_COMMAND=$(hook_command) HOOK_CWD=$(hook_cwd) HOOK_TOOL_NAME="$tool"
export HOOK_PLATFORM HOOK_EVENT HOOK_COMMAND HOOK_CWD HOOK_TOOL_NAME
cursor_emit_permission "$(hook_core identity-env)" "$(hook_tool_input_json)"
exit 0
