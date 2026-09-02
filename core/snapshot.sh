#!/usr/bin/env bash
# core/snapshot.sh — session-start repo snapshot for the model:
#   [repo-snapshot] branch: X; N commit(s) behind origin/<default><freshness>; dirty files: M
# plus, on startup only, one "[starter-drift] <name>: N uncommitted, branch <b>"
# line per starter repo (the repos behind ~/.claude/CLAUDE.md, ~/.cursor/hooks.json,
# and this agent-hooks checkout) that is dirty or not on its default branch (H4/F08).
# Also installs .plans/ + .review/ into the shared .git/info/exclude (common
# dir, so worktrees are covered) before any `git add` can stage them.
# Network (ls-remote for the default branch, fetch) runs only when HOOK_SOURCE
# is "startup" or empty — Cursor sends no source (F27); resume/clear/compact
# reuse cached refs and say so. Each network call is capped at 5s.
# Not a git repo → prints nothing. No env is emitted (F10).
# Input: HOOK_CWD, HOOK_SOURCE. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cwd="${HOOK_CWD:-$PWD}"; src="${HOOK_SOURCE:-}"
[ -n "$cwd" ] && [ -d "$cwd" ] || exit 0
hook_in_git_repo "$cwd" || exit 0

# Keep the scratch dirs untrackable in this repo (and its worktrees), idempotently.
hook_ensure_scratch_excludes "$cwd"

net=0
case "$src" in startup|'') net=1 ;; esac

# ------------------------------------------------------------ repo snapshot
branch=$(hook_branch "$cwd") \
  || branch=$(git -C "$cwd" rev-parse --short HEAD 2>/dev/null) \
  || branch='?'
[ -n "$branch" ] || branch='?'

behind="no origin remote"
if git -C "$cwd" remote get-url origin >/dev/null 2>&1; then
  default=$(git -C "$cwd" symbolic-ref --short -q refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')
  if [ -z "$default" ] && [ "$net" = 1 ]; then
    # origin/HEAD unset locally — ask the remote once before assuming main.
    default=$(hook_run_capped 5 git -C "$cwd" ls-remote --symref origin HEAD 2>/dev/null \
      | awk '$1 == "ref:" { sub("^refs/heads/", "", $2); print $2; exit }') || default=""
  fi
  [ -n "$default" ] || default=main

  freshness=""
  if [ "$net" = 1 ]; then
    hook_run_capped 5 git -C "$cwd" fetch --quiet --no-tags origin "$default" >/dev/null 2>&1 \
      || freshness=" (fetch failed or timed out — count may be stale)"
  else
    freshness=" (cached refs — no fetch on $src session)"
  fi

  if git -C "$cwd" rev-parse --verify -q "origin/$default" >/dev/null 2>&1; then
    n=$(git -C "$cwd" rev-list --count "HEAD..origin/$default" 2>/dev/null) || n='?'
    behind="$n commit(s) behind origin/$default$freshness"
  else
    behind="origin/$default not found locally"
  fi
fi

dirty=$(git -C "$cwd" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
printf 'context\t[repo-snapshot] branch: %s; %s; dirty files: %s\n' "$branch" "$behind" "$dirty"

# ------------------------------------------------------------ starter drift (no network)
# Default branch without touching the network: origin/HEAD if set, else a local
# main/master, else main.
_drift_default_branch() {
  local d
  d=$(git -C "$1" symbolic-ref --short -q refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')
  [ -n "$d" ] || { git -C "$1" show-ref --verify -q refs/heads/main 2>/dev/null && d=main; }
  [ -n "$d" ] || { git -C "$1" show-ref --verify -q refs/heads/master 2>/dev/null && d=master; }
  printf '%s' "${d:-main}"
}
# _drift_repo_of <path>: root of the repo containing <path> (a dir, or a
# symlink whose readlink target is used). Prints nothing when anything is missing.
_drift_repo_of() {
  local p="${1-}" t dir
  [ -n "$p" ] || return 0
  if [ -L "$p" ]; then
    t=$(readlink "$p" 2>/dev/null) || return 0
    [ -n "$t" ] || return 0
    case "$t" in /*) ;; *) t="$(dirname "$p")/$t" ;; esac
  else
    t="$p"
  fi
  if [ -d "$t" ]; then dir="$t"; else dir=$(dirname "$t"); fi
  [ -d "$dir" ] || return 0
  hook_in_git_repo "$dir" || return 0
  hook_repo_root "$dir"
}
_drift_seen=" "
_drift_check() {   # $1 candidate path
  local root name b def n
  root=$(_drift_repo_of "${1-}"); [ -n "$root" ] || return 0
  root=$(hook_realpath_or_raw "$root")
  case "$_drift_seen" in *" $root "*) return 0 ;; esac
  _drift_seen="$_drift_seen$root "
  name=$(basename "$root")
  b=$(hook_branch "$root") || b=$(git -C "$root" rev-parse --short HEAD 2>/dev/null) || b='?'
  [ -n "$b" ] || b='?'
  def=$(_drift_default_branch "$root")
  # --no-optional-locks: never write another repo's index from a hook.
  n=$(git --no-optional-locks -C "$root" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
  [ -n "$n" ] || n=0
  if [ "$n" != 0 ] || [ "$b" != "$def" ]; then
    printf 'context\t[starter-drift] %s: %s uncommitted, branch %s\n' "$name" "$n" "$b"
  fi
}
# Only on a fresh startup: resume/clear/compact happen many times per session and
# the three status calls cost ~150 ms; drift is a per-machine fact, not per-turn.
if [ "$net" = 1 ]; then
  _drift_check "${HOME:-}/.claude/CLAUDE.md"
  _drift_check "${HOME:-}/.cursor/hooks.json"
  _drift_check "$AGENT_HOOKS_ROOT"
fi

exit 0
