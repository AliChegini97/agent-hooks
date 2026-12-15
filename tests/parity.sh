#!/usr/bin/env bash
# Parity + expectation tests. Feeds each case in tests/cases/<hook>.tsv to BOTH
# adapters and asserts (a) they agree and (b) they match the expected outcome.
#   tests/parity.sh            # all hooks
#   tests/parity.sh gate-guard # one hook
#   VERBOSE=1 tests/parity.sh  # show raw adapter output on failure
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export AGENT_HOOKS_ROOT="$ROOT"
T=$(mktemp -d "${TMPDIR:-/tmp}/agent-hooks-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)   # canonical: /var → /private/var on macOS
export T
# $HOME points into the fixture: the credential list is written in `~/…`
# terms, and the zones' gh config dirs must live under ~/.config/gh* exactly
# as on the real machine (identity-rewrite's prefix vs secrets-shell).
export HOME="$T/home"; mkdir -p "$HOME/.ssh" "$HOME/.aws" "$HOME/.config/gh-A" "$HOME/.config/gh-B"
# Per-run identity fixture so concurrent test runs never share state.
export AGENT_IDENTITY_ENV="$T/identity.env"

# ---------------------------------------------------------------- fixtures
gitq() { git -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }
setup() {
  mkdir -p "$T/origin.git" && gitq -C "$T/origin.git" init -q --bare
  REPO="$T/repo"; mkdir -p "$REPO"; gitq -C "$REPO" init -q
  gitq -C "$REPO" config user.name test; gitq -C "$REPO" config user.email test@example.com; gitq -C "$REPO" config commit.gpgsign false
  printf 'hello\n' > "$REPO/README.md"; gitq -C "$REPO" add README.md; gitq -C "$REPO" commit -q -m init
  gitq -C "$REPO" remote add origin "$T/origin.git"; gitq -C "$REPO" push -q -u origin main 2>/dev/null
  gitq -C "$REPO" checkout -q -b ach/pending
  mkdir -p "$REPO/.plans" "$REPO/.review"; printf 'plan\n' > "$REPO/.plans/pending.md"
  WT="$T/wt"; gitq -C "$REPO" worktree add -q "$WT" -b ach/approved 2>/dev/null
  mkdir -p "$WT/.plans" "$WT/.review"; printf 'plan\n' > "$WT/.plans/approved.md"; : > "$WT/.plans/approved.approved"
  # retro journal fixtures: approved worktrees whose journal holds (a) only a LONGER
  # basename's line, (b) this branch's line in the current format, (c) in the older one.
  retro_wt() {   # $1 dir name, $2 branch basename, $3 journal line
    gitq -C "$REPO" worktree add -q "$T/$1" -b "ach/$2" 2>/dev/null
    mkdir -p "$T/$1/.plans" "$T/$1/.review"; printf 'plan\n' > "$T/$1/.plans/$2.md"; : > "$T/$1/.plans/$2.approved"
    printf '%s\n' "$3" > "$T/$1/.review/journal.md"
  }
  retro_wt wt-prefix abc-12 'RETRO abc-123 (X-1): S, none'
  retro_wt wt-new rec-1 'RETRO rec-1 (X-2): S, none'
  retro_wt wt-old rec-2 'RETRO rec-2: promoted 0, demoted 0'
  # PR-open --head fixtures (clones of the bare origin: no commit is made here).
  #   $T/main2          main checkout on `main`, no plan — NOT gated itself
  #   $T/main2-gated    its work tree on ach/headgate, plan without a marker (gated)
  #   $T/main2-detached its work tree on a detached HEAD (never gated)
  #   $T/quiet          a repository none of whose work trees is gated:
  #   $T/quiet-wt       its work tree on ach/quiet, plan WITH its marker
  git clone -q "$T/origin.git" "$T/main2" 2>/dev/null
  git -C "$T/main2" worktree add -q "$T/main2-gated" -b ach/headgate 2>/dev/null
  mkdir -p "$T/main2-gated/.plans"; printf 'plan\n' > "$T/main2-gated/.plans/headgate.md"
  git -C "$T/main2" worktree add -q --detach "$T/main2-detached" 2>/dev/null
  git clone -q "$T/origin.git" "$T/quiet" 2>/dev/null
  git -C "$T/quiet" worktree add -q "$T/quiet-wt" -b ach/quiet 2>/dev/null
  mkdir -p "$T/quiet-wt/.plans"; printf 'plan\n' > "$T/quiet-wt/.plans/quiet.md"; : > "$T/quiet-wt/.plans/quiet.approved"
  printf 'Co-Authored-By: Claude <noreply@anthropic.com>\n' > "$T/attrib-msg.txt"
  mkdir -p "$T/notrepo" "$T/proj/sub" "$T/x" "$T/zoneA/sub"
  : > "$T/proj/.env"; : > "$T/proj/.env.local"; : > "$T/proj/.env.example"; : > "$T/proj/sub/.env.production"; : > "$T/x/.envrc"
  : > "$REPO/.env.local"; : > "$REPO/.env.example"
  # identity fixture: two zones under $T, gh config dirs under the fixture $HOME
  mkdir -p "$T/zoneA/repoA" "$T/zoneB/repoB"
  cat > "$AGENT_IDENTITY_ENV" <<EOF
ZONES="A B"
ZONE_A_ROOT="$T/zoneA"
ZONE_A_GH_CONFIG_DIR="$HOME/.config/gh-A"
ZONE_A_GITCONFIG="$T/.gitconfig-A"
ZONE_A_SSH_KEY="$T/.ssh/id_A"
ZONE_A_EMAIL="a@example.org"
ZONE_A_GH_USER="userA"
ZONE_B_ROOT="$T/zoneB"
ZONE_B_GH_CONFIG_DIR="$HOME/.config/gh-B"
ZONE_B_GITCONFIG="$T/.gitconfig-B"
ZONE_B_SSH_KEY="$T/.ssh/id_B"
ZONE_B_EMAIL="b@example.com"
ZONE_B_GH_USER="userB"
EOF
  export REPO WT
}
setup
# The gh config dir the identity fixture assigns to a directory's zone ("" outside both).
zone_gh_dir() {
  local z
  case "${1-}" in "$T/zoneA"|"$T/zoneA"/*) z=A ;; "$T/zoneB"|"$T/zoneB"/*) z=B ;; *) printf ''; return 0 ;; esac
  sed -n "s/^ZONE_${z}_GH_CONFIG_DIR=\"\(.*\)\"\$/\1/p" "$AGENT_IDENTITY_ENV"
}

# ---------------------------------------------------------------- hook kinds
# kind: shell | read | edit | stop | session | session-env | pretool | toolpath
# platforms: which adapters exist for the hook (claude, cursor, or both)
kind_of() {
  case "$1" in
    format-fast-check) echo edit ;;
    retro-nag) echo stop ;;
    session-context) echo session ;;
    secrets-guard|identity-read-guard) echo read ;;
    identity-env) echo session-env ;;
    identity-rewrite) echo pretool ;;
    tool-path-guard) echo toolpath ;;
    *) echo shell ;;
  esac
}

# CAUTION writing test tokens: a token containing the substrings $REPO/$WT/$T is
# rewritten to the fixture path, and printf '%b' then interprets backslash escapes
# — so a literal `\`` becomes backslash-backtick (NOT a command substitution), and
# `\n` becomes a newline. Write backtick and other shell-literal tokens BARE, never
# backslash-escaped, or the case silently exercises a different (or empty) code path.
expand() { local s="$1"; s="${s//\$REPO/$REPO}"; s="${s//\$WT/$WT}"; s="${s//\$T/$T}"; printf '%b' "$s"; }

# ---------------------------------------------------------------- runners → normalized outcome
# Outcomes: allow deny ask context nocontext followup nofollowup rewrite env noenv kept n/a
run_claude() {   # hook kind cwd input
  local hook="$1" kind="$2" cwd="$3" in="$4" adapter="$ROOT/adapters/claude/$hook.sh" payload out rc ev evaldir
  [ -f "$adapter" ] || { echo n/a; return; }
  case "$kind" in
    shell)   payload=$(jq -cn --arg c "$in" --arg d "$cwd" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}') ;;
    pretool) payload=$(jq -cn --arg c "$in" --arg d "$cwd" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c},cwd:$d}') ;;
    read)    payload=$(jq -cn --arg f "$in" --arg d "$cwd" '{hook_event_name:"PreToolUse",tool_name:"Read",tool_input:{file_path:$f},cwd:$d}') ;;
    edit)    payload=$(jq -cn --arg f "$in" --arg d "$cwd" '{hook_event_name:"PostToolUse",tool_name:"Write",tool_input:{file_path:$f},tool_output:"",cwd:$d}') ;;
    stop)    payload=$(jq -cn --arg d "$cwd" '{hook_event_name:"Stop",stop_hook_active:false,cwd:$d}') ;;
    session) payload=$(jq -cn --arg s "$in" --arg d "$cwd" '{hook_event_name:"SessionStart",source:$s,cwd:$d}') ;;
    session-env)
      # input: <source> (SessionStart) | cwdchanged (CwdChanged into cwd), optionally
      # followed by @<dir>: where the shell really is when the env file is sourced.
      ev="${in%%@*}"; evaldir="${in#*@}"; [ "$evaldir" != "$in" ] || evaldir="$cwd"
      case "$ev" in
        cwdchanged) payload=$(jq -cn --arg o "$REPO" --arg d "$cwd" '{hook_event_name:"CwdChanged",old_cwd:$o,new_cwd:$d,cwd:$d}') ;;
        *)          payload=$(jq -cn --arg s "$ev" --arg d "$cwd" '{hook_event_name:"SessionStart",source:$s,cwd:$d}') ;;
      esac ;;
    toolpath) echo n/a; return ;;
  esac
  # CLAUDE_PROJECT_DIR deliberately points at the MAIN repo so worktree cases
  # prove the adapter reads cwd (F03).
  : > "$T/claude-env-$hook.sh"
  out=$(printf '%s' "$payload" | CLAUDE_PROJECT_DIR="$REPO" CLAUDE_ENV_FILE="$T/claude-env-$hook.sh" bash "$adapter" 2>"$T/err"); rc=$?
  printf 'rc=%s stdout=%s stderr=%s' "$rc" "$out" "$(cat "$T/err")" > "$T/raw-last"
  case "$kind" in
    pretool)
      [ "$rc" = 2 ] && { echo deny; return; }
      local d u; d=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)
      u=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.updatedInput.command // empty' 2>/dev/null)
      [ -n "$u" ] && echo rewrite || echo "${d:-allow}" ;;
    shell|read)
      [ "$rc" = 2 ] && { echo deny; return; }
      local d; d=$(printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)
      echo "${d:-allow}" ;;
    edit)    [ "$rc" = 2 ] && echo context || echo nocontext ;;
    stop)    [ "$rc" = 2 ] && echo followup || echo nofollowup ;;
    session) [ -n "$out" ] && echo context || echo nocontext ;;
    session-env)
      # Source what the hook wrote from where the shell actually is — Claude Code
      # resets the shell into the original dir after a `cd` outside the allowed
      # directories WITHOUT firing CwdChanged, so the file must be right for a
      # cwd the hook never saw. A sentinel is exported first so "wrote nothing"
      # (kept: an inherited value survives) differs from "exported empty"
      # (noenv); env = GH_CONFIG_DIR is that directory's zone dir; anything else
      # = the wrong identity. Evaluated under bash and, when present, zsh —
      # Claude Code's Bash tool runs $SHELL — and both must agree.
      local real want sentinel="$T/inherited" got zgot
      real=$(cd "$evaldir" 2>/dev/null && pwd -P) || real=""
      got=$(cd "${real:-$T}" && GH_CONFIG_DIR="$sentinel" bash -c '. "$1" 2>/dev/null; printf "%s" "${GH_CONFIG_DIR-}"' _ "$T/claude-env-$hook.sh")
      if command -v zsh >/dev/null 2>&1; then
        zgot=$(cd "${real:-$T}" && GH_CONFIG_DIR="$sentinel" zsh -f -c '. "$1" 2>/dev/null; printf "%s" "${GH_CONFIG_DIR-}"' _ "$T/claude-env-$hook.sh")
        [ "$zgot" = "$got" ] || { echo "shellmismatch(bash=$got zsh=$zgot)"; return; }
      fi
      want=$(zone_gh_dir "$real")
      if [ "$got" = "$sentinel" ]; then echo kept
      elif [ -z "$got" ]; then echo noenv
      elif [ "$got" = "$want" ]; then echo env
      else echo "wrongenv($got)"; fi ;;
  esac
}
run_cursor() {   # hook kind cwd input
  local hook="$1" kind="$2" cwd="$3" in="$4" adapter="$ROOT/adapters/cursor/$hook.sh" payload out rc
  [ -f "$adapter" ] || { echo n/a; return; }
  # Cursor really sends cwd:"" — the adapter must fall back to workspace_roots[0].
  case "$kind" in
    shell)   payload=$(jq -cn --arg c "$in" --arg d "$cwd" '{hook_event_name:"beforeShellExecution",command:$c,cwd:$d,workspace_roots:[$d]}') ;;
    pretool) payload=$(jq -cn --arg c "$in" --arg d "$cwd" '{hook_event_name:"preToolUse",tool_name:"Shell",tool_input:{command:$c},cwd:"",workspace_roots:[$d]}') ;;
    read)    payload=$(jq -cn --arg f "$in" --arg d "$cwd" '{hook_event_name:"beforeReadFile",file_path:$f,content:"",workspace_roots:[$d]}') ;;
    edit)    payload=$(jq -cn --arg f "$in" --arg d "$cwd" '{hook_event_name:"afterFileEdit",file_path:$f,edits:[],workspace_roots:[$d]}') ;;
    stop)    payload=$(jq -cn --arg d "$cwd" '{hook_event_name:"stop",status:"completed",loop_count:0,cwd:"",workspace_roots:[$d]}') ;;
    session) payload=$(jq -cn --arg s "$in" --arg d "$cwd" '{hook_event_name:"sessionStart",source:$s,cwd:"",workspace_roots:[$d]}') ;;
    session-env) echo n/a; return ;;
    toolpath)   # input: "<Tool>[@field] <path>"
      local tool="${in%% *}" f="${in#* }" field=file_path
      case "$tool" in *@*) field="${tool#*@}"; tool="${tool%%@*}" ;; esac
      payload=$(jq -cn --arg t "$tool" --arg k "$field" --arg f "$f" --arg d "$cwd" '{hook_event_name:"preToolUse",tool_name:$t,tool_input:{($k):$f},cwd:"",workspace_roots:[$d]}') ;;
  esac
  out=$(printf '%s' "$payload" | bash "$adapter" 2>"$T/err"); rc=$?
  printf 'rc=%s stdout=%s stderr=%s' "$rc" "$out" "$(cat "$T/err")" > "$T/raw-last"
  case "$kind" in
    pretool)
      local p u; p=$(printf '%s' "$out" | jq -r '.permission // empty' 2>/dev/null)
      u=$(printf '%s' "$out" | jq -r '.updated_input.command // empty' 2>/dev/null)
      [ -n "$u" ] && echo rewrite || echo "${p:-allow}" ;;
    shell|read|toolpath)
      local p; p=$(printf '%s' "$out" | jq -r '.permission // empty' 2>/dev/null); echo "${p:-allow}" ;;
    edit|session)
      local c; c=$(printf '%s' "$out" | jq -r '.additional_context // empty' 2>/dev/null); [ -n "$c" ] && echo context || echo nocontext ;;
    stop)
      local f; f=$(printf '%s' "$out" | jq -r '.followup_message // empty' 2>/dev/null); [ -n "$f" ] && echo followup || echo nofollowup ;;
  esac
}

# ---------------------------------------------------------------- driver
pass=0; fail=0; skip=0
hooks=("$@")
if [ ${#hooks[@]} -eq 0 ]; then
  for f in "$ROOT"/tests/cases/*.tsv; do hooks+=("$(basename "$f" .tsv)"); done
fi
for hook in "${hooks[@]}"; do
  cases="$ROOT/tests/cases/$hook.tsv"
  [ -f "$cases" ] || { echo "no cases for $hook" >&2; continue; }
  kind=$(kind_of "$hook")
  echo "== $hook ($kind)"
  # Columns: expect, cwd, input, note, [requires], [reason-has]. reason-has is a
  # substring both adapters' output must carry (the reason shown to the agent);
  # a row that uses it names a command in `requires` too (TAB is IFS whitespace:
  # an empty column cannot be written).
  while IFS=$'\t' read -r expect cwd input note requires reason_has || [ -n "${expect:-}" ]; do
    case "${expect:-}" in ''|'#'*) continue ;; esac
    if [ -n "${requires:-}" ] && ! command -v "$requires" >/dev/null 2>&1; then
      printf '  skip  %-9s %s (needs %s)\n' "$expect" "$note" "$requires"; skip=$((skip + 1)); continue
    fi
    cwd=$(expand "$cwd"); input=$(expand "$input")
    # Fresh fixtures for hooks that leave state (retro marker) — copy is cheap.
    : > "$T/raw-last"
    c=$(run_claude "$hook" "$kind" "$cwd" "$input"); craw=$(cat "$T/raw-last" 2>/dev/null || true)
    # One-shot state (the retro marker) is shared across editors by design;
    # reset it between the two runs so the Cursor adapter sees the same fixture.
    rm -f "$REPO/.review/.retro-nag-"* "$WT/.review/.retro-nag-"* "$T"/wt-*/.review/.retro-nag-* 2>/dev/null
    : > "$T/raw-last"
    u=$(run_cursor "$hook" "$kind" "$cwd" "$input"); uraw=$(cat "$T/raw-last" 2>/dev/null || true)
    ok=1
    if [ "$c" = n/a ] && [ "$u" = n/a ]; then ok=0; note="$note (NO ADAPTER FOUND for $hook)"; fi
    [ "$c" = n/a ] || [ "$c" = "$expect" ] || ok=0
    [ "$u" = n/a ] || [ "$u" = "$expect" ] || ok=0
    if [ "$c" != n/a ] && [ "$u" != n/a ] && [ "$c" != "$u" ]; then ok=0; fi
    if [ -n "${reason_has:-}" ]; then
      reason_has=$(expand "$reason_has")
      case "$craw" in *"$reason_has"*) ;; *) [ "$c" = n/a ] || { ok=0; note="$note (reason lacks: $reason_has)"; } ;; esac
      case "$uraw" in *"$reason_has"*) ;; *) [ "$u" = n/a ] || { ok=0; note="$note (reason lacks: $reason_has)"; } ;; esac
    fi
    if [ "$ok" = 1 ]; then
      printf '  ok    %-9s %s\n' "$expect" "$note"; pass=$((pass + 1))
    else
      printf '  FAIL  want=%s claude=%s cursor=%s  %s\n        input: %s\n' "$expect" "$c" "$u" "$note" "$input" >&2
      [ "${VERBOSE:-0}" = 1 ] && printf '        claude: %s\n        cursor: %s\n' "$craw" "$uraw" >&2
      fail=$((fail + 1))
    fi
    # reset per-case state that hooks may leave behind
    rm -f "$REPO/.review/.retro-nag-"* "$WT/.review/.retro-nag-"* "$T"/wt-*/.review/.retro-nag-* 2>/dev/null
  done < "$cases"
done
echo
echo "parity: $pass passed, $fail failed, $skip skipped"
[ "$fail" = 0 ]
