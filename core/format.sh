#!/usr/bin/env bash
# core/format.sh — after an edit, format the file with the REPO'S OWN formatter
# (never impose one the repo does not configure), then fast-lint that one file.
# Real lint findings become `context` lines for the model; every tool-failure
# path (missing tool, formatter crash, linter crash / bad config) prints no
# context so a broken tool never blocks an edit. Slow suites (pytest, tsc,
# eslint) deliberately do not run here — they belong in the dev pipeline.
#
# Formatters, by file type, only when the repo configures them:
#   *.py   ruff (ruff.toml / .ruff.toml / [tool.ruff] / .venv/bin/ruff) → format + check
#          else black ([tool.black]) → format only
#   *.js *.jsx *.ts *.tsx *.css   prettier from node_modules/.bin only
#   *.rs   rustfmt, only next to a Cargo.toml
#   *.go   gofmt
#
# Input: HOOK_FILE_PATH. The repo root is resolved from the FILE's directory
# (not HOOK_CWD), so edits in a worktree or outside the session root format
# with that tree's own config. Output: core protocol (docs/CONTRACT.md) —
# `context` lines only; no output means nothing to report.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

file="${HOOK_FILE_PATH:-}"
[ -n "$file" ] && [ -f "$file" ] || exit 0

dir=$(dirname "$file")
root=$(hook_repo_root "$dir"); [ -n "$root" ] || root="$dir"
base="${file##*/}"

# Diagnostics only; the adapter's hook_core discards core stderr, so these are
# visible only when the core is run by hand. Never a protocol line.
warn() { printf '[format-hook] %s\n' "$*" >&2; }

# emit_context <text>: one `context` protocol line per input line (the adapters
# re-join them with newlines), so multi-line linter output survives the TSV.
emit_context() {
  printf '%s\n' "${1-}" | while IFS= read -r l || [ -n "$l" ]; do printf 'context\t%s\n' "$l"; done
}

# Prefer the repo's own copy of a tool (.venv, node_modules) over PATH.
find_tool() {
  if [ -x "$root/.venv/bin/$1" ]; then printf '%s' "$root/.venv/bin/$1"; return 0; fi
  if [ -x "$root/node_modules/.bin/$1" ]; then printf '%s' "$root/node_modules/.bin/$1"; return 0; fi
  command -v "$1" 2>/dev/null
}

case "$file" in
  *.py)
    uses_ruff=0; uses_black=0
    { [ -f "$root/ruff.toml" ] || [ -f "$root/.ruff.toml" ] || grep -qs 'tool\.ruff' "$root/pyproject.toml"; } && uses_ruff=1
    grep -qs 'tool\.black' "$root/pyproject.toml" && uses_black=1
    [ -x "$root/.venv/bin/ruff" ] && uses_ruff=1
    if [ "$uses_ruff" = 1 ]; then
      ruff=$(find_tool ruff) || exit 0
      [ -n "$ruff" ] || exit 0
      "$ruff" format --quiet "$file" >/dev/null 2>&1 || warn "ruff format failed on $base"
      out=$("$ruff" check --quiet "$file" 2>&1); rc=$?
      if [ "$rc" -eq 1 ] && [ -n "$out" ]; then
        # rc 1 = real findings on the edited file — surface them to the model.
        emit_context "[format-hook] ruff findings on $base — fix before moving on:"
        emit_context "$(printf '%s\n' "$out" | head -40)"
      elif [ "$rc" -ne 0 ]; then
        # rc 2+ = ruff itself failed (bad config, crash, missing binary) — this
        # is not a finding on the file; warn (stderr) and report nothing.
        warn "ruff check errored (rc=$rc) on $base: $(printf '%s\n' "$out" | head -5 | tr '\n' ' ')"
      fi
    elif [ "$uses_black" = 1 ]; then
      black=$(find_tool black) || exit 0
      [ -n "$black" ] || exit 0
      "$black" --quiet "$file" >/dev/null 2>&1 || warn "black failed on $base"
    fi
    ;;
  *.js|*.jsx|*.ts|*.tsx|*.css)
    # Only when the repo itself ships prettier — never format with a global one.
    if [ -x "$root/node_modules/.bin/prettier" ]; then
      "$root/node_modules/.bin/prettier" --log-level warn --write "$file" >/dev/null 2>&1 \
        || warn "prettier failed on $base"
    fi
    ;;
  *.rs)
    if [ -f "$root/Cargo.toml" ] && command -v rustfmt >/dev/null 2>&1; then
      rustfmt "$file" >/dev/null 2>&1 || warn "rustfmt failed on $base"
    fi
    ;;
  *.go)
    if command -v gofmt >/dev/null 2>&1; then
      gofmt -w "$file" >/dev/null 2>&1 || warn "gofmt failed on $base"
    fi
    ;;
esac
exit 0
