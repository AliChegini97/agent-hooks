#!/usr/bin/env bash
# core/gate.sh — the SHIP GATE, enforced in architecture. Deny `git push` /
# `gh pr create` while the TARGET repo's current branch carries an active
# ship-issue plan (.plans/<issue-id>.md, issue-id = branch basename) whose
# approval marker (.plans/<issue-id>.approved) is missing — the agent writes
# that marker only after the user's explicit SHIP GATE approval, so the gate
# cannot be walked past as a banner. Every other path — non-publish commands,
# no repo, detached HEAD, no plan file, marker present, any internal error —
# allows: outside an active ship-issue run this rule never fires.
#
# The target repo is resolved with hook_target_dir: `git -C <dir>` wins, then
# a leading `cd <dir> &&`/`;` prefix, else the agent's cwd (stdin cwd, which
# follows worktrees — CLAUDE_PROJECT_DIR does not). Publish commands are
# matched as COMMANDS (quoted strings and heredoc bodies ignored), so a commit
# message that mentions "git push" is not a push. `git push --dry-run` still
# denies: a dry run reveals the intent to publish and the rule stays simple.
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }

# Gate 1: only commands that publish — `git [opts] push` or `gh pr create`,
# including inside a one-level nested shell body (`bash -c "…"`, `eval "…"`,
# `ssh host "…"`), which really executes. Deeper nesting is not a concern of
# this guardrail.
is_publish=0
is_publish_text() { hook_is_git_subcommand "$1" 'push' || hook_is_gh_subcommand "$1" 'pr[[:space:]]+create'; }
is_publish_text "$cmd" && is_publish=1
if [ "$is_publish" != 1 ]; then
  while IFS= read -r body; do
    [ -n "$body" ] || continue
    is_publish_text "$body" && { is_publish=1; break; }
  done <<EOF
$(hook_shell_bodies "$cmd")
EOF
fi
[ "$is_publish" = 1 ] || { printf 'decision\tallow\n'; exit 0; }

# Gate 2: resolve the repo the command targets and its branch. A target inside
# a .git directory (`cd repo/.git && git push`) maps back to its work tree.
target=$(hook_target_dir "$cmd" "$cwd" 'push')
[ -n "$target" ] && [ -d "$target" ] || { printf 'decision\tallow\n'; exit 0; }
if ! hook_in_git_repo "$target"; then
  wt=$(hook_work_tree_of "$target") || wt=""
  [ -n "$wt" ] && target="$wt"
fi
hook_in_git_repo "$target" || { printf 'decision\tallow\n'; exit 0; }

# Detached HEAD (rebase, bisect) → not a ship-issue branch → allow.
branch=$(hook_branch "$target") || branch=""
[ -n "$branch" ] || { printf 'decision\tallow\n'; exit 0; }
issue=$(basename "$branch" 2>/dev/null) || issue=""
[ -n "$issue" ] || { printf 'decision\tallow\n'; exit 0; }

root=$(hook_repo_root "$target") || root=""
[ -n "$root" ] || { printf 'decision\tallow\n'; exit 0; }

# Gate 3: active plan without its approval marker → deny.
if [ -f "$root/.plans/$issue.md" ] && [ ! -f "$root/.plans/$issue.approved" ]; then
  printf 'decision\tdeny\nreason\t%s\n' \
    "BLOCKED by SHIP GATE: .plans/$issue.approved not found. This branch has an active ship-issue plan; get the user's explicit SHIP GATE approval, then: touch .plans/$issue.approved and retry."
  exit 0
fi

printf 'decision\tallow\n'
exit 0
