#!/usr/bin/env bash
# core/gate.sh — the ship gate, enforced in architecture. Deny `git push` /
# `gh pr create` (alias `gh pr new`; any option word, `-R o/r` or `--title x`,
# may sit between `gh`, `pr` and the verb) while the TARGET repo's current
# branch carries an active
# ship-issue gate key (.plans/<issue-id>.md, issue-id = branch basename) whose
# approval marker (.plans/<issue-id>.approved) is missing — the agent writes
# that marker only after the user's explicit yes at the ship stop, so the gate
# cannot be walked past as a banner. Every other path — non-publish commands,
# no repo, detached HEAD, no plan file, marker present, any internal error —
# allows: outside an active ship-issue run this rule never fires.
#
# One publish path does NOT allow: when the target directory is given by an
# unexpandable token ($VAR, ${VAR}, $(…), backtick), hook_target_dirs would fall
# back to cwd for that span and check the wrong repo, so the gate cannot verify the marker —
# it emits `ask` (naming the token) instead of allowing. If that cwd fallback is
# itself gated the stronger `deny` still wins. Non-publish guards keep the
# fail-toward-cwd behavior; only a publish turns "unknown target" into `ask`.
#
# The target repos are resolved with hook_target_dirs — one per `git … push`
# span in the string, EVERY span, not only the first. Per span, command-position
# `cd` hops in the text before that span (`_hook_cwd_after_prefix`) set the
# prefix cwd; `git -C <dir>` then composes against THAT cwd (so
# `cd <gated> && git -C . push` is the gated repo, not `.` relative to the hook
# cwd), else the span is the prefix cwd itself, else the agent's cwd (stdin
# cwd, which follows worktrees — CLAUDE_PROJECT_DIR does not). So `git -C
# <approved> push; git -C <gated> push` denies from an approved cwd (ALI-34),
# and `git -C <approved> push; cd <gated> && git push` denies too. This is not
# a full shell: no subshells, no pushd, no pipeline cwd. A publish inside a
# one-level nested LOCAL-shell body (bash/sh/zsh -c, eval) is resolved from
# THAT body (again every span in it), against the outer leading-cd endpoint as
# the body's base cwd: the gate evaluates the outer command AND every publishing
# body and takes the most restrictive of deny>ask>allow, so `bash -c "git -C
# <gated> push"` from a non-gated cwd is caught (ALI-28). Publish commands are
# matched as COMMANDS (quoted strings and heredoc bodies ignored), so a commit
# message that mentions "git push" is not a push. `git push --dry-run` still
# denies: a dry run reveals the intent to publish.
#
# `gh pr create|new --head <branch>` (`--head=<branch>`, `-H <branch>`, before
# or after the verb) opens a PR for a branch that need not be the cwd's: the
# work tree that has <branch> checked out (git worktree list) is judged IN
# ADDITION to the cwd rule, so `gh pr create --head <gated branch>` from the
# main checkout or an approved worktree denies. A branch no work tree is on, or
# a cwd outside a repository, changes nothing (cwd rule only). A head that
# cannot be read — `--head "$B"`, `--head "$(…)"`, a word that is itself an
# expansion (`$EXTRA`, `{--head,b}`) — is treated like an unresolvable -C/cd
# target: never turned into an allow while some work tree of that repository is
# gated (`ask`); with no gated work tree there it changes nothing.
# Not seen at all: `gh api` calls, the web page, `gh pr ready`, and a publish
# inside a DOUBLE-QUOTED command substitution (`url="$(gh pr create …)"`,
# `out="$(git push)"`: quoted text to publish detection).
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }

# Gate 1: only commands that publish — `git [opts] push` or `gh pr create|new`
# (with any option words before or after `pr`),
# including inside a one-level nested shell body (`bash -c "…"`, `eval "…"`,
# `ssh host "…"`), which really executes. Deeper nesting is not a concern of
# this guardrail.
is_publish=0; outer_pub=0
_pub() { hook_is_git_subcommand "$1" 'push' || hook_is_gh_pr_subcommand "$1" '(create|new)'; }
# A command substitution ($(…)/backtick) in the -C/cd TARGET carries whitespace
# that leaks through hook_code_only and breaks the git…push span, so detect on
# the raw command OR its command-sub-masked form (ALI-32). Masking only ADDS
# detections — a real push embedded in an unquoted sub (`echo $(git push)`) is
# still caught by the raw pass — so it can never HIDE a publish.
is_publish_text() { _pub "$1" || _pub "$(hook_mask_cmdsubs "$1")"; }
# outer_pub: a TOP-LEVEL publish (quotes emptied, so a nested body never sets it).
is_publish_text "$cmd" && { is_publish=1; outer_pub=1; }
if [ "$is_publish" != 1 ]; then
  while IFS= read -r body; do
    [ -n "$body" ] || continue
    is_publish_text "$body" && { is_publish=1; break; }
  done <<EOF
$(hook_shell_bodies "$cmd")
EOF
fi
[ "$is_publish" = 1 ] || { printf 'decision\tallow\n'; exit 0; }

# This command publishes. Resolve the SHIP-GATE decision for EVERY place it can
# publish and take the most restrictive (deny > ask > allow). Detection above
# descends one level into a nested body; resolution must too, or a
# `bash -c "git -C <gated> push"` resolves its target from the OUTER command (no
# -C there → cwd) and slips past from a non-gated cwd (ALI-28).
#
# Two kinds of publish site:
#   - each publishing LOCAL-shell body (bash/sh/zsh -c, eval) is judged by ITS
#     OWN resolved target (`-C`/`cd` against the outer leading-cd endpoint), so
#     `bash -c "git -C <approved> push"` from a gated cwd correctly ALLOWs — the
#     body redirects the push and the gated cwd is not its target;
#   - the OUTER command in the base cwd — the pre-ALI-28 single-site decision —
#     evaluated for a TOP-LEVEL publish, OR a publish that is neither top-level
#     nor a local body (an `ssh host "…"` body: a remote push we judge against
#     the local cwd rather than resolving its remote `-C`, exactly as before).
#     SKIPPED when the only publishes are local bodies, so the cwd never
#     over-denies a body that redirects elsewhere.
# A push whose true target is a gated repo is caught by whichever site resolves
# to it; the cwd decides only for a non-redirecting in-cwd push.
TAB=$(printf '\t')

# _gate_decide <resolve-string> <base-cwd> → one line: `allow`, `ask<TAB><token>`,
# `askhead<TAB><word><TAB><gated work tree>` or
# `deny<TAB><issue><TAB><judged work tree><TAB><branch>`. This is Gate 2a +
# Gate 2 + Gate 3 + Gate 2b for ONE publish site —
# and for EVERY `git … push` span inside that site (ALI-34): a site is judged
# by all of its pushes, not by the first one grep happened to find, so
# `git -C <approved> push; git -C <gated> push` cannot hide behind its first push.
#
# Gate 2a — a publish whose target directory is given by an unexpandable token
# ($VAR, ${VAR}, $(…), backtick) cannot be resolved here, so hook_target_dirs
# answers with the base cwd for that span — under Cursor the orchestrator's
# checkout, where no plan exists — which would silently allow a push whose real
# target may be a gated worktree. We cannot PROVE the target is gated (the token
# may point at an approved tree), so we do not deny; we refuse to *allow* on a
# guess → `ask` (naming the token). A resolved target that IS gated (the cwd
# fallback included, on ANY span) still `deny`s below — the stronger decision wins.
_gate_decide() {
  local rf="${1-}" bcwd="${2-}" utok target wt branch issue root hu
  utok=$(hook_target_unexpandable "$rf" "$bcwd" 'push') || utok=""
  # is_publish can see through a command substitution in the -C/cd target that
  # raw extraction cannot span — an unquoted $(…) with whitespace, nested
  # backticks, or a ')' inside a quoted string within a sub. Re-extract from the
  # command-sub-masked string so a $__CMDSUB__ landing in a -C/cd position
  # surfaces as an unexpandable target → ask (ALI-32). Positional args are
  # ignored, so a sub elsewhere (git push origin $(rev)) does not spuriously ask.
  if [ -z "$utok" ] && hook_target_unexpandable "$(hook_mask_cmdsubs "$rf")" "$bcwd" 'push' >/dev/null 2>&1; then
    utok='a command substitution'
  fi
  # Gate 2: resolve EVERY repo this site's pushes target — one line per
  # `git … push` span (hook_target_dirs; a site with no git-push span, e.g. a
  # bare `gh pr create`, yields its leading-cd endpoint exactly as before). Only
  # the string's own spans are candidates — the base cwd is never injected — so
  # `git -C <approved> push; git -C <approved> push` from a gated cwd still
  # allows. A target inside a .git dir (`cd repo/.git && git push`) maps back to
  # its work tree. The work tree of each `gh pr create|new --head <branch>` is one
  # more candidate (hook_gh_pr_head_dirs), judged by the same Gate 3.
  while IFS= read -r target; do
    [ -n "$target" ] && [ -d "$target" ] || continue
    if ! hook_in_git_repo "$target"; then
      wt=$(hook_work_tree_of "$target") || wt=""
      [ -n "$wt" ] && target="$wt"
    fi
    hook_in_git_repo "$target" || continue
    branch=$(hook_branch "$target") || branch=""       # detached HEAD → no branch → not gated
    issue=$(basename "$branch" 2>/dev/null) || issue=""
    root=$(hook_repo_root "$target") || root=""
    # Gate 3: active plan without its approval marker → deny. The first gated
    # span decides the site: deny beats the ask a sibling span may carry.
    if [ -n "$branch" ] && [ -n "$issue" ] && [ -n "$root" ] \
       && [ -f "$root/.plans/$issue.md" ] && [ ! -f "$root/.plans/$issue.approved" ]; then
      printf 'deny%s%s%s%s%s%s' "$TAB" "$issue" "$TAB" "$root" "$TAB" "$branch"; return 0
    fi
  done <<EOF
$(hook_target_dirs "$rf" "$bcwd" 'push')
$(hook_gh_pr_head_dirs "$rf" "$bcwd")
EOF
  [ -n "$utok" ] && { printf 'ask%s%s' "$TAB" "$utok"; return 0; }
  # Gate 2b — the same rule for `gh pr create|new --head`: a head that cannot be
  # read (an expansion as the value, or as a whole word that may carry the flag)
  # may name a gated branch, so it is not turned into an allow while some work
  # tree of that repository has a plan without its marker → `ask`. No gated work
  # tree there → nothing to hide → falls through to allow.
  hu=$(hook_gh_pr_head_unreadable "$rf" "$bcwd") || hu=""
  [ -n "$hu" ] && { printf 'askhead%s%s' "$TAB" "$hu"; return 0; }
  printf 'allow'
}

final=allow; final_issue=""; final_root=""; final_branch=""; final_tok=""; final_ask=""
_absorb() {   # fold one _gate_decide result in: deny wins over ask wins over allow
  local line="${1-}" dec pay more
  dec="${line%%$TAB*}"; pay="${line#*$TAB}"; [ "$dec" = "$line" ] && pay=""
  case "$dec" in
    deny)
      final=deny
      if [ -z "$final_issue" ]; then   # issue <TAB> judged work tree <TAB> branch
        final_issue="${pay%%$TAB*}"; more="${pay#*$TAB}"; [ "$more" = "$pay" ] && more=""
        final_root="${more%%$TAB*}"; final_branch="${more#*$TAB}"; [ "$final_branch" = "$more" ] && final_branch=""
      fi ;;
    ask|askhead)
      [ "$final" = deny ] || { final=ask; [ -n "$final_tok" ] || { final_tok="$pay"; final_ask="$dec"; }; } ;;
  esac
}

# Each publishing local-shell body, judged against the cwd its leading outer
# `cd` chain lands in (body_cwd = hook_leading_cd_dir, which follows only `cd`
# hops and ignores a top-level `git -C` — a `-C` redirects one command, it does
# NOT change the shell's cwd the body inherits). So `cd <gated> && bash -c "git
# push"` denies, `cd <approved> && bash -c "git push"` allows, and a preceding
# `git -C <approved> push` does not fool a bare body push into looking approved.
body_cwd=$(hook_leading_cd_dir "$cmd" "$cwd")
while IFS= read -r body; do
  [ -n "$body" ] || continue
  is_publish_text "$body" && _absorb "$(_gate_decide "$body" "$body_cwd")"
done <<EOF
$(hook_local_shell_bodies "$cmd")
EOF
# Does an ssh body publish? An ssh push runs on a REMOTE host, so we never
# resolve its remote `-C` locally, but a push ISSUED from a gated cwd is still
# judged against that cwd (as before) via the base-cwd candidate below. This is
# tracked independently of the local bodies so that a local body publishing
# alongside an ssh body (`ssh host "git push"; bash -c "git -C <approved> push"`)
# cannot silently drop the ssh cwd check.
ssh_pub=0
while IFS= read -r sbody; do
  [ -n "$sbody" ] || continue
  is_publish_text "$sbody" && { ssh_pub=1; break; }
done <<EOF
$(hook_ssh_bodies "$cmd")
EOF
# The base-cwd candidate (pre-ALI-28 decision): evaluated for a TOP-LEVEL publish
# or an ssh-body publish — both judged against the base cwd, not a redirecting
# local `-C`. A local body that redirects via its own `-C` is judged only by that
# resolved target, so a gated cwd never over-denies it.
if [ "$outer_pub" = 1 ] || [ "$ssh_pub" = 1 ]; then
  _absorb "$(_gate_decide "$cmd" "$cwd")"
fi

case "$final" in
  deny)
    # The judged work tree is not always the one the command runs in (`git -C`,
    # a `cd` hop, `gh pr create --head <branch>`): a relative `.plans/…` would
    # then put the marker in the wrong checkout and the deny would repeat, so
    # name the marker by absolute path and say which branch is meant.
    here=$(hook_repo_root "$cwd") || here=""
    if [ -n "$final_root" ] && [ "$final_root" != "$here" ]; then
      printf 'decision\tdeny\nreason\t%s\n' \
        "BLOCKED by the ship gate: $final_root/.plans/$final_issue.approved not found. Branch '$final_branch', checked out in work tree $final_root (not the directory this command runs in), has a ship-issue gate key ($final_root/.plans/$final_issue.md); show the ship stop, wait for the user's explicit yes, then write \"$final_root/.plans/$final_issue.approved\" and retry."
    else
      printf 'decision\tdeny\nreason\t%s\n' \
        "BLOCKED by the ship gate: .plans/$final_issue.approved not found. This branch has a ship-issue gate key (.plans/$final_issue.md); show the ship stop, wait for the user's explicit yes, then write .plans/$final_issue.approved and retry."
    fi ;;
  ask)
    if [ "$final_ask" = askhead ]; then
      printf 'decision\task\nreason\t%s\n' \
        "Ship gate: cannot read which branch this pull request is for — '${final_tok%%$TAB*}' is not a literal --head value — and work tree ${final_tok#*$TAB} has a ship-issue gate key without its approval marker, so the pull request may be for that branch. Re-run with a literal --head <branch> (or with no --head, from that branch's own work tree), or confirm this pull request is intended."
    else
      printf 'decision\task\nreason\t%s\n' \
        "Ship gate: cannot resolve this publish's target directory — it is given by '$final_tok', which embeds a shell expansion, so .plans/<branch>.approved in the target repo cannot be verified. Re-run with a literal absolute path for -C/cd (e.g. git -C /abs/worktree push), or confirm this push is intended."
    fi ;;
  *)
    printf 'decision\tallow\n' ;;
esac
exit 0
