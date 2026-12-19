#!/usr/bin/env bash
# agent-hooks installer: symlink the adapters into ~/.claude/hooks and
# ~/.cursor/hooks (names are the contract with the starters' hook registrations),
# seed the machine-local identity config, run the parity tests.
# Safe to re-run. Backs up real files it replaces; prunes dangling symlinks.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_HOOKS="$HOME/.claude/hooks"
CURSOR_HOOKS="$HOME/.cursor/hooks"
IDENTITY_ENV="${AGENT_IDENTITY_ENV:-$HOME/.config/agent-identity.env}"
BACKUP="$HOME/.claude/backups/agent-hooks-$(date +%Y%m%d_%H%M%S)"

link_file() {
  local src="$1" dst="$2"
  if [ -e "$dst" ] && [ ! -L "$dst" ]; then
    # Same basenames exist for both editors: keep them apart in the backup.
    local sub; sub="$BACKUP/$(basename "$(dirname "$(dirname "$dst")")")"
    mkdir -p "$sub"; cp -R "$dst" "$sub/"; echo "  ⚠ backed up real file: $dst → $sub/"
  fi
  rm -rf "$dst"
  ln -sfn "$src" "$dst"
  echo "  ✓ $dst → $src"
}
prune_dangling() {
  [ -d "$1" ] || return 0
  find "$1" -maxdepth 1 -type l ! -exec test -e {} \; -exec sh -c 'for l; do echo "  ✂ pruned dangling: $l"; rm -f "$l"; done' sh {} +
}

echo "agent-hooks: $ROOT"
mkdir -p "$CLAUDE_HOOKS" "$CURSOR_HOOKS"
chmod +x "$ROOT"/adapters/*/*.sh "$ROOT"/core/*.sh "$ROOT"/tests/*.sh 2>/dev/null || true

echo "🪝 Claude Code adapters → $CLAUDE_HOOKS"
for a in "$ROOT"/adapters/claude/*.sh; do link_file "$a" "$CLAUDE_HOOKS/$(basename "$a")"; done
prune_dangling "$CLAUDE_HOOKS"

echo "🪝 Cursor adapters → $CURSOR_HOOKS"
for a in "$ROOT"/adapters/cursor/*.sh; do link_file "$a" "$CURSOR_HOOKS/$(basename "$a")"; done
prune_dangling "$CURSOR_HOOKS"

echo "📐 Cursor rules → $HOME/.cursor/rules"
mkdir -p "$HOME/.cursor/rules"
for r in "$ROOT"/rules/*.mdc; do [ -f "$r" ] && link_file "$r" "$HOME/.cursor/rules/$(basename "$r")"; done

echo "🔑 identity zones config"
if [ -f "$IDENTITY_ENV" ]; then
  echo "  ✓ present: $IDENTITY_ENV"
else
  mkdir -p "$(dirname "$IDENTITY_ENV")"
  cp "$ROOT/config/agent-identity.env.example" "$IDENTITY_ENV"
  chmod 600 "$IDENTITY_ENV"
  echo "  ➜ seeded $IDENTITY_ENV from the example — EDIT IT (identity hooks no-op until ZONES match this machine)"
fi

if [ "${1:-}" != "--no-test" ]; then
  echo "🧪 parity tests"
  if bash "$ROOT/tests/parity.sh" >"$ROOT/.last-parity.log" 2>&1; then
    tail -1 "$ROOT/.last-parity.log" | sed 's/^/  /'
  else
    echo "  ⚠ parity tests FAILED — see $ROOT/.last-parity.log" >&2
  fi
fi

echo
echo "Hook commands registered on this machine (the starters' entries must match adapter"
echo "file names; ~/.claude/settings.json can also hold your own hooks and leftovers):"
[ -f "$HOME/.claude/settings.json" ] && jq -r '.hooks | to_entries[] | .value[].hooks[].command' "$HOME/.claude/settings.json" 2>/dev/null | sed 's/^/  claude: /' || true
[ -f "$HOME/.cursor/hooks.json" ] && jq -r '.hooks | to_entries[] | .value[].command' "$HOME/.cursor/hooks.json" 2>/dev/null | sed 's/^/  cursor: /' || true
echo "Done."
