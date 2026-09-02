#!/usr/bin/env bash
# core/scratch.sh — ask before a `git add` would stage .plans/ or .review/
# scratch artifacts: explicitly (a path under either dir is named in the
# command) or via a blind add (-A / --all / -a / .) while those dirs have
# changes in the TARGET repo. Also keeps both dirs in the target repo's
# exclude file — the COMMON git dir's info/exclude, so worktrees are covered
# (git never reads .git/worktrees/<wt>/info/exclude) — idempotently, so they
# normally cannot be staged at all.
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
# Non-add commands, non-repo targets and every internal error allow.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }

# Gate 1: only a real `git [opts] add` command. Quoted strings and heredoc
# bodies are ignored, so `echo 'git add .plans' > x.sh` or a heredoc that
# mentions git add is not an add.
hook_is_git_subcommand "$cmd" 'add' || { printf 'decision\tallow\n'; exit 0; }

# Gate 2: the repo the add targets — `git -C <dir>` wins, then a leading
# `cd <dir> &&` prefix, else the agent's cwd (stdin cwd, never the session
# root). Outside a work tree there is nothing to protect.
target=$(hook_target_dir "$cmd" "$cwd" 'add')
hook_in_git_repo "$target" || { printf 'decision\tallow\n'; exit 0; }

# Best-effort backstop: the scratch dirs are excluded in the shared git dir.
hook_ensure_scratch_excludes "$target"

# Gate 3: what would the add stage? The explicit test runs on the raw command
# because a quoted path (`git add ".plans/x.md"`) is still an explicit add; the
# blind test runs on the code-only view so `-A`/`.` inside quoted text or a
# heredoc body does not count.
warnmsg=""
if printf '%s' "$cmd" | grep -qE '\.(plans|review)(/|[[:space:]]|$)'; then
  warnmsg="this git add explicitly touches .plans/ or .review/"
elif hook_code_only "$cmd" | grep -qE 'add[[:space:]]+(-A|--all|-a[[:space:]]|\.([[:space:]]|$|["'\'']))'; then
  # Check from the repo root: a blind add from a subdirectory still stages
  # tracked-and-modified scratch files at the top level.
  root=$(hook_repo_root "$target") || root=""
  if [ -n "$(git -C "${root:-$target}" status --porcelain -- .plans .review 2>/dev/null | head -1)" ]; then
    warnmsg="blind git add (-A / .) while .plans/ or .review/ have changes"
  fi
fi

if [ -n "$warnmsg" ]; then
  printf 'decision\task\nreason\t%s\n' \
    "[scratch-guard] $warnmsg — scratch dirs are never committed (standing rule). They are in .git/info/exclude; if staged, unstage with: git reset -- .plans .review"
  exit 0
fi

printf 'decision\tallow\n'
exit 0
