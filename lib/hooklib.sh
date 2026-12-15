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
  hook_code_view "${1-}" \
    | grep -oE '(^|[;&|(`[:space:]])((ba|z)?sh[[:space:]]+-[a-z]*c[a-z]*[[:space:]]+|eval[[:space:]]+)("([^"\\]|\\.)*"|'\''[^'\'']*'\'')' 2>/dev/null \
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
# `gh [opts] pr [opts] <verb>` — gh routes to `pr <verb>` past ANY option word
# placed between `gh`, `pr` and the verb, not only its repo override: a
# `--flag=value` or `-Xvalue` word, and a `--flag value` / `-X value` pair (the
# word after a flag is taken as its value). `gh pr --title x create`,
# `gh -R o/r pr new`, `gh pr -B main create`, `gh pr --fill=true create` all
# open a pull request, so a matcher that wants `pr` right after `gh` and the
# verb right after `pr` misses them. An option is matched here with an OPTIONAL
# value word. That is a superset of what gh routes — `gh pr -R new list` (a
# repository literally named `new`) and `gh pr --help create` over-match — and
# it is the price of not depending on gh's table of boolean flags. The text is
# hook_code_only output (quoted strings emptied to `""`), so a word holds no
# blank, and a word never crosses a command separator. <verb-ERE> must carry
# its own parentheses when it is an alternation: '(create|new)'. A value given
# by a command substitution with blanks (`-R $(git config x)`) is one word only
# in the hook_mask_cmdsubs form: callers test the raw command OR the masked one.
GH_OPTS_RE="(-[^[:space:];&|()\`]*([[:space:]]+[^-[:space:];&|()\`][^[:space:];&|()\`]*)?[[:space:]]+)*"
hook_is_gh_pr_subcommand() { hook_cmd_matches "$(hook_code_only "${1-}")" "gh[[:space:]]+${GH_OPTS_RE}pr[[:space:]]+${GH_OPTS_RE}${2}"; }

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
# hook_leading_cd_dir <cmd> <cwd>: the directory a LEADING chain of `cd <dir>`
# hops (separated by &&, ; or newline) lands in — ignoring any git `-C` (a `-C`
# is a per-command redirect that does NOT change the shell's cwd). Each hop must
# be a literal existing dir (relative hops resolve against the previous); an
# unresolvable hop ($VAR, $(…), `cd -`, a missing dir) ends the chain → cwd. This
# is the cwd a subsequent nested body actually runs in (core/gate.sh, ALI-28),
# and the tail hook_target_dir falls back to when no `git -C` pins the target.
hook_leading_cd_dir() {
  local cmd="${1-}" cwd="${2-}" view rest d last=""
  view=$(hook_code_view "$cmd" | tr '\n' ';')
  rest="$view"
  while :; do
    d=$(printf '%s' "$rest" | sed -nE "s/^[[:space:]]*cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;).*/\1/p")
    [ -n "$d" ] || break
    rest=$(printf '%s' "$rest" | sed -E "s/^[[:space:]]*cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;)//")
    d=$(_hook_resolve_dir "$d" "${last:-$cwd}") || { last=""; break; }
    last="$d"
  done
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
# the prefix runs. Command-position `cd <token> (&&|;)` (same CD_DIR_TOKEN_RE
# as hook_leading_cd_dir) updates the running dir; any other command is skipped.
# Unresolvable hop ($VAR / missing dir / cd -) ends that hop at <cwd> (fail
# toward cwd). Not a shell simulator: no subshells, no pushd, no pipeline cwd.
# ALI-34 F1: `git -C <approved> push; cd <gated> && git push` — the second span's
# prefix contains `cd <gated>`, so this answers <gated>, not the leading-cd of
# the whole string (which never left <approved>).
_hook_cwd_after_prefix() {
  local rest="${1-}" cwd="${2-}" last="" d
  while [ -n "$rest" ]; do
    rest="${rest#"${rest%%[![:space:]]*}"}"
    [ -n "$rest" ] || break
    d=$(printf '%s' "$rest" | sed -nE "s/^cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;).*/\1/p")
    if [ -n "$d" ]; then
      rest=$(printf '%s' "$rest" | sed -E "s/^cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;)//")
      d=$(_hook_resolve_dir "$d" "${last:-$cwd}") || { last=""; break; }
      last="$d"
      continue
    fi
    # Always advance: a leading `&` or `|` is not `&&` or `;`, and
    # `[^;&]*(&&|;)?` matches zero width there → infinite loop (attack-2).
    rest=$(printf '%s' "$rest" | sed -E 's/^[^;&|]*([;&|]+)?//')
  done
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
# _hook_cwd_after_prefix (ALI-34 F1). A span with `-C` then composes those
# `-C` tokens against THAT prefix cwd, not the outer cwd — so
# `cd <gated> && git -C . push` is the gated repo, not `.` relative to the
# hook cwd. A span without `-C` is the prefix cwd itself. No matching span →
# one line, the leading-cd endpoint. Duplicates kept.
hook_target_dirs() {
  local cmd="${1-}" cwd="${2-}" sub="${3-}" view spans m prefix rel rest consumed prefix_cwd emitted
  view=$(_hook_view_semi "$cmd")
  spans=$(_hook_git_spans_in_view "$view" "$sub")
  if [ -z "$spans" ]; then
    hook_leading_cd_dir "$cmd" "$cwd"; printf '\n'; return 0
  fi
  rest="$view"; consumed=""; emitted=""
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
  # Every span was quoted text (no real push) → behave like the no-span case.
  [ -n "$emitted" ] || { hook_leading_cd_dir "$cmd" "$cwd"; printf '\n'; }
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
# (_hook_git_spans, every span): command-position `cd` tokens in the text
# before EVERY span (so `cd $VAR && git -C . push` still asks), then the `-C`
# token list of a span that carries `-C` (capital -C only — `-c k=$v` is git
# config, never a dir), else the leading `cd` chain hops. UNLIKE hook_target_dir the cd
# loop scans EVERY hop and never stops at a missing literal, so a later `$VAR`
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
  local cmd="${1-}" cwd="${2-}" sub="${3-}" view matches m d rest prefix rel consumed scan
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
    scan="$prefix"
    while [ -n "$scan" ]; do
      scan="${scan#"${scan%%[![:space:]]*}"}"
      [ -n "$scan" ] || break
      d=$(printf '%s' "$scan" | sed -nE "s/^cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;).*/\1/p")
      if [ -n "$d" ]; then
        scan=$(printf '%s' "$scan" | sed -E "s/^cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;)//")
        _hook_dir_token_unexpandable "$d" && { printf '%s' "$d"; return 0; }
        continue
      fi
      scan=$(printf '%s' "$scan" | sed -E 's/^[^;&|]*([;&|]+)?//')
    done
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
  rest="$view"
  while :; do
    d=$(printf '%s' "$rest" | sed -nE "s/^[[:space:]]*cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;).*/\1/p")
    [ -n "$d" ] || break
    rest=$(printf '%s' "$rest" | sed -E "s/^[[:space:]]*cd[[:space:]]+${CD_DIR_TOKEN_RE}[[:space:]]*(&&|;)//")
    _hook_dir_token_unexpandable "$d" && { printf '%s' "$d"; return 0; }
  done
  return 1
}
# _hook_gh_pr_scan <text>: reads ONE gh command — <text> is view text (quotes
# kept, one line) starting right after a command-position `gh` — as shell words,
# up to the first unquoted `;`, `&`, `|`, `)` or the closing backtick of an
# enclosing substitution. Prints nothing unless the words are
# `[opts] pr [opts] create|new` (the same option grammar as GH_OPTS_RE, on real
# words); otherwise, one fact per line:
#   open                      always, first
#   head<TAB><branch>         a LITERAL value of `--head <b>`, `--head=<b>`,
#                             `-H <b>`, `-H<b>`, `-H=<b>` (also behind gh's
#                             boolean shorthands, `-dH <b>`) — anywhere in the
#                             command, before or after `pr` and the verb
#   unreadable<TAB><word>     a word that may carry --head but cannot be read
# What is read and what is not:
# - A quoted string is one word, so a `--head` inside a value (`--title "use
#   --head x"`) is text; so is a `--head` on a later command, or after `--`.
# - A redirection ends a word, not the command, and its target is no argument.
# - `$(…)`, a backtick pair, `<(…)` and `>(…)` are stepped over as part of their
#   word. Inside `$(…)` quoted strings, nested substitutions and a heredoc body
#   (the usual `--body "$(cat <<'EOF' … EOF)"`) are stepped over too, so a `)`,
#   a quote or a `--head` in there neither ends the scan nor is read as a flag.
#   A substitution that never closes makes the command unreadable.
# - Unreadable: the value of --head/-H when it embeds an expansion ($VAR, $(…),
#   backtick, $'…'); a word that is an expansion and is neither the value of the
#   flag before it nor glued to another flag (`$EXTRA`, `"$@"`, `-d$X` — it may
#   expand to `--head <b>`); a brace expansion (`{--head,b}`) unless it is glued
#   to another `--flag=`. An expansion that is the value of another flag
#   (`--title "$T"`, `--body "$(…)"`, `-b"$B"`, `-R $(…)`) is not a head.
_hook_gh_pr_scan() {
  printf '%s\n' "${1-}" | awk '
    function setdyn() { if (!dyn) { dyn = 1; lp = cur } }
    function flush() {
      if (has) { nt++; tok[nt] = cur; dynt[nt] = dyn; lpt[nt] = lp; brt[nt] = br; bpt[nt] = bp; rdt[nt] = rnext; rnext = 0 }
      cur = ""; has = 0; dyn = 0; lp = ""; bo = 0; bc = 0; br = 0; bp = ""
    }
    function unread(t) { gsub(/\t/, " ", t); if (length(t) > 60) t = substr(t, 1, 57) "..."; print "unreadable\t" t }
    # every word in tok[a..b] is an option word or the one word after an option word
    function optseq(a, b,    k) {
      for (k = a; k <= b; k++) {
        if (substr(tok[k], 1, 1) == "-") continue
        if (k > a && substr(tok[k - 1], 1, 1) == "-") continue
        return 0
      }
      return 1
    }
    # index just past the double-quoted string that opens at j; 0 when it never closes
    function dq_end(j,    d, k) {
      j++
      while (j <= n) {
        d = substr(line, j, 1)
        if (d == "\\") { j += 2; continue }
        if (d == "\"") return j + 1
        if (d == "`" || substr(line, j, 2) == "$(") { k = sub_end(j); if (!k) return 0; j = k; continue }
        j++
      }
      return 0
    }
    # A heredoc opener at j inside a substitution. View text has already dropped
    # the word and the body of an opener seen outside quotes (a bare `<<` is
    # left); one inside a double-quoted substitution still has both, its lines
    # joined by `;`. Returns the index to go on from — the `;` that ends the
    # terminator line — or 0 when that line is missing.
    function hd_end(j,    w, t, s, e, seg) {
      j += 2; if (substr(line, j, 1) == "-") j++
      while (j <= n && substr(line, j, 1) ~ /[ \t]/) j++
      w = substr(line, j)
      if (!match(w, /^["'\'']?[A-Za-z_][A-Za-z0-9_]*["'\'']?/)) return j
      t = substr(w, 1, RLENGTH); gsub(/["'\'']/, "", t); j += RLENGTH
      s = index(substr(line, j), ";"); if (!s) return 0
      s = j + s
      while (s <= n + 1) {
        e = index(substr(line, s), ";")
        seg = (e ? substr(line, s, e - 1) : substr(line, s))
        gsub(/^[ \t]+|[ \t]+$/, "", seg)
        if (seg == t) return (e ? s + e - 1 : n + 1)
        if (!e) return 0
        s = s + e
      }
      return 0
    }
    # index just past the substitution that opens at i — a backtick, or the
    # two-character opener of $(…), <(…), >(…); 0 when it never closes
    function sub_end(i,    j, d, k, depth) {
      if (substr(line, i, 1) == "`") {
        j = i + 1
        while (j <= n && substr(line, j, 1) != "`") { if (substr(line, j, 1) == "\\") j++; j++ }
        return (j <= n ? j + 1 : 0)
      }
      depth = 1; j = i + 2
      while (j <= n) {
        d = substr(line, j, 1)
        if (d == "\\") { j += 2; continue }
        if (d == "'\''") { k = index(substr(line, j + 1), "'\''"); if (!k) return 0; j += k + 1; continue }
        if (d == "\"") { k = dq_end(j); if (!k) return 0; j = k; continue }
        if (d == "`") { k = sub_end(j); if (!k) return 0; j = k; continue }
        if (substr(line, j, 3) == "<<<") { j += 3; continue }
        if (substr(line, j, 2) == "<<") { k = hd_end(j); if (!k) return 0; j = k; continue }
        if (d == "(") depth++
        else if (d == ")") { depth--; if (depth == 0) return j + 1 }
        j++
      }
      return 0
    }
    BEGIN {
      nb = split("--draft --fill --fill-first --fill-verbose --dry-run --editor --web --no-maintainer-edit --help", bl, " ")
      for (x = 1; x <= nb; x++) boollong[bl[x]] = 1
    }
    NR == 1 {
      line = $0; n = length(line); i = 1; q = ""; nt = 0; bad = ""; rnext = 0
      cur = ""; has = 0; dyn = 0; lp = ""; bo = 0; bc = 0; br = 0; bp = ""
      while (i <= n) {
        c = substr(line, i, 1); c2 = substr(line, i, 2)
        if (q == "s") { if (c == "'\''") q = ""; else cur = cur c; i++; continue }
        if (c == "\\") { cur = cur substr(line, i + 1, 1); has = 1; i += 2; continue }
        if (c == "`" || c2 == "$(" || (q == "" && (c2 == "<(" || c2 == ">("))) {
          e = sub_end(i)
          if (e) { setdyn(); has = 1; cur = cur substr(line, i, e - i); i = e; continue }
          if (c == "`" && q == "") break      # the closing backtick of an enclosing substitution
          bad = "a substitution that does not close"; break
        }
        if (q == "d") {
          if (c == "\"") q = ""; else { if (c == "$") setdyn(); cur = cur c }
          i++; continue
        }
        if (c == "'\''") { q = "s"; has = 1; i++; continue }
        if (c == "\"") { q = "d"; has = 1; i++; continue }
        if (c ~ /[ \t]/) { flush(); i++; continue }
        # A redirection ends the word but not the command, and the word after it
        # is its target, not an argument: `--head b>log`, `2>&1`, `&>log`, `>>log`.
        # A bare `<<` is a heredoc opener whose word the view already dropped.
        if (c == "&" && substr(line, i + 1, 1) == ">") {
          flush(); i += 2; if (substr(line, i, 1) == ">") i++
          rnext = 1; continue
        }
        if (c == "<" || c == ">") {
          flush()
          if (c2 == "<<") { i += 2; continue }
          i++; if (substr(line, i, 1) == ">") i++
          if (substr(line, i, 1) ~ /[&|]/) i++
          rnext = 1; continue
        }
        if (c ~ /[;&|()]/) break
        if (c == "$") setdyn()
        if (c == "{") { if (!bo) { bo = 1; bp = cur } }
        else if (bo && (c == "," || c2 == "..")) bc = 1
        else if (c == "}" && bo && bc) br = 1
        cur = cur c; has = 1; i++
      }
      flush()

      p = 0; v = 0
      for (a = 1; a <= nt && !v; a++) {
        if (dynt[a] || tok[a] != "pr" || !optseq(1, a - 1)) continue
        for (b = a + 1; b <= nt; b++)
          if (!dynt[b] && (tok[b] == "create" || tok[b] == "new") && optseq(a + 1, b - 1)) { p = a; v = b; break }
      }
      if (!v) exit
      print "open"
      if (bad != "") unread(bad)

      pf = 0
      for (k = 1; k <= nt; k++) {
        if (k == p || k == v) { pf = 0; continue }
        if (rdt[k]) continue
        t = tok[k]; isval = pf; pf = 0
        if (brt[k]) {                       # brace expansion: more than one word
          if (bpt[k] ~ /^--[A-Za-z0-9-]+=/ && bpt[k] !~ /^--head=/) continue
          unread(t); continue
        }
        if (dynt[k]) {
          l = lpt[k]                        # the literal text before the first expansion
          if (l ~ /^--head=/ || l ~ /^-[defw]*H/) { unread(t); continue }
          if (isval) continue
          if (l ~ /^--[A-Za-z0-9-]+=/) continue
          if (l ~ /^-[A-Za-z]/) { s = l; sub(/^-[defw]*/, "", s); if (s != "") continue; unread(t); continue }
          if (l != "" && substr(l, 1, 1) != "-") continue
          unread(t); continue
        }
        if (t == "--" && k > v) break
        if (t == "--head" || t ~ /^-[defw]*H$/) {
          k++
          if (k > nt) break
          if (dynt[k] || brt[k]) unread(tok[k]); else print "head\t" tok[k]
          continue
        }
        if (t ~ /^--head=/) { print "head\t" substr(t, 8); continue }
        if (t ~ /^-[defw]*H./) { sub(/^-[defw]*H=?/, "", t); print "head\t" t; continue }
        # does this flag take the next word as its value?
        if (t ~ /^--/) { if (t !~ /=/ && !(t in boollong)) pf = 1; continue }
        if (t ~ /^-[A-Za-z]/) { s = t; sub(/^-[defw]*/, "", s); if (length(s) == 1) pf = 1; continue }
      }
    }'
}
# _hook_worktree_of_branch <dir> <branch>: the work tree of <dir>'s repository
# that has <branch> checked out (`git worktree list --porcelain`); prints
# nothing when <dir> is not in a repository or no work tree is on that branch.
_hook_worktree_of_branch() {
  local dir="${1-}" br="${2-}"
  [ -n "$dir" ] && [ -d "$dir" ] && [ -n "$br" ] || return 0
  git -C "$dir" worktree list --porcelain 2>/dev/null \
    | WANT="refs/heads/$br" awk '
        /^worktree / { wt = substr($0, 10) }
        /^branch /   { if (substr($0, 8) == ENVIRON["WANT"]) { print wt; exit } }'
}
# _hook_gated_worktree <dir>: the first work tree of <dir>'s repository whose
# branch carries a ship-issue plan (.plans/<branch basename>.md) without its
# marker (.approved) — the ship gate's own test, over every work tree.
# Prints nothing when there is none or <dir> is not in a repository.
_HOOK_US=$(printf '\037')   # field separator that is not IFS whitespace: empty fields survive `read`
_hook_gated_worktree() {
  local dir="${1-}" wt br issue
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  while IFS="$_HOOK_US" read -r wt br; do
    [ -n "$wt" ] && [ -n "$br" ] || continue
    issue="${br##*/}"
    if [ -n "$issue" ] && [ -f "$wt/.plans/$issue.md" ] && [ ! -f "$wt/.plans/$issue.approved" ]; then
      printf '%s' "$wt"; return 0
    fi
  done <<EOF
$(git -C "$dir" worktree list --porcelain 2>/dev/null | SEP="$_HOOK_US" awk '
    /^worktree / { wt = substr($0, 10) }
    /^branch refs\/heads\// { print wt ENVIRON["SEP"] substr($0, 19) }')
EOF
  return 0
}
# _hook_gh_pr_sites <cmd> <cwd>: what _hook_gh_pr_scan reads from EVERY
# command-position `gh` in <cmd>, one fact per line, each prefixed with the cwd
# that command runs in: `<pcwd><US>open`, `<pcwd><US>head<US><branch>`,
# `<pcwd><US>unreadable<US><word>` (<US> = _HOOK_US). Same span discipline as
# hook_target_dirs: a `gh` inside a quoted string is text and is skipped, and
# <pcwd> is where the command-position `cd` hops before the command lead to.
# The words are read by the scanner, not by a pattern over the view, so a
# quoted value with blanks or a command substitution between `gh`, `pr` and the
# verb cannot hide the command from the --head lookup. Backstop: when publish
# detection (hook_is_gh_pr_subcommand, raw or masked) sees a PR-open command
# that the scanner did not recognise anywhere, one `unreadable` line is printed
# — detection and extraction disagreeing is never read as "no --head".
_hook_gh_pr_sites() {
  local cmd="${1-}" cwd="${2-}" view spans m rest rel prefix consumed pcwd fact seen=""
  local tab; tab=$(printf '\t')
  # As in _hook_view_semi: a separator glued to `gh` gets its own space, so the
  # text before the span still ends in the `;`/`&&` a cd hop needs.
  view=$(hook_code_view "$cmd" | tr '\n' ';' | sed -E 's/([;&|])(gh[[:space:]])/\1 \2/g')
  spans=$(printf '%s' "$view" | grep -oE "(^|[;&|(\`[:space:]])gh[[:space:]]" 2>/dev/null)
  rest="$view"; consumed=""
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    rel="${rest%%"$m"*}"
    prefix="${consumed}${rel}"
    consumed="${prefix}${m}"
    rest="${rest#"$rel$m"}"
    _hook_ends_open_quote "$prefix" && continue
    pcwd=""
    while IFS= read -r fact; do
      [ -n "$fact" ] || continue
      [ -n "$pcwd" ] || pcwd=$(_hook_cwd_after_prefix "$prefix" "$cwd")
      seen=1
      case "$fact" in
        *"$tab"*) printf '%s%s%s%s%s\n' "$pcwd" "$_HOOK_US" "${fact%%"$tab"*}" "$_HOOK_US" "${fact#*"$tab"}" ;;
        *)        printf '%s%s%s\n' "$pcwd" "$_HOOK_US" "$fact" ;;
      esac
    done <<EOF
$(_hook_gh_pr_scan "$rest")
EOF
  done <<EOF
$spans
EOF
  if [ -z "$seen" ] && { hook_is_gh_pr_subcommand "$cmd" '(create|new)' \
       || hook_is_gh_pr_subcommand "$(hook_mask_cmdsubs "$cmd")" '(create|new)'; }; then
    printf '%s%s%s%s%s\n' "$(hook_leading_cd_dir "$cmd" "$cwd")" "$_HOOK_US" unreadable "$_HOOK_US" 'this gh pr command'
  fi
  return 0
}
# hook_gh_pr_head_dirs <cmd> <cwd>: for the publish gate. `gh pr create|new
# --head <branch>` opens a pull request for <branch>, which need not be the
# branch of the directory the command runs in — so for every such command in
# <cmd> this prints the work tree that has <branch> checked out, one per line
# (looked up in the repository of the cwd that command runs in).
# `<user>:<branch>` names the same branch. Nothing is printed for a command
# without --head, a branch no work tree is on, or a cwd outside a repository:
# the caller's cwd rule is then the only judge. A head that cannot be read is
# hook_gh_pr_head_unreadable's business.
hook_gh_pr_head_dirs() {
  local pcwd kind val wt
  while IFS="$_HOOK_US" read -r pcwd kind val; do
    [ "$kind" = head ] && [ -n "$val" ] || continue
    wt=$(_hook_worktree_of_branch "$pcwd" "${val#*:}")
    [ -n "$wt" ] && printf '%s\n' "$wt"
  done <<EOF
$(_hook_gh_pr_sites "${1-}" "${2-}")
EOF
  return 0
}
# hook_gh_pr_head_unreadable <cmd> <cwd>: the --head counterpart of
# hook_target_unexpandable. Prints `<word><TAB><gated work tree>` and returns 0
# when a PR-open command in <cmd> carries a head that cannot be read (see
# _hook_gh_pr_scan) AND some work tree of the repository it runs in has a plan
# without its marker (_hook_gated_worktree) — the unread head may be that
# branch, so the publish gate must not turn it into an allow. Prints nothing
# and returns 1 otherwise: with no gated work tree in that repository (or
# outside a repository) an unreadable head has nothing to hide, and ordinary
# use stays quiet.
hook_gh_pr_head_unreadable() {
  local pcwd kind val g
  while IFS="$_HOOK_US" read -r pcwd kind val; do
    [ "$kind" = unreadable ] || continue
    g=$(_hook_gated_worktree "$pcwd") || g=""
    [ -n "$g" ] || continue
    printf '%s\t%s' "$val" "$g"; return 0
  done <<EOF
$(_hook_gh_pr_sites "${1-}" "${2-}")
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
