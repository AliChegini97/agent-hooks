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
# One publish path does NOT allow: when the target directory is given by an
# unexpandable token ($VAR, ${VAR}, $(…), backtick), hook_target_dir would fall
# back to cwd and check the wrong repo, so the gate cannot verify the marker —
# it emits `ask` (naming the token) instead of allowing. If that cwd fallback is
# itself gated the stronger `deny` still wins. Non-publish guards keep the
# fail-toward-cwd behavior; only a publish turns "unknown target" into `ask`.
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
_pub() { hook_is_git_subcommand "$1" 'push' || hook_is_gh_subcommand "$1" 'pr[[:space:]]+create'; }
# A command substitution ($(…)/backtick) in the -C/cd TARGET carries whitespace
# that leaks through hook_code_only and breaks the git…push span, so detect on
# the raw command OR its command-sub-masked form (ALI-32). Masking only ADDS
# detections — a real push embedded in an unquoted sub (`echo $(git push)`) is
# still caught by the raw pass — so it can never HIDE a publish.
is_publish_text() { _pub "$1" || _pub "$(hook_mask_cmdsubs "$1")"; }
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

# Gate 2a: a publish whose target directory is given by an unexpandable token
# ($VAR, ${VAR}, $(…), backtick) cannot be resolved here, so hook_target_dir
# below answers with cwd — under Cursor the orchestrator's checkout, where no
# plan exists — silently allowing a push whose real target may be a gated
# worktree. We cannot PROVE the target is gated (the token may point at an
# approved tree), so we do not deny; we refuse to *allow* on a guess. Every
# `allow` exit past this point becomes `ask` (naming the token) when the target
# is unexpandable; a `deny` (the fallback cwd itself IS gated) still denies.
# Non-publish guards keep hook_target_dir's fail-toward-cwd unchanged.
utok=$(hook_target_unexpandable "$cmd" "$cwd" 'push') || utok=""
# is_publish (above) can see through a command substitution in the -C/cd target
# that raw extraction cannot span — an unquoted $(…) with whitespace, nested
# backticks, or a ')' inside a quoted string within a sub. Detection would then
# outrun this ask-safety (publish recognized, yet allowed on the cwd fallback).
# Re-extract from the command-sub-masked command: a $__CMDSUB__ landing in a
# -C/cd position is itself an unexpandable target → ask (ALI-32). The token is
# only in -C/cd positions (hook_target_unexpandable ignores positional args), so
# a sub elsewhere (git push origin $(rev)) does not spuriously ask.
if [ -z "$utok" ] && hook_target_unexpandable "$(hook_mask_cmdsubs "$cmd")" "$cwd" 'push' >/dev/null 2>&1; then
  utok='a command substitution'
fi
pub_allow() {   # allow, unless the target is unexpandable → ask
  if [ -n "$utok" ]; then
    printf 'decision\task\nreason\t%s\n' \
      "SHIP GATE: cannot resolve this publish's target directory — it is given by '$utok', which embeds a shell expansion, so .plans/<branch>.approved in the target repo cannot be verified. Re-run with a literal absolute path for -C/cd (e.g. git -C /abs/worktree push), or confirm this push is intended."
  else
    printf 'decision\tallow\n'
  fi
  exit 0
}

# Gate 2: resolve the repo the command targets and its branch. A target inside
# a .git directory (`cd repo/.git && git push`) maps back to its work tree.
target=$(hook_target_dir "$cmd" "$cwd" 'push')
[ -n "$target" ] && [ -d "$target" ] || pub_allow
if ! hook_in_git_repo "$target"; then
  wt=$(hook_work_tree_of "$target") || wt=""
  [ -n "$wt" ] && target="$wt"
fi
hook_in_git_repo "$target" || pub_allow

# Detached HEAD (rebase, bisect) → not a ship-issue branch → allow.
branch=$(hook_branch "$target") || branch=""
[ -n "$branch" ] || pub_allow
issue=$(basename "$branch" 2>/dev/null) || issue=""
[ -n "$issue" ] || pub_allow

root=$(hook_repo_root "$target") || root=""
[ -n "$root" ] || pub_allow

# Gate 3: active plan without its approval marker → deny.
if [ -f "$root/.plans/$issue.md" ] && [ ! -f "$root/.plans/$issue.approved" ]; then
  printf 'decision\tdeny\nreason\t%s\n' \
    "BLOCKED by SHIP GATE: .plans/$issue.approved not found. This branch has an active ship-issue plan; get the user's explicit SHIP GATE approval, then: touch .plans/$issue.approved and retry."
  exit 0
fi

pub_allow
