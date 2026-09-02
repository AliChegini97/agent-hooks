#!/usr/bin/env bash
# agent-hooks shared library — sourced by adapters and core scripts.
# Bash 3.2 compatible (macOS /bin/bash). stdout is reserved for the platform
# response; diagnostics go to stderr. Every helper is fail-soft: on an internal
# error it prints nothing / returns non-zero and never exits the caller.

AGENT_HOOKS_ROOT="${AGENT_HOOKS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# ============================================================================ payload
_hook_payload=""
hook_read_payload() { _hook_payload=$(cat 2>/dev/null || true); }

# hook_json <jq filter> — prints the value ("" if missing or on any error).
# The python3 fallback understands simple paths (.a.b, .a[0]) with an optional
# trailing "// empty".
hook_json() {
  local q="$1"
  [ -n "$_hook_payload" ] || { printf ''; return 0; }
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$_hook_payload" | jq -r "$q" 2>/dev/null || true
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    Q="$q" P="$_hook_payload" python3 - <<'PY' 2>/dev/null || true
import json, os, re, sys
try:
    cur = json.loads(os.environ.get("P") or "{}")
except Exception:
    sys.exit(0)
q = os.environ.get("Q", "").split("//")[0].strip()
for key, idx in re.findall(r'\.([A-Za-z_][A-Za-z0-9_]*)|\[(\d+)\]', q):
    try:
        cur = cur[key] if key else cur[int(idx)]
    except Exception:
        cur = None
        break
if cur is None:
    print("")
elif isinstance(cur, bool):
    print("true" if cur else "false")
elif isinstance(cur, (dict, list)):
    print(json.dumps(cur))
else:
    print(cur)
PY
  fi
}

hook_command() {
  local c; c=$(hook_json '.tool_input.command // empty')
  [ -n "$c" ] || c=$(hook_json '.command // empty')
  printf '%s' "$c"
}
hook_file_path() {
  local f; f=$(hook_json '.tool_input.file_path // empty')
  [ -n "$f" ] || f=$(hook_json '.file_path // empty')
  printf '%s' "$f"
}
# hook_cwd — the best answer to "where is the agent". Cursor often sends
# cwd:"" plus workspace_roots; Claude sends cwd, which follows `cd` and
# worktrees (CLAUDE_PROJECT_DIR does not: it stays at the session's start root).
hook_cwd() {
  local c; c=$(hook_json '.cwd // empty')
  [ -n "$c" ] || c=$(hook_json '.tool_input.working_directory // empty')
  [ -n "$c" ] || c=$(hook_json '.workspace_roots[0] // empty')
  [ -n "$c" ] || c="${CLAUDE_PROJECT_DIR:-}"
  [ -n "$c" ] || c="${PWD:-}"
  printf '%s' "$c"
}
hook_source() {
  local s; s=$(hook_json '.source // empty')
  [ -n "$s" ] || s=$(hook_json '.composer_mode // empty')
  printf '%s' "$s"
}
hook_tool_name() { hook_json '.tool_name // empty'; }
hook_tool_input_json() { hook_json '.tool_input // {}'; }

# ============================================================================ paths
hook_expand_tilde() {
  local p="${1-}"
  case "$p" in "~") p="$HOME" ;; "~/"*) p="$HOME/${p#\~/}" ;; esac
  printf '%s' "$p"
}
# Canonical path when it exists; otherwise the tilde-expanded, slash-trimmed raw
# string (BSD `realpath -q` prints nothing for missing paths — never let that
# turn a blocked path into an empty match).
hook_realpath_or_raw() {
  local p r
  p=$(hook_expand_tilde "${1-}"); p="${p%/}"
  [ -n "$p" ] || { printf ''; return 0; }
  r=$(realpath -q "$p" 2>/dev/null) || r=""
  printf '%s' "${r:-$p}"
}
# hook_text_has_token <text> <needle>: needle occurs with a path boundary on
# both sides — "~/work" matches in "ls ~/work", "~/work/x", "X=~/work;" but not
# in "~/worktree" or "~/workshops".
hook_text_has_token() {
  local text="${1-}" needle="${2-}" esc
  [ -n "$text" ] && [ -n "$needle" ] || return 1
  esc=$(printf '%s' "$needle" | sed -e 's/[][\.*^$/|+?(){}]/\\&/g')
  printf '%s' "$text" | grep -Eq "(^|[^A-Za-z0-9_.-])${esc}($|[^A-Za-z0-9_.-])"
}
# hook_text_mentions_path <text> <abs-path>: also matches the ~/, $HOME/ and
# ${HOME}/ spellings of a path under $HOME.
hook_text_mentions_path() {
  local text="${1-}" p="${2-}" rel
  [ -n "$p" ] || return 1
  hook_text_has_token "$text" "$p" && return 0
  case "$p" in "$HOME"/*)
    rel="${p#"$HOME"/}"
    hook_text_has_token "$text" "~/$rel" && return 0
    hook_text_has_token "$text" "\$HOME/$rel" && return 0
    hook_text_has_token "$text" "\${HOME}/$rel" && return 0
    ;;
  esac
  return 1
}
# hook_path_under <path> <dir>: path equals dir or lies inside it.
hook_path_under() {
  local p d
  p=$(hook_realpath_or_raw "${1-}"); d=$(hook_realpath_or_raw "${2-}")
  [ -n "$p" ] && [ -n "$d" ] || return 1
  case "$p" in "$d"|"$d"/*) return 0 ;; esac
  return 1
}

# ============================================================================ commands
# hook_code_only <cmd>: the command with backslash-newlines joined, heredoc
# bodies dropped and quoted strings emptied. Use it to decide what a command
# DOES (is it a commit / push / add) — never to scan message content.
hook_code_only() {
  printf '%s\n' "${1-}" \
    | sed -e ':a' -e '/\\$/N; s/\\\n/ /; ta' \
    | awk '
        BEGIN { inhd = 0 }
        inhd == 1 { if ($0 ~ ("^[[:space:]]*" term "[[:space:]]*$")) inhd = 0; next }
        {
          line = $0
          if (match(line, /<<-?[[:space:]]*["'\'']?[A-Za-z_][A-Za-z0-9_]*["'\'']?/)) {
            t = substr(line, RSTART, RLENGTH)
            sub(/<<-?[[:space:]]*/, "", t); gsub(/["'\'']/, "", t)
            term = t; inhd = 1
          }
          print line
        }' \
    | sed -E -e "s/\"([^\"\\\\]|\\\\.)*\"/\"\"/g" -e "s/'[^']*'/''/g"
}
# hook_cmd_matches <text> <ERE>: ERE occurs at a command position (start, or
# after ; & | ( ` or whitespace) and is followed by whitespace or end.
hook_cmd_matches() {
  printf '%s' "${1-}" | grep -Eq "(^|[;&|(\`[:space:]])${2}([[:space:]]|$)"
}
# `git [-C dir] [-c k=v] [--long-opt[=v]] <sub>`
GIT_OPTS_RE='(-[Cc][[:space:]]*[^[:space:]]+[[:space:]]+|--[a-z-]+(=[^[:space:]]+)?[[:space:]]+)*'
hook_is_git_subcommand() { hook_cmd_matches "$(hook_code_only "${1-}")" "git[[:space:]]+${GIT_OPTS_RE}${2}"; }
hook_is_gh_subcommand()  { hook_cmd_matches "$(hook_code_only "${1-}")" "gh[[:space:]]+${2}"; }

# ============================================================================ repo
# hook_target_dir <cmd> <cwd>: the directory a git/gh command targets —
# `git -C <dir>` wins, then a leading `cd <dir> &&` / `cd <dir>;` prefix, else cwd.
hook_target_dir() {
  local cmd="${1-}" cwd="${2-}" d=""
  d=$(printf '%s' "$cmd" | sed -nE 's/.*(^|[;&|[:space:]])git[[:space:]]+-C[[:space:]]*("[^"]+"|'\''[^'\'']+'\''|[^[:space:]]+).*/\2/p' | head -1)
  [ -n "$d" ] || d=$(printf '%s' "$cmd" | sed -nE 's/^[[:space:]]*cd[[:space:]]+("[^"]+"|'\''[^'\'']+'\''|[^[:space:];&|]+)[[:space:]]*(&&|;).*/\1/p' | head -1)
  if [ -n "$d" ]; then
    d=${d#\"}; d=${d%\"}; d=${d#\'}; d=${d%\'}
    d=$(hook_expand_tilde "$d")
    case "$d" in /*) ;; *) d="$cwd/$d" ;; esac
  else
    d="$cwd"
  fi
  printf '%s' "$d"
}
hook_in_git_repo() { git -C "${1:-.}" rev-parse --is-inside-work-tree >/dev/null 2>&1; }
hook_repo_root()   { git -C "${1:-.}" rev-parse --show-toplevel 2>/dev/null; }
hook_branch()      { git -C "${1:-.}" symbolic-ref --short -q HEAD 2>/dev/null; }
# The shared .git dir (the main checkout's) — its info/exclude covers every worktree.
hook_common_dir() {
  local c; c=$(git -C "${1:-.}" rev-parse --git-common-dir 2>/dev/null) || return 1
  case "$c" in /*) ;; *) c="${1:-.}/$c" ;; esac
  printf '%s' "$c"
}
hook_ensure_scratch_excludes() {
  local dir="${1:-.}" common excl d
  hook_in_git_repo "$dir" || return 0
  common=$(hook_common_dir "$dir") || return 0
  excl="$common/info/exclude"
  mkdir -p "$common/info" 2>/dev/null || return 0
  for d in '.plans/' '.review/'; do
    grep -qxF "$d" "$excl" 2>/dev/null || printf '%s\n' "$d" >> "$excl" 2>/dev/null || true
  done
}
# hook_run_capped <secs> <cmd...>: wall-clock cap via timeout/gtimeout when
# present, background + poll otherwise.
hook_run_capped() {
  local secs="$1"; shift
  local tb="" pid i=0 max
  command -v timeout >/dev/null 2>&1 && tb=timeout
  [ -n "$tb" ] || { command -v gtimeout >/dev/null 2>&1 && tb=gtimeout; }
  if [ -n "$tb" ]; then "$tb" "$secs" "$@" 2>/dev/null; return $?; fi
  "$@" 2>/dev/null &
  pid=$!; max=$((secs * 2))
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt "$max" ]; do sleep 0.5; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null; return 124; fi
  wait "$pid"
}

# ============================================================================ identity zones
# The machine-local mapping (never committed) lives in
# ~/.config/agent-identity.env — see config/agent-identity.env.example. Without
# it every zone helper answers "unknown"/"" and identity hooks no-op.
AGENT_IDENTITY_ENV="${AGENT_IDENTITY_ENV:-$HOME/.config/agent-identity.env}"
_hook_identity_state=""   # "" = not tried yet | ok | missing
hook_identity_available() {
  if [ -z "$_hook_identity_state" ]; then
    _hook_identity_state=missing
    if [ -r "$AGENT_IDENTITY_ENV" ]; then
      # shellcheck disable=SC1090
      if . "$AGENT_IDENTITY_ENV" 2>/dev/null && [ -n "${ZONES:-}" ]; then _hook_identity_state=ok; fi
    fi
  fi
  [ "$_hook_identity_state" = ok ]
}
hook_zones()    { hook_identity_available && printf '%s' "${ZONES}"; }
# hook_zone_var <zone> <KEY> — e.g. hook_zone_var phd GH_CONFIG_DIR. Indirect
# expansion via eval so the lib also works when sourced from zsh; the variable
# name is validated first.
hook_zone_var() {
  local v="ZONE_${1-}_${2-}"
  case "$v" in *[!A-Za-z0-9_]*|'') printf ''; return 0 ;; esac
  hook_identity_available || { printf ''; return 0; }
  eval "printf '%s' \"\${$v:-}\""
}
# hook_zone_for_path <path> → zone name, or "unknown"
hook_zone_for_path() {
  local p z root
  p=$(hook_realpath_or_raw "${1-}")
  hook_identity_available || { printf 'unknown'; return 0; }
  for z in $ZONES; do
    root=$(hook_realpath_or_raw "$(hook_zone_var "$z" ROOT)")
    [ -n "$root" ] || continue
    case "$p" in "$root"|"$root"/*) printf '%s' "$z"; return 0 ;; esac
  done
  printf 'unknown'
}
hook_other_zones() { local z; for z in $(hook_zones); do [ "$z" = "${1-}" ] || printf '%s ' "$z"; done; }

# ============================================================================ core protocol
# A core script reads HOOK_* environment variables and prints TAB-separated
# key/value lines (see docs/CONTRACT.md):
#   decision<TAB>allow|deny|ask     reason<TAB>one line
#   context<TAB>text (repeatable)   env<TAB>KEY=VALUE (repeatable)
#   followup<TAB>text               updated_command<TAB>rewritten command
# No decision line means allow. Cores exit 0; adapters treat failure as allow.
hook_core() {
  local core="$AGENT_HOOKS_ROOT/core/${1}.sh"
  [ -f "$core" ] || { printf 'decision\tallow\n'; return 0; }
  bash "$core" 2>/dev/null || true
}
hook_field()    { printf '%s\n' "${1-}" | awk -F'\t' -v k="$2" '$1 == k { sub(/^[^\t]*\t/, ""); print }'; }
hook_decision() { local d; d=$(hook_field "${1-}" decision | head -1); printf '%s' "${d:-allow}"; }
_hook_json_str() {
  if command -v jq >/dev/null 2>&1; then jq -n --arg s "${1-}" '$s'
  else python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "${1-}"; fi
}

# ============================================================================ Claude Code emitters
# PreToolUse: JSON decision — allow (optionally with updatedInput), deny, ask.
claude_emit_pretool() {
  local res="${1-}" dec reason upd
  dec=$(hook_decision "$res"); reason=$(hook_field "$res" reason | head -1); upd=$(hook_field "$res" updated_command | head -1)
  case "$dec" in
    deny|ask)
      printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":%s,"permissionDecisionReason":%s}}\n' \
        "$(_hook_json_str "$dec")" "$(_hook_json_str "$reason")" ;;
    *)
      if [ -n "$upd" ]; then
        printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"command":%s}}}\n' \
          "$(_hook_json_str "$upd")"
      fi ;;
  esac
  return 0
}
# PostToolUse / Stop: text reaches the model only through exit 2 + stderr.
claude_emit_block_if() {   # $1 result, $2 key (context | followup)
  local txt; txt=$(hook_field "${1-}" "$2")
  [ -n "$txt" ] || return 0
  printf '%s\n' "$txt" >&2
  exit 2
}
# SessionStart: stdout becomes context; env lines are appended to
# CLAUDE_ENV_FILE, which Claude Code sources before every Bash tool call.
claude_emit_session() {
  local res="${1-}" ctx kv
  ctx=$(hook_field "$res" context); [ -n "$ctx" ] && printf '%s\n' "$ctx"
  if [ -n "${CLAUDE_ENV_FILE:-}" ]; then
    hook_field "$res" env | while IFS= read -r kv; do
      [ -n "$kv" ] || continue
      printf 'export %s=%q\n' "${kv%%=*}" "${kv#*=}" >> "$CLAUDE_ENV_FILE" 2>/dev/null || true
    done
  fi
  return 0
}

# ============================================================================ Cursor emitters
# beforeShellExecution / beforeReadFile / preToolUse:
#   {permission, user_message, agent_message[, updated_input]}
cursor_emit_permission() {   # $1 result, $2 (optional) tool_input JSON to rewrite (preToolUse only)
  local res="${1-}" base="${2-}" dec reason upd
  dec=$(hook_decision "$res"); reason=$(hook_field "$res" reason | head -1); upd=$(hook_field "$res" updated_command | head -1)
  case "$dec" in
    deny|ask)
      printf '{"permission":%s,"user_message":%s,"agent_message":%s}\n' \
        "$(_hook_json_str "$dec")" "$(_hook_json_str "$reason")" "$(_hook_json_str "$reason")" ;;
    *)
      if [ -n "$upd" ] && [ -n "$base" ] && command -v jq >/dev/null 2>&1; then
        jq -cn --argjson b "$base" --arg c "$upd" '{permission:"allow", updated_input: ($b + {command:$c})}' 2>/dev/null \
          || printf '{"permission":"allow"}\n'
      else
        printf '{"permission":"allow"}\n'
      fi ;;
  esac
  return 0
}
# sessionStart: {additional_context, env}; afterFileEdit: {additional_context}
cursor_emit_context() {
  local res="${1-}" ctx envj
  ctx=$(hook_field "$res" context)
  if command -v jq >/dev/null 2>&1; then
    envj=$(hook_field "$res" env | jq -Rn '[inputs | select(length > 0) | capture("^(?<k>[^=]+)=(?<v>.*)$")] | from_entries' 2>/dev/null) || envj='{}'
    [ -n "$envj" ] || envj='{}'
    jq -cn --arg c "$ctx" --argjson e "$envj" \
      '{} | (if ($c | length) > 0 then .additional_context = $c else . end) | (if ($e | length) > 0 then .env = $e else . end)'
  elif [ -n "$ctx" ]; then
    printf '{"additional_context":%s}\n' "$(_hook_json_str "$ctx")"
  fi
  return 0
}
cursor_emit_followup() {
  local txt; txt=$(hook_field "${1-}" followup)
  [ -n "$txt" ] || return 0
  printf '{"followup_message":%s}\n' "$(_hook_json_str "$txt")"
}
