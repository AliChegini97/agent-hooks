# agent-hooks

One implementation of every agent guardrail, two dialects. The hook scripts that
Claude Code (`~/.claude/hooks/`) and Cursor (`~/.cursor/hooks/`) run on this
machine are thin adapters symlinked from here; each rule lives once in `core/`
and a parity test proves both editors decide identically.

```
core/<rule>.sh            the decision, platform-agnostic (env in, TSV out)
adapters/claude/<name>.sh Claude Code dialect (PreToolUse JSON, exit 2, CLAUDE_ENV_FILE)
adapters/cursor/<name>.sh Cursor dialect ({permission,...}, additional_context, followup_message)
lib/hooklib.sh            payload parsing, repo/worktree resolution, path matching, identity zones, emitters
config/                   shared lists (attribution markers, secret paths) + identity example
tests/parity.sh           fixtures + cases; run before every commit
docs/CONTRACT.md          the core/adapter protocol and the platform facts it encodes
```

Hook *registration* stays in the starters — `claude-code-starter/settings.json`
and `cursor-starter/hooks.json` reference these adapters by file name.

## Install

```bash
git clone <this repo> ~/phd/agent-hooks
cd ~/phd/agent-hooks && ./install.sh
$EDITOR ~/.config/agent-identity.env      # machine-local; never committed
```

`~/.config/agent-identity.env` maps directory trees to git/gh identities (see
`config/agent-identity.env.example`). It is configuration for *this* machine and
deliberately lives outside every repo; identity hooks no-op without it.

## Develop

```bash
tests/parity.sh                 # all hooks
tests/parity.sh gate-guard      # one hook
VERBOSE=1 tests/parity.sh       # raw adapter output on failure
```

Add a hook: `core/<rule>.sh` + `adapters/claude/<name>.sh` +
`adapters/cursor/<name>.sh` + `tests/cases/<name>.tsv`, then register `<name>`
in both starters. Read `docs/CONTRACT.md` first.
