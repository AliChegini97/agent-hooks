#!/usr/bin/env bash
# core/retro.sh — one-shot reminder that the ship-issue journal line is missing.
# If the target repo's branch basename <issue> has .plans/<issue>.approved but
# .review/journal.md has no "RETRO <issue>" line and .review/.retro-nag-<issue>
# does not exist yet: drop that (empty) marker — so the reminder fires ONCE per
# issue in total, whichever editor stops first, exactly like the originals — and
# emit `followup`. Every other path — no repo, bare repo, detached HEAD, no
# approval marker, retro recorded, marker already dropped, any internal error —
# prints nothing (no followup). No network, fast by design.
#
# Input (set by the adapter):
#   HOOK_CWD          where the agent is; the repo is resolved from it, never from
#                     CLAUDE_PROJECT_DIR (F03: stdin cwd / workspace_roots[0]
#                     follow worktrees and `cd`; the project dir does not).
#   HOOK_PLATFORM     claude | cursor (informational only).
#   HOOK_STOP_STATUS  Cursor stop `.status` (completed | aborted | error); "" on
#                     Claude. aborted/error → no-op, so the once-only marker is
#                     not spent on a turn the user cancelled or that crashed (F44).
#   HOOK_STOP_ACTIVE  Claude Stop `.stop_hook_active` ("true" when this Stop was
#                     itself caused by a stop hook's exit 2); "" on Cursor.
#                     "true" → no-op, so an exit-2 follow-up never loops (F44).
# Output: core protocol (docs/CONTRACT.md) — `followup<TAB>text` or nothing.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh" || exit 0

cwd="${HOOK_CWD:-$PWD}"
platform="${HOOK_PLATFORM:-agent}"
status="${HOOK_STOP_STATUS:-}"
active="${HOOK_STOP_ACTIVE:-}"

# F44: never spend the marker on an aborted / errored turn, or on the Stop that
# our own exit 2 provoked.
case "$status" in aborted|error) exit 0 ;; esac
[ "$active" = true ] && exit 0

hook_in_git_repo "$cwd" || exit 0

branch=$(hook_branch "$cwd") || exit 0
[ -n "$branch" ] || exit 0                       # detached HEAD
issue=$(basename "$branch" 2>/dev/null) || exit 0
[ -n "$issue" ] || exit 0

root=$(hook_repo_root "$cwd") || exit 0
[ -n "$root" ] || exit 0

# Only nag after the ship stop was approved — nothing has shipped before that.
[ -f "$root/.plans/$issue.approved" ] || exit 0

# Journal line already recorded → done. "RETRO <issue>" counts only where the
# basename ends there, so a longer basename's line (abc-123 for abc-12) does not.
awk -v k="RETRO $issue" '
  { s = $0
    while ((i = index(s, k)) > 0) {
      c = substr(s, i + length(k), 1)
      if (c == "" || c !~ /[A-Za-z0-9._-]/) { found = 1; exit }
      s = substr(s, i + 1)
    } }
  END { exit !found }' "$root/.review/journal.md" 2>/dev/null && exit 0

# Already nagged once for this issue (by either editor) → stay quiet forever.
# Any existing marker file counts as spent, whatever its content.
nag="$root/.review/.retro-nag-$issue"
[ -f "$nag" ] && exit 0
mkdir -p "$root/.review" 2>/dev/null || exit 0
: > "$nag" 2>/dev/null || exit 0

printf 'followup\t%s\n' "ship-issue journal line not recorded for $issue — append the 'RETRO $issue (<ISSUE-ID>): …' line to .review/journal.md, or say why it's skipped. (This reminder fires once.)"
exit 0
