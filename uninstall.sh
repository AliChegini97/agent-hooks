#!/usr/bin/env bash
# Remove the symlinks agent-hooks installed. Leaves ~/.config/agent-identity.env
# and any backups in place.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for a in "$ROOT"/adapters/claude/*.sh; do
  t="$HOME/.claude/hooks/$(basename "$a")"; [ -L "$t" ] && rm -f "$t" && echo "  ✓ removed $t" || true
done
for a in "$ROOT"/adapters/cursor/*.sh; do
  t="$HOME/.cursor/hooks/$(basename "$a")"; [ -L "$t" ] && rm -f "$t" && echo "  ✓ removed $t" || true
done
echo "Uninstalled. The starters' hook registrations still reference these names; re-run the starters' install.sh or agent-hooks/install.sh to restore."
