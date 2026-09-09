#!/usr/bin/env bash
# agent-hooks shared library — sourced by adapters and core scripts.
# Bash 3.2 compatible (macOS /bin/bash). stdout is reserved for the platform
# response; diagnostics go to stderr. Every helper is fail-soft: on an internal
# error it prints nothing / returns non-zero and never exits the caller.

# Locate this file under bash (BASH_SOURCE) or zsh (%x) so AGENT_HOOKS_ROOT is
# right in either shell. The emitters are bash-only (adapters are bash scripts).
_hl_src="${BASH_SOURCE[0]:-}"
[ -n "$_hl_src" ] || [ -z "${ZSH_VERSION:-}" ] || eval '_hl_src="${(%):-%x}"'
AGENT_HOOKS_ROOT="${AGENT_HOOKS_ROOT:-$(cd "$(dirname "${_hl_src:-.}")/.." && pwd)}"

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
  local c; c=$(hook_json '.new_cwd // empty')            # Claude CwdChanged
  [ -n "$c" ] || c=$(hook_json '.cwd // empty')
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
# Path-typed field of a tool_input (Cursor: Read/Grep send file_path; others
# path / target_file / target_path / directory) — first non-empty string.
hook_tool_path() {
  local f; f=$(hook_json '(.tool_input // {}) | [.file_path, .path, .target_file, .target_path, .directory] | map(select(type == "string" and . != "")) | first // empty')
  [ -n "$f" ] || f=$(hook_json '.file_path // empty')
  printf '%s' "$f"
}
hook_tool_input_json() { hook_json '.tool_input // {}'; }

# ============================================================================ paths
hook_expand_tilde() {
  local p="${1-}"
  case "$p" in "~") p="${HOME:-}" ;; "~/"*) p="${HOME:-}/${p#\~/}" ;; esac
  printf '%s' "$p"
}
# Canonical path when it exists; otherwise the tilde-expanded, slash-trimmed raw
# string (BSD `realpath -q` prints nothing for missing paths — never let that
# turn a blocked path into an empty match).
hook_realpath_or_raw() {
  local p r q tail=""
  p=$(hook_expand_tilde "${1-}")
  [ -n "$p" ] || { printf ''; return 0; }
  [ "$p" = / ] && { printf '/'; return 0; }
  p="${p%/}"
  # Canonicalise the deepest EXISTING ancestor and re-attach the missing tail,
  # so /tmp/missing → /private/tmp/missing on macOS (symlinked ancestors).
  q="$p"
  while [ ! -e "$q" ] && [ "$q" != / ] && [ "$q" != . ] && [ -n "$q" ]; do
    tail="/$(basename "$q")$tail"; q=$(dirname "$q")
  done
  r=$(realpath -q "$q" 2>/dev/null) || r=""
  [ -n "$r" ] || { printf '%s' "$p"; return 0; }
  r="${r%/}"
  # Re-attach the missing tail lexically: `..` pops, `.` is skipped — so
  # zone/../../outside never reads as "inside zone".
  local seg
  while IFS= read -r seg; do
    case "$seg" in ''|.) ;; ..) r="${r%/*}" ;; *) r="$r/$seg" ;; esac
  done <<EOF
$(printf '%s\n' "$tail" | tr '/' '\n')
EOF
  printf '%s' "${r:-/}"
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
  [ -n "${HOME:-}" ] || return 1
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
# _hook_code_pass <cmd> <keep-quotes 0|1>: one quote-aware pass over the command.
# Joins backslash-newlines; drops `#` comments (outside quotes) and heredoc
# bodies (only a `<<WORD` seen OUTSIDE quotes opens one; `<<<` here-strings are
# blanked); with keep-quotes=0 the CONTENT of quoted strings is emptied (`""`,
# `''`), with 1 it is kept. Quote state carries across lines, so a multi-line
# quoted string never leaks its inner lines as code and a quoted "<<EOF" never
# swallows the lines after it.
_hook_code_pass() {   # <cmd> <keep-quotes 0|1> [keep-heredoc-bodies 0|1]
  printf '%s\n' "${1-}" \
    | sed -e ':a' -e '/\\$/N; s/\\\n/ /; ta' \
    | awk -v keepq="${2:-0}" -v keephd="${3:-0}" '
        function skipws(s, j) { while (j <= length(s) && substr(s, j, 1) ~ /[ \t]/) j++; return j }
        BEGIN { st = "none"; term = "" }
        {
          line = $0
          if (st == "hd") { l = line; sub(/^[ \t]+/, "", l); sub(/[ \t]+$/, "", l); if (l == term) st = "none"; else if (keephd) print line; next }
          n = length(line); i = 1; res = ""; hd = ""
          while (i <= n) {
            c = substr(line, i, 1)
            if (st == "dq") {
              if (c == "\\") { if (keepq) res = res c substr(line, i + 1, 1); i += 2; continue }
              if (c == "\"") { st = "none"; res = res c } else if (keepq) res = res c
              i++; continue
            }
            if (st == "sq") {
              if (c == "'\''") { st = "none"; res = res c } else if (keepq) res = res c
              i++; continue
            }
            if (c == "\"") { st = "dq"; res = res c; i++; continue }
            if (c == "'\''") { st = "sq"; res = res c; i++; continue }
            if (c == "\\") { res = res c substr(line, i + 1, 1); i += 2; continue }
            if (c == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t;&|(]/)) break
            if (substr(line, i, 3) == "<<<") {
              j = skipws(line, i + 3); q = substr(line, j, 1)
              if (q == "\"" || q == "'\''") { k = index(substr(line, j + 1), q); j = (k ? j + k : n) }
              else { while (j <= n && substr(line, j, 1) !~ /[ \t;&|]/) j++; j-- }
              res = res " "; i = j + 1; continue
            }
            if (substr(line, i, 2) == "<<") {
              j = i + 2; if (substr(line, j, 1) == "-") j++
              j = skipws(line, j); w = substr(line, j)
              if (match(w, /^["'\'']?[A-Za-z_][A-Za-z0-9_]*["'\'']?/)) {
                t = substr(w, RSTART, RLENGTH); gsub(/["'\'']/, "", t); hd = t
                res = res "<<"; i = j + RLENGTH; continue
              }
            }
            res = res c; i++
          }
          print res
          if (hd != "") { st = "hd"; term = hd }
        }'
}
# hook_code_only <cmd>: quotes emptied — use it to decide what a command DOES
# (is it a commit / push / add), never to scan message content.
hook_code_only() { _hook_code_pass "${1-}" 0 0; }
# hook_code_view <cmd>: quotes kept — for pulling literal arguments (a `-C` dir)
# out of code that is guaranteed free of comments and heredoc bodies.
hook_code_view() { _hook_code_pass "${1-}" 1 0; }
# *_hd variants keep heredoc BODIES (still no comments): for guards where a
# heredoc fed to a shell or interpreter is as good as a command (secrets).
hook_code_only_hd() { _hook_code_pass "${1-}" 0 1; }
hook_code_view_hd() { _hook_code_pass "${1-}" 1 1; }
# hook_cmd_matches <text> <ERE>: ERE occurs at a command position (start, or
# after ; & | ( ` or whitespace) and is followed by whitespace, a separator
# (; & | ) >), or end — so `git push;`, `(git push)` and `git push>log` match.
hook_cmd_matches() {
  printf '%s' "${1-}" | grep -Eq "(^|[;&|(\`[:space:]])${2}([[:space:];&|)>\`]|$)"
}
# hook_shell_bodies <cmd>: the quoted bodies handed to a nested shell —
# `bash|sh|zsh -c "…"`, `eval "…"`, `ssh host "…"` — one level deep, one body per
# line. Cores that gate a command shape test these too, so `bash -c "git push"`
# is still a push. Not a sandbox: deeper nesting and unquoted bodies pass.
_hook_local_shell_invocations_in() {  # view → full `bash -c "…"` / `eval "…"` matches
  printf '%s' "${1-}" \
    | grep -oE '(^|[;&|(`[:space:]])((ba|z)?sh[[:space:]]+-[a-z]*c[a-z]*[[:space:]]+|eval[[:space:]]+)("([^"\\]|\\.)*"|'\''[^'\'']*'\'')' 2>/dev/null
}
_hook_quoted_shell_body() {  # one invocation match → the quoted body text
  printf '%s' "${1-}" | sed -E -e 's/^[^"'\'']*["'\'']//' -e 's/["'\'']$//' -e 's/\\"/"/g'
}
hook_shell_bodies() {
  # From the comment- and heredoc-free view (quotes kept): a `bash -c "…"` that
  # only appears inside a heredoc body or a comment is not executed.
  hook_code_view "${1-}" \
    | grep -oE '(^|[;&|(`[:space:]])((ba|z)?sh[[:space:]]+-[a-z]*c[a-z]*[[:space:]]+|eval[[:space:]]+|ssh[[:space:]]+([^[:space:]"'\'']+[[:space:]]+)+)("([^"\\]|\\.)*"|'\''[^'\'']*'\'')' 2>/dev/null \
    | sed -E -e 's/^[^"'\'']*["'\'']//' -e 's/["'\'']$//' -e 's/\\"/"/g'
}
# hook_local_shell_bodies <cmd>: hook_shell_bodies WITHOUT the ssh alternative —
# only the bodies handed to a shell that runs on THIS machine (`bash|sh|zsh -c
# "…"`, `eval "…"`). A publish gate that resolves a body's `-C`/`cd` against the
# LOCAL filesystem must use this: an `ssh host "…"` body executes on the remote,
# where its `-C` is a remote path, so resolving it here is meaningless and could
# spuriously flag a local path that happens to collide. ssh bodies are still
# DETECTED as publishes via hook_shell_bodies (a push from a gated cwd still
# denies); they are only excluded from LOCAL target resolution.
hook_local_shell_bodies() {
  _hook_local_shell_invocations_in "$(hook_code_view "${1-}")" \
    | sed -E -e 's/^[^"'\'']*["'\'']//' -e 's/["'\'']$//' -e 's/\\"/"/g'
}
# hook_ssh_bodies <cmd>: the COMPLEMENT — only the `ssh host "…"` bodies (the ssh
# alternative hook_local_shell_bodies drops). The publish gate uses this to
# notice that an ssh body publishes (a remote push it judges against the LOCAL
# cwd, never resolving the remote `-C`) even when a local-shell body publishes in
# the same command — so an innocuous `bash -c "git -C <approved> push"` alongside
# an `ssh host "git push"` cannot silently disable the ssh cwd check.
hook_ssh_bodies() {
  hook_code_view "${1-}" \
    | grep -oE '(^|[;&|(`[:space:]])(ssh[[:space:]]+([^[:space:]"'\'']+[[:space:]]+)+)("([^"\\]|\\.)*"|'\''[^'\'']*'\'')' 2>/dev/null \
    | sed -E -e 's/^[^"'\'']*["'\'']//' -e 's/["'\'']$//' -e 's/\\"/"/g'
}
# hook_mask_cmdsubs <cmd>: replace each command substitution — a balanced `$(…)`
# (any nesting depth) or a `` `…` `` (one level) — with the placeholder
# `$__CMDSUB__`, which is free of whitespace, quotes and parens. This is a
# DETECTION aid for the publish gate ONLY: whitespace inside a nested/backtick
# sub in a `-C`/`cd` target otherwise leaks into hook_code_only's output and
# breaks the `git … push` span (ALI-32). It is NOT a replacement for
# hook_code_only and must never be used to hide sub contents from a guard that
# needs them (identity's credential detection): the gate runs detection on the
# raw command OR the masked command, so masking only ever ADDS a detection,
# never removes one. Line-local, and Bash-3.2 awk. Discipline mirrors
# _hook_code_pass's quote state machine: a `'` opens single-quote state only when
# NOT already quoted, a `"` opens double-quote state likewise; a `$(`/backtick is
# a substitution (masked) in the unquoted and double-quoted states but literal
# inside single quotes; an apostrophe inside `"…"` (`"don't"`) is literal and does
# NOT open sq-state (tracking only sq would leave the masker stuck, hiding a later
# sub — a fail-open). `\$(`/`` \` `` are escapes (not spans); an unbalanced/unclosed
# `$(`/backtick is left untouched (never spans to EOF). Limitation (same as
# GIT_DIR_TOKEN_RE): a literal `)`/backtick inside a quoted string *within* a
# `$(…)` makes the paren-count span too little (it ignores quotes). This does NOT
# independently fail safe — raw-command extraction misses these too; the gate
# stays safe because Gate-2a re-extracts the target from THIS masked output, so a
# mis-masked sub in a -C/cd position still surfaces as an unexpandable token → ask.
hook_mask_cmdsubs() {
  printf '%s\n' "${1-}" | awk '
    BEGIN { P = "$__CMDSUB__" }
    {
      line = $0; n = length(line); i = 1; res = ""; q = ""
      while (i <= n) {
        c = substr(line, i, 1)
        if (q == "s") { res = res c; if (c == "'\''") q = ""; i++; continue }
        if (q == "d" && c == "\"") { q = ""; res = res c; i++; continue }
        if (q == "" && c == "\"") { q = "d"; res = res c; i++; continue }
        if (q == "" && c == "'\''") { q = "s"; res = res c; i++; continue }
        if (c == "\\") { res = res c substr(line, i + 1, 1); i += 2; continue }
        if (c == "`") {
          j = i + 1
          while (j <= n && substr(line, j, 1) != "`") { if (substr(line, j, 1) == "\\") j++; j++ }
          if (j <= n) { res = res P; i = j + 1; continue }
          res = res c; i++; continue
        }
        if (substr(line, i, 2) == "$(") {
          depth = 1; j = i + 2
          while (j <= n && depth > 0) {
            d = substr(line, j, 1)
            if (d == "(") depth++; else if (d == ")") depth--
            if (depth == 0) break
            j++
          }
          if (depth == 0) { res = res P; i = j + 1; continue }
          res = res c; i++; continue
        }
        res = res c; i++
      }
      print res
    }'
}
# `git [-C dir] [-c k=v] [-p|-P] [--long-opt[=v]] <sub>` — the dir may be
# quoted. A double-quoted dir may contain a command substitution whose body has
# its own quotes and one level of nested substitution (`"$(dirname "$(pwd)")"`);
# consume that whole substitution as one unit instead of mistaking its inner
# quote or its inner `)` for the end of the directory token. A backtick
# substitution (`` `dirname "$(pwd)"` ``) is consumed as one unit too, so a `-C`
# token with whitespace inside backticks still spans (ALI-32). (ERE has no
# recursion: one `$(…)` nesting level is covered; deeper `$(…)` nesting misses
# EXTRACTION here — publish DETECTION now sees through both via hook_mask_cmdsubs,
# see core/gate.sh.)
GIT_DIR_TOKEN_RE='("([^"]|\$\(([^()]|\$\([^)]*\))*\))*"|'\''[^'\'']*'\''|`[^`]*`|[^[:space:]]+)'
GIT_OPTS_RE="(-[Cc][[:space:]]*${GIT_DIR_TOKEN_RE}[[:space:]]+|-[pP][[:space:]]+|--(git-dir|work-tree|namespace|config-env)[[:space:]]+[^[:space:]]+[[:space:]]+|--[A-Za-z-]+(=[^[:space:]]+)?[[:space:]]+)*"
# The directory token for a leading `cd <dir> &&/;` hop — like GIT_DIR_TOKEN_RE
# but its bare alternative stops at a command separator (a cd argument ends at
# `; & |`, unlike a `-C` value). Shared by hook_target_dir and
# hook_target_unexpandable; embed it in a DOUBLE-quoted sed so it expands (a
# single-quoted sed would keep it literal and match nothing → fail toward cwd).
CD_DIR_TOKEN_RE='("([^"]|\$\(([^()]|\$\([^)]*\))*\))*"|'\''[^'\'']+'\''|`[^`]*`|[^[:space:];&|]+)'
hook_is_git_subcommand() { hook_cmd_matches "$(hook_code_only "${1-}")" "git[[:space:]]+${GIT_OPTS_RE}${2}"; }
hook_is_gh_subcommand()  { hook_cmd_matches "$(hook_code_only "${1-}")" "gh[[:space:]]+${2}"; }

# ============================================================================ repo
# _hook_resolve_dir <token> <base>: absolute path of a LITERAL directory token
# (quotes stripped, ~ / $HOME expanded, relative to <base>) that exists; prints
# nothing for `-`, tokens with $ or backticks (unexpandable here) or missing dirs.
_hook_resolve_dir() {
  local d="${1-}" base="${2-}"
  d=${d#\"}; d=${d%\"}; d=${d#\'}; d=${d%\'}
  case "$d" in
    '$HOME'|'${HOME}') d="${HOME:-}" ;;
    '$HOME/'*) d="${HOME:-}/${d#\$HOME/}" ;;
    '${HOME}/'*) d="${HOME:-}/${d#\$\{HOME\}/}" ;;
  esac
  case "$d" in ''|'-'|*'$'*|*'`'*) printf ''; return 1 ;; esac
  d=$(hook_expand_tilde "$d")
  case "$d" in /*) ;; *) d="$base/$d" ;; esac
  [ -d "$d" ] || { printf ''; return 1; }
  printf '%s' "$d"
}
# _hook_cd_walk <text>: the ONE tokenizer behind every cd walk
# (hook_leading_cd_dir, _hook_cwd_after_prefix, hook_target_unexpandable), so
# the walks cannot disagree about what a hop is. Scans hook_mask_cmdsubs of
# <text> (a hook_code_view, newlines already `;`) left to right so a
# paren-balanced $(…) / backtick is $__CMDSUB__ and never a `)` event (ALI-32
# awk; do NOT skip $(…) with [^)]* — that is the attack-1 fail-open). Prints
# one event per line:
#   cd<TAB><token>  a command-position `cd <token>` followed by && or ;
#                   (CD_DIR_TOKEN_RE — quoted, $(…), backtick or bare token)
#   ( ) { }         a one-level group delimiter at command position (ALI-35):
#                   subshell open/close, brace-group open/close. A delimiter
#                   inside an unclosed quote is text, not syntax — no event
#                   (an `echo ")"` inside a subshell cannot close it). A `)`
#                   after $__CMDSUB__ is a masker underspan leftover only when
#                   the UNQUOTED tail looks like a `case` fragment (`;;` or
#                   `esac`) with no unmatched `(` — `$(case x in y) …esac)` —
#                   not a closer. A well-masked `$(true) foo )` or a quoted
#                   `";;"` after the mask is a real closer.
#   function        bash `function name` (the `{` that follows opens a body)
#   other           any other command segment, skipped through its separator
# The skip stops at `)` so a subshell's close surfaces as its own event.
# Not a shell simulator: pipelines, pushd/popd, if/loops are not modelled.
# Always advances at least one char per iteration (a leading `&`/`|` is
# consumed by the separator group).
# Unquoted characters of <text>, same quoting rules as _hook_ends_open_quote
# (double-quote backslash-escapes the next char; single quotes are literal).
_hook_unquoted_text() {
  printf '%s' "${1-}" | awk '
    { line = $0; n = length(line); i = 1; q = ""
      while (i <= n) {
        c = substr(line, i, 1)
        if (q == "s") { if (c == "'\''") q = ""; i++; continue }
        if (q == "d") { if (c == "\\") { i += 2; continue } if (c == "\"") q = ""; i++; continue }
        if (c == "\\") { i += 2; continue }
        if (c == "'\''") { q = "s"; i++; continue }
        if (c == "\"") { q = "d"; i++; continue }
        printf "%s", c
        i++
      }
    }'
}
_hook_cmdsub_leaky_paren() {   # consumed text before a candidate `)` — rc 0 = underspan leftover
  local pre="${1-}" tail opens closes
  case "$pre" in *'$__CMDSUB__'*) ;; *) return 1 ;; esac
  tail="${pre##*\$__CMDSUB__}"
  tail=$(_hook_unquoted_text "$tail")
  case "$tail" in *';;'*|*esac*) ;; *) return 1 ;; esac
  opens=$(printf '%s' "$tail" | tr -cd '(' | wc -c | tr -d ' ')
  closes=$(printf '%s' "$tail" | tr -cd ')' | wc -c | tr -d ' ')
  [ "$opens" -gt "$closes" ] && return 1
  return 0
}
# Every `case` guard below is a fork-free fast path for a regex that could not
# have matched anyway (no `$(`/backtick ⇒ masking is the identity; no quote
# character ⇒ the text cannot end inside one; a segment not starting `cd `/
# `function ` cannot match an anchored ^cd/^function). This hook runs on every
# Bash tool call, so the walk pays for a subprocess only when one is needed.
_hook_cd_walk() {
  local text rest pre d c
  text="${1-}"
  case "$text" in *'$('*|*'`'*) text=$(hook_mask_cmdsubs "$text") ;; esac
  rest="$text"
  while [ -n "$rest" ]; do
    rest="${rest#"${rest%%[![:space:]]*}"}"
    [ -n "$rest" ] || break
    case "$rest" in
      '('*|')'*|'{'*|'}'*)
        c="${rest%"${rest#?}"}"; pre="${text%"$rest"}"; rest="${rest#?}"
        if [ "$c" = ')' ] && _hook_cmdsub_leaky_paren "$pre"; then
          continue
        fi
        case "$pre" in *[\"\']*) _hook_ends_open_quote "$pre" && continue ;; esac
        printf '%s\n' "$c"
        continue ;;
    esac
    case "$rest" in
      cd[[:space:]]*)
        d=$(printf '%s' "$rest" | sed -nE "s/^cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;).*/\1/p")
        if [ -n "$d" ]; then
          rest=$(printf '%s' "$rest" | sed -E "s/^cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;)//")
          printf 'cd\t%s\n' "$d"
          continue
        fi ;;
      function[[:space:]]*)
        if printf '%s' "$rest" | grep -Eq '^function[[:space:]]+[A-Za-z_][A-Za-z0-9_]*'; then
          rest=$(printf '%s' "$rest" | sed -E 's/^function[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*(\(\))?//')
          printf 'function\n'
          continue
        fi ;;
      [A-Za-z_]*)
        # POSIX `name()` / `name ()` — consume the empty `()` with the name so
        # the `)` is not a group closer (`( cd X; f () { echo; }; git push )`).
        if printf '%s' "$rest" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)'; then
          rest=$(printf '%s' "$rest" | sed -E 's/^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)//')
          printf 'function\n'
          continue
        fi ;;
    esac
    printf 'other\n'
    rest=$(printf '%s' "$rest" | sed -E 's/^[^;&|)]*([;&|]+)?//')
  done
}
# hook_leading_cd_dir <cmd> <cwd>: the directory a LEADING chain of `cd <dir>`
# hops (separated by &&, ; or newline) lands in — ignoring any git `-C` (a `-C`
# is a per-command redirect that does NOT change the shell's cwd). Each hop must
# be a literal existing dir (relative hops resolve against the previous); an
# unresolvable hop ($VAR, $(…), `cd -`, a missing dir) ends the chain → cwd. The
# chain sees through one-level group syntax (ALI-35): `{ cd X && …; }` and
# `( cd X && … )` both run their body in X, so an opener is transparent; a
# subshell's hops are scoped to it — `( cd X; ); …` lands back where it started
# (the dir before the `(` is restored at the matching `)`) — a brace group's
# hops persist. The first event that is neither a hop nor a delimiter ends the
# chain (`f() { cd X; }` never starts one: `f(` is that event). Do NOT skip
# `other` until a matching `)`: `( cd X && git worktree add /tmp/x )` and
# `( cd X && bash -c "git push" )` need the cd inside the still-open
# subshell. A nested body AFTER a closed subshell is the prefix walk in
# core/gate.sh, not this helper. This is the cwd a subsequent nested body
# actually runs in when it is still in the leading chain (core/gate.sh,
# ALI-28), and the tail hook_target_dir falls back to when no `git -C` pins
# the target.
hook_leading_cd_dir() {
  local cmd="${1-}" cwd="${2-}" view ev tok d last="" sub_depth=0
  local -a sub_saved
  view=$(hook_code_view "$cmd" | tr '\n' ';')
  while IFS=$'\t' read -r ev tok; do
    case "$ev" in
      cd)  d=$(_hook_resolve_dir "$tok" "${last:-$cwd}") || { last=""; break; }
           last="$d" ;;
      '(') sub_depth=$((sub_depth + 1)); sub_saved[$sub_depth]="$last" ;;
      ')') if [ "$sub_depth" -gt 0 ]; then
             last="${sub_saved[$sub_depth]}"
             sub_depth=$((sub_depth - 1))
           fi ;;
      '{'|'}') ;;
      *)   break ;;
    esac
  done <<EOF
$(_hook_cd_walk "$view")
EOF
  printf '%s' "${last:-$cwd}"
}
# _hook_git_spans <cmd> [sub-ERE]: every `git [opts] <sub>` span (or, with no
# sub, every `git [opts]` prefix) in hook_code_view(cmd), one per line in
# command order — the ONE extraction shared by hook_target_dir (first span),
# hook_target_dirs (every span) and hook_target_unexpandable (every span), so
# the three can never disagree about what a span is. Works on the view
# (comments and heredoc bodies gone, quotes kept), so text in a comment or
# heredoc can never produce a span. A quoted string CAN still match here when it
# embeds a separator followed by `git … <sub>` (`"x; git -C /d push"`), but the
# all-span consumers (hook_target_dirs, hook_target_unexpandable) drop any span
# whose `git` sits inside an unclosed quote (_hook_ends_open_quote, ALI-34
# review), so a `git push` mentioned in a commit message no longer asks/denies.
_hook_view_semi() {
  # A separator glued to the next `git` (`push;git`; a newline is `;` after tr)
  # would be CONSUMED as the previous span's terminator and hide that next span
  # from grep -o: give it its own space. Only `<sep>git<ws>` is touched, so a
  # -C/cd token is never rewritten and hook_leading_cd_dir's `&&`/`;` chain
  # (which does not use this view) is unaffected. Shared by spans, dirs, and
  # unexpandable so they cannot disagree.
  hook_code_view "${1-}" | tr '\n' ';' | sed -E 's/([;&|])(git[[:space:]])/\1 \2/g'
}
_hook_git_spans_in_view() {
  local view="${1-}" sub="${2-}"
  if [ -n "$sub" ]; then
    printf '%s' "$view" | grep -oE "(^|[;&|(\`[:space:]])git[[:space:]]+${GIT_OPTS_RE}${sub}([[:space:];&|)>]|$)" 2>/dev/null
  else
    printf '%s' "$view" | grep -oE "(^|[;&|(\`[:space:]])git[[:space:]]+${GIT_OPTS_RE}" 2>/dev/null
  fi
  return 0
}
_hook_git_spans() {
  _hook_git_spans_in_view "$(_hook_view_semi "$1")" "${2-}"
}
# _hook_cwd_after_prefix <prefix> <cwd>: cwd a later no-`-C` span inherits after
# the prefix runs. Every command-position `cd <token> (&&|;)` event from
# _hook_cd_walk updates the running dir; any other command is skipped.
# Unresolvable hop ($VAR / missing dir / cd -) ends the walk at <cwd> (fail
# toward cwd). One-level group syntax (ALI-35): `(` saves the running dir and
# the matching `)` restores it — `( cd <approved> && git push ); git push`
# leaves the second push in the outer cwd — while `{ … }` hops persist (a brace
# group runs in the current shell). A `{` that directly follows `)` or a
# `function` event opens a FUNCTION body (`f() { cd X; }` and `function f { cd
# X; }`), which only defines: its hops are ignored through its matching `}`
# (nesting counted), so a never-run `cd` cannot move a push. Nested subshells
# use a cwd stack (`sub_saved[$depth]`), not one slot at depth 1. Still not a
# shell simulator: no pushd, no pipeline cwd, no if/loops. ALI-34 F1:
# `git -C <approved> push; cd <gated> && git push` — the second span's prefix
# contains `cd <gated>`, so this answers <gated>, not the leading-cd of the
# whole string (which never left <approved>).
_hook_cwd_after_prefix() {
  local prefix="${1-}" cwd="${2-}" last="" d ev tok sub_depth=0 fn=0 after_close=0
  local -a sub_saved
  while IFS=$'\t' read -r ev tok; do
    case "$ev" in
      cd)  after_close=0
           [ "$fn" -gt 0 ] && continue
           d=$(_hook_resolve_dir "$tok" "${last:-$cwd}") || { last=""; break; }
           last="$d" ;;
      '(') after_close=0; sub_depth=$((sub_depth + 1)); sub_saved[$sub_depth]="$last" ;;
      ')') after_close=1
           if [ "$sub_depth" -gt 0 ]; then
             last="${sub_saved[$sub_depth]}"
             sub_depth=$((sub_depth - 1))
           fi ;;
      '{') if [ "$fn" -gt 0 ]; then fn=$((fn + 1)); elif [ "$after_close" = 1 ]; then fn=1; fi
           after_close=0 ;;
      '}') [ "$fn" -gt 0 ] && fn=$((fn - 1)); after_close=0 ;;
      function) after_close=1 ;;
      *)   after_close=0 ;;
    esac
  done <<EOF
$(_hook_cd_walk "$prefix")
EOF
  printf '%s' "${last:-$cwd}"
}
# _hook_span_target_dir <span> <cmd> <cwd>: FIRST-MATCH helper. With a `-C` in
# the span its tokens compose left to right against <cwd>; a token that cannot
# be resolved ends the chain at <cwd>. Without `-C` the answer is the leading
# `cd` chain of the WHOLE command (hook_leading_cd_dir) — do NOT prefix-walk
# here: identity/scratch/attribution/worktree/secrets-shell/identity-env depend
# on this first-match contract.
_hook_span_target_dir() {
  local m="${1-}" cmd="${2-}" cwd="${3-}" d base
  if printf '%s' "$m" | grep -Eq -- '-C[[:space:]]*[^[:space:]]'; then
    base="$cwd"
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      d=$(_hook_resolve_dir "$d" "$base") || { printf '%s' "$cwd"; return 0; }
      base="$d"
    done <<EOF
$(printf '%s' "$m" | grep -oE -- "-C[[:space:]]*${GIT_DIR_TOKEN_RE}" | sed -E 's/^-C[[:space:]]*//')
EOF
    printf '%s' "$base"; return 0
  fi
  hook_leading_cd_dir "$cmd" "$cwd"
}
# _hook_ends_open_quote <text>: rc 0 iff <text> ends INSIDE an unclosed single-
# or double-quoted string — so a `git … push` that immediately follows is quoted
# TEXT (a commit message, a -m/-F arg), NOT a command. Mirrors shell/hook_code_view
# quoting: inside "…" a backslash escapes the next char, inside '…' nothing does.
# Single line (the view is newline-joined to ';'). The all-span helpers use it to
# drop a span whose `git` keyword is quoted, exactly as hook_code_only and publish
# detection ignore a quoted `git push`; a real push keeps an UNQUOTED `git`, so its
# quoted `-C` dir value is still read (no fail-open on `git -C "…" push`).
_hook_ends_open_quote() {
  printf '%s' "${1-}" | awk '
    { line = $0; n = length(line); i = 1; q = ""
      while (i <= n) {
        c = substr(line, i, 1)
        if (q == "s") { if (c == "'\''") q = ""; i++; continue }
        if (q == "d") { if (c == "\\") { i += 2; continue } if (c == "\"") q = ""; i++; continue }
        if (c == "\\") { i += 2; continue }
        if (c == "'\''") { q = "s"; i++; continue }
        if (c == "\"") { q = "d"; i++; continue }
        i++
      }
    }
    END { exit (q == "" ? 1 : 0) }'
}
# hook_target_dir <cmd> <cwd> [sub-ERE]: the FIRST matching span's target
# (_hook_span_target_dir). Works on hook_code_view (comments and heredoc bodies
# gone, quotes kept), so text in a comment or heredoc can never redirect the
# answer. With <sub-ERE>, `-C` is read only from THAT git subcommand's own
# options (`git push; git -C /x status` does not move the push); repeated `-C`
# compose. Otherwise a leading chain of `cd <dir>` hops (hook_leading_cd_dir) is
# followed. A target that cannot be resolved — `$VAR`, `$(…)`, `cd -`, a missing
# dir — ends the chain and the answer is cwd: absence of evidence is never a
# guess (fail toward cwd). FIRST-MATCH IS THE CONTRACT for the single-target
# cores. The publish gate uses hook_target_dirs.
hook_target_dir() {
  local cmd="${1-}" cwd="${2-}" sub="${3-}" m
  m=$(_hook_git_spans "$cmd" "$sub" | head -1)
  _hook_span_target_dir "$m" "$cmd" "$cwd"
}
# hook_target_dirs <cmd> <cwd> [sub-ERE]: one target per matching span, command
# order, for the publish gate. The text before the span is walked with
# _hook_cwd_after_prefix (ALI-34 F1; through a one-level group, ALI-35). A span
# with `-C` then composes those `-C` tokens against THAT prefix cwd, not the
# outer cwd — so
# `cd <gated> && git -C . push` is the gated repo, not `.` relative to the
# hook cwd. A span without `-C` is the prefix cwd itself. Also one line per
# unquoted `gh pr create` (the cwd before THAT occurrence): `( cd X && true );
# gh pr create` restores at `)`; `( cd X && gh pr create )` keeps X. Truncating
# at the FIRST `gh pr create` would false-allow
# `( cd X && gh pr create ); gh pr create` from a gated cwd. Git spans AND a
# later `gh pr create` are both emitted (a later gh after `git push` must not
# inherit the first target). No unquoted publish span → leading-cd endpoint.
# Duplicates kept.
hook_target_dirs() {
  local cmd="${1-}" cwd="${2-}" sub="${3-}" view spans m prefix rel rest consumed prefix_cwd emitted
  view=$(_hook_view_semi "$cmd")
  spans=$(_hook_git_spans_in_view "$view" "$sub")
  emitted=""
  if [ -n "$spans" ]; then
    rest="$view"; consumed=""
    while IFS= read -r m; do
      [ -n "$m" ] || continue
      rel="${rest%%"$m"*}"
      prefix="${consumed}${rel}"
      consumed="${prefix}${m}"
      rest="${rest#"$rel$m"}"
      # A span whose `git` sits inside an unclosed quote is quoted TEXT (a commit
      # message, a -m arg), not a command — skip it (ALI-34 review). Real pushes
      # keep an unquoted `git`, so a quoted `-C` dir is still read below.
      _hook_ends_open_quote "$prefix" && continue
      prefix_cwd=$(_hook_cwd_after_prefix "$prefix" "$cwd")
      if printf '%s' "$m" | grep -Eq -- '-C[[:space:]]*[^[:space:]]'; then
        _hook_span_target_dir "$m" "$cmd" "$prefix_cwd"; printf '\n'
      else
        printf '%s\n' "$prefix_cwd"
      fi
      emitted=1
    done <<EOF
$spans
EOF
  fi
  rest="$view"; consumed=""
  while :; do
    m=$(printf '%s' "$rest" | grep -oE 'gh[[:space:]]+pr[[:space:]]+create' 2>/dev/null | head -1)
    [ -n "$m" ] || break
    rel="${rest%%"$m"*}"
    prefix="${consumed}${rel}"
    consumed="${prefix}${m}"
    rest="${rest#"$rel$m"}"
    _hook_ends_open_quote "$prefix" && continue
    _hook_cwd_after_prefix "$prefix" "$cwd"; printf '\n'
    emitted=1
  done
  [ -n "$emitted" ] || { _hook_cwd_after_prefix "$view" "$cwd"; printf '\n'; }
  return 0
}
# _hook_dir_token_unexpandable <token>: true (rc 0) iff the quote-stripped token
# cannot be resolved to a literal path here because it embeds a shell expansion
# — a `$` or backtick that is NOT an expandable $HOME/${HOME} (exact, or a
# `$HOME/…`/`${HOME}/…` prefix). This is exactly the expandability rule
# _hook_resolve_dir applies (its $HOME cases plus the `*'$'*|*'`'*` reject); keep
# the two in sync — `$HOMEBREW` must stay unexpandable, `$HOME/x` expandable.
# The pwd family ($(pwd), `pwd`, $PWD, ${PWD}) is reported unexpandable even
# though it equals cwd: mirroring _hook_resolve_dir is worth a safe spurious ask.
_hook_dir_token_unexpandable() {
  local d="${1-}"
  d=${d#\"}; d=${d%\"}; d=${d#\'}; d=${d%\'}
  case "$d" in
    '$HOME'|'${HOME}'|'$HOME/'*|'${HOME}/'*) return 1 ;;
    *'$'*|*'`'*) return 0 ;;
  esac
  return 1
}
# hook_target_unexpandable <cmd> <cwd> [sub-ERE]: prints the first target token
# that is unexpandable (per _hook_dir_token_unexpandable) and returns 0; prints
# nothing and returns 1 otherwise. Extraction is hook_target_dir's own
# (_hook_git_spans, every span): every command-position `cd` hop _hook_cd_walk
# reports in the text before EVERY span (so `cd $VAR && git -C . push` still
# asks) — including hops inside a one-level `{ … }` / `( … )` group (ALI-35)
# and inside a function body (a safe spurious ask) — then the `-C` token list
# of a span that carries `-C` (capital -C only — `-c k=$v` is git config, never
# a dir), else the leading `cd` chain hops (through group delimiters, up to the
# first other command). UNLIKE hook_target_dir the cd scan sees EVERY hop and
# never stops at a missing literal, so a later `$VAR`
# hop after a missing/`cd -` hop is still caught. The publish gate uses this to
# refuse to turn a target it cannot resolve into an allow. SCOPE (deliberate):
# only a shell-expansion token ($/backtick) is reported. A bare `cd -`, a
# missing literal dir, and a relative `-C` under an unexpandable `cd` prefix keep
# hook_target_dir's fail-toward-cwd — "unresolvable target ⇒ ask" holds for the
# `-C`/`cd` shell-expansion case, not universally. This helper does NOT descend
# into a nested shell body; the publish gate handles a body-local publish by
# RE-RUNNING this helper (and hook_target_dir) on the body string itself
# (core/gate.sh, ALI-28), so `bash -c "git -C $VAR push"` still asks — a relative
# body target under a leading outer `cd` is the residual.
hook_target_unexpandable() {
  local cmd="${1-}" cwd="${2-}" sub="${3-}" view matches m d rest prefix rel consumed ev tok
  view=$(_hook_view_semi "$cmd")
  matches=$(_hook_git_spans_in_view "$view" "$sub")
  rest="$view"; consumed=""
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    rel="${rest%%"$m"*}"
    prefix="${consumed}${rel}"
    consumed="${prefix}${m}"
    rest="${rest#"$rel$m"}"
    # Quoted `git` (a commit message, a -m arg) is not a real span — skip its
    # prefix-cd scan and its -C tokens (ALI-34 review), matching hook_target_dirs.
    _hook_ends_open_quote "$prefix" && continue
    while IFS=$'\t' read -r ev tok; do
      [ "$ev" = cd ] || continue
      _hook_dir_token_unexpandable "$tok" && { printf '%s' "$tok"; return 0; }
    done <<EOF
$(_hook_cd_walk "$prefix")
EOF
    if printf '%s' "$m" | grep -Eq -- '-C[[:space:]]*[^[:space:]]'; then
      while IFS= read -r d; do
        [ -n "$d" ] || continue
        _hook_dir_token_unexpandable "$d" && { printf '%s' "$d"; return 0; }
      done <<EOF
$(printf '%s' "$m" | grep -oE -- "-C[[:space:]]*${GIT_DIR_TOKEN_RE}" | sed -E 's/^-C[[:space:]]*//')
EOF
    fi
  done <<EOF
$matches
EOF
  # No git-push span (`cd $VAR && gh pr create`): the LEADING hops, through
  # group delimiters, up to the first other command.
  while IFS=$'\t' read -r ev tok; do
    case "$ev" in
      cd) _hook_dir_token_unexpandable "$tok" && { printf '%s' "$tok"; return 0; } ;;
      '('|')'|'{'|'}') ;;
      *) break ;;
    esac
  done <<EOF
$(_hook_cd_walk "$view")
EOF
  return 1
}
# True only inside a WORK TREE: inside a .git directory `rev-parse` prints
# "false" with exit 0, which must not count.
hook_in_git_repo() { [ "$(git -C "${1:-.}" rev-parse --is-inside-work-tree 2>/dev/null)" = true ]; }
# hook_work_tree_of <dir>: the work tree for a directory INSIDE a .git dir
# (`cd repo/.git && git push` still pushes); prints nothing otherwise.
hook_work_tree_of() {
  local d="${1:-.}" g
  [ "$(git -C "$d" rev-parse --is-inside-git-dir 2>/dev/null)" = true ] || { printf ''; return 1; }
  g=$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null) || { printf ''; return 1; }
  case "$g" in
    */.git) printf '%s' "${g%/.git}" ;;
    */.git/worktrees/*) [ -r "$g/gitdir" ] && printf '%s' "$(dirname "$(cat "$g/gitdir" 2>/dev/null)")" ;;
    *) printf '' ;;
  esac
}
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
  # A last line without a newline would glue onto our first entry.
  [ -s "$excl" ] && [ -n "$(tail -c1 "$excl" 2>/dev/null)" ] && printf '\n' >> "$excl" 2>/dev/null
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
AGENT_IDENTITY_ENV="${AGENT_IDENTITY_ENV:-${HOME:-}/.config/agent-identity.env}"
_hook_identity_state=""   # "" = not tried yet | ok | missing
hook_identity_available() {
  if [ -z "$_hook_identity_state" ]; then
    _hook_identity_state=missing
    unset ZONES   # an inherited ZONES must not count as configuration
    # The file is sourced in-process: refuse anything that is not plain
    # KEY="value" assignments and comments (an `exit` there would kill the hook).
    if [ -r "$AGENT_IDENTITY_ENV" ] \
       && ! grep -Eqv '^[[:space:]]*(#.*|[A-Za-z_][A-Za-z0-9_]*=("[^"`$(]*"|[^[:space:]"`$(]*)|[A-Za-z_][A-Za-z0-9_]*="\$HOME[^"`$(]*"|)[[:space:]]*$' "$AGENT_IDENTITY_ENV" 2>/dev/null; then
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
  for z in $(hook_zones); do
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
#   env_under<TAB>DIR<TAB>KEY=VALUE (repeatable: KEY takes VALUE when the
#                                   command's physical cwd is under DIR; DIR `*`
#                                   is the fallback — resolved at source time)
#   followup<TAB>text               updated_command<TAB>rewritten command (repeatable:
#                                   one record per line, joined in order)
# No decision line means allow. Cores exit 0; adapters treat failure as allow.
hook_core() {
  local core="$AGENT_HOOKS_ROOT/core/${1}.sh"
  [ -f "$core" ] || { printf 'decision\tallow\n'; return 0; }
  bash "$core" 2>/dev/null || true
}
hook_field()    { printf '%s\n' "${1-}" | awk -F'\t' -v k="$2" '$1 == k { sub(/^[^\t]*\t/, ""); print }'; }
# Missing decision = allow; a malformed one ("Deny", "block") = ask, so a broken
# core is visible instead of silently allowing.
hook_decision() {
  local d; d=$(hook_field "${1-}" decision | head -1 | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
  case "$d" in ''|allow) printf 'allow' ;; deny|ask) printf '%s' "$d" ;; *) printf 'ask' ;; esac
}
# hook_reason <result>: reason lines joined with " / " (a core may emit several).
hook_reason() { hook_field "${1-}" reason | awk 'NF { printf "%s%s", (n++ ? " / " : ""), $0 }'; }
_hook_json_str() {
  if command -v jq >/dev/null 2>&1; then jq -n --arg s "${1-}" '$s'
  else python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "${1-}"; fi
}

# ============================================================================ Claude Code emitters
# PreToolUse: JSON decision — allow (optionally with updatedInput), deny, ask.
claude_emit_pretool() {
  local res="${1-}" dec reason upd
  dec=$(hook_decision "$res"); reason=$(hook_reason "$res"); upd=$(hook_field "$res" updated_command)
  case "$dec" in deny|ask) [ -n "$reason" ] || reason="hook: malformed or missing decision from the core" ;; esac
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
# SessionStart / CwdChanged: stdout becomes context; env lines are appended to
# CLAUDE_ENV_FILE. Claude Code keeps one such file per hook (setup < sessionstart
# < cwdchanged < filechanged, then hook index) and splices their concatenation
# into EVERY Bash call's command string, so the file is re-evaluated where the
# shell actually is at the start of each call.
claude_emit_session() {
  local res="${1-}" ctx kv
  ctx=$(hook_field "$res" context); [ -n "$ctx" ] && printf '%s\n' "$ctx"
  if [ -n "${CLAUDE_ENV_FILE:-}" ]; then
    hook_field "$res" env | while IFS= read -r kv; do
      # Only KEY=VALUE with an identifier key: this file is sourced before every
      # Bash call, so the key must never carry shell syntax.
      case "$kv" in *=*) ;; *) continue ;; esac
      k="${kv%%=*}"
      case "$k" in ''|[0-9]*|*[!A-Za-z0-9_]*) continue ;; esac
      printf 'export %s=%q\n' "$k" "${kv#*=}" >> "$CLAUDE_ENV_FILE" 2>/dev/null || true
    done
    _claude_env_under "$res" >> "$CLAUDE_ENV_FILE" 2>/dev/null || true
  fi
  return 0
}
# env_under<TAB>DIR<TAB>KEY=VALUE → one `case` per KEY on the shell's physical
# cwd: the first DIR (physical path) the cwd is under wins, `*` is the fallback
# (always rendered last). The cwd is probed with the external /bin/pwd: it is
# getcwd-based, so its spelling matches the realpath'd roots even on a
# case-insensitive filesystem with a case-variant inherited $PWD (bash's builtin
# keeps that spelling), and it cannot be shadowed by a `pwd` function or alias
# from the user's shell snapshot; `builtin pwd -P` is the fallback where
# /bin/pwd is absent. Computing the value at source time is what makes it
# survive Claude Code's silent cwd reset: after a `cd` outside the allowed
# directories the shell is put back into the original dir with NO CwdChanged
# and the cwdchanged env file left as it was — a static export written at that
# last CwdChanged would be wrong until the shell next changes directory (only a
# CwdChanged rewrites the file), i.e. for the rest of a session that never cds.
_claude_env_under() {
  local res="${1-}" keys k dir kv
  keys=$(hook_field "$res" env_under | awk -F'\t' '{ v = $2; sub(/=.*/, "", v); if (v != "" && !seen[v]++) print v }')
  [ -n "$keys" ] || return 0
  for k in $keys; do
    case "$k" in ''|[0-9]*|*[!A-Za-z0-9_]*) continue ;; esac
    printf 'case "$(/bin/pwd -P 2>/dev/null || builtin pwd -P 2>/dev/null)" in\n'
    hook_field "$res" env_under \
      | awk -F'\t' -v k="$k" '$2 ~ ("^" k "=") { if ($1 == "*") f = $0; else print } END { if (f != "") print f }' \
      | while IFS=$'\t' read -r dir kv; do
          # %q on both the pattern and the value: quoted text is literal in a
          # case pattern, so a root with spaces or glob characters still matches
          # exactly itself and its subtree.
          if [ "$dir" = '*' ]; then printf '  *) export %s=%q ;;\n' "$k" "${kv#*=}"
          else printf '  %q|%q/*) export %s=%q ;;\n' "$dir" "$dir" "$k" "${kv#*=}"; fi
        done
    printf 'esac\n'
  done
  return 0
}

# ============================================================================ Cursor emitters
# beforeShellExecution / beforeReadFile / preToolUse:
#   {permission, user_message, agent_message[, updated_input]}
cursor_emit_permission() {   # $1 result, $2 (optional) tool_input JSON to rewrite (preToolUse only)
  local res="${1-}" base="${2-}" dec reason upd
  dec=$(hook_decision "$res"); reason=$(hook_reason "$res"); upd=$(hook_field "$res" updated_command)
  case "$dec" in deny|ask) [ -n "$reason" ] || reason="hook: malformed or missing decision from the core" ;; esac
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
# sessionStart: {additional_context, env}; afterFileEdit: {additional_context}.
# env_under is not rendered: Cursor's env is a static map that reaches hook
# processes only, never the Shell tool (identity-rewrite covers that side).
cursor_emit_context() {
  local res="${1-}" ctx envj
  ctx=$(hook_field "$res" context)
  if command -v jq >/dev/null 2>&1; then
    # `key`/`value` names: jq 1.7's from_entries rejects the k/v short forms.
    # Same identifier rule as claude_emit_session so both dialects drop the same lines.
    envj=$(hook_field "$res" env | jq -Rn '[inputs | select(length > 0) | capture("^(?<key>[A-Za-z_][A-Za-z0-9_]*)=(?<value>.*)$")] | from_entries' 2>/dev/null) || envj='{}'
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
