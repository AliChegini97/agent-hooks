#!/usr/bin/env bash
# Remove the symlinks agent-hooks installed. Leaves ~/.config/agent-identity.env
# and any backups in place.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Only remove links that point INTO this repo — never someone else's hook.
for a in "$ROOT"/adapters/claude/*.sh; do
  t="$HOME/.claude/hooks/$(basename "$a")"
  [ -L "$t" ] && [ "$(readlink "$t")" = "$a" ] && rm -f "$t" && echo "  ✓ removed $t" || true
done
for a in "$ROOT"/adapters/cursor/*.sh; do
  t="$HOME/.cursor/hooks/$(basename "$a")"
  [ -L "$t" ] && [ "$(readlink "$t")" = "$a" ] && rm -f "$t" && echo "  ✓ removed $t" || true
done
echo "Uninstalled. WARNING: ~/.cursor/hooks.json and ~/.claude/settings.json still register these names;"
echo "Cursor's failClosed entries now point at nothing and will block every tool until you re-run agent-hooks/install.sh."
