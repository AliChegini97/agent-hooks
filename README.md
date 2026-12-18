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

Hook *registration* stays in the starters — `claude-code-starter/settings.template.json`
and `cursor-starter/hooks.json` reference these adapters by file name.

## Rules

| Core | Claude Code adapter | Cursor adapter | Rule |
|---|---|---|---|
| `snapshot` | `session-context` (SessionStart) | `session-context` (sessionStart) | repo snapshot; fetch + starter-drift line on startup only |
| `identity-env` | `identity-env` (SessionStart + CwdChanged → `CLAUDE_ENV_FILE`) | `identity-rewrite` (preToolUse Shell) | `gh` uses the identity tree's `GH_CONFIG_DIR`, resolved from the shell's cwd at every Bash call |
| `attribution` | `attribution-veto` | `attribution-veto` | no AI attribution in commit/PR text: `git commit`, `gh pr create\|new\|edit`, also with option words (`-R o/r`, `--title x`) before or after `pr` (`config/attribution-markers.txt`) |
| `scratch` | `scratch-guard` | `scratch-guard` | `.plans/` and `.review/` never staged; git excludes kept |
| `gate` | `gate-guard` | `gate-guard` | ship gate: no `git push` and no `gh pr create` / `gh pr new` (also with option words such as `-R o/r` or `--title x` before or after `pr`) without `.plans/<issue>.approved`; `--head <branch>`, before or after the verb, is also judged by the worktree that has that branch checked out, and a `--head` that cannot be read (`"$B"`, `$(…)`, a word that is itself an expansion) asks while a worktree of that repository is gated. Not seen: `gh api`, the web page, `gh pr ready`, a publish inside a double-quoted command substitution (`url="$(gh pr create …)"`) |
| `identity` | `identity-guard` | `identity-guard` | no `gh auth` mutation, identity-config writes, HTTPS remotes, other tree's identity files |
| `secrets-shell` | `secrets-shell-guard` | `secrets-shell-guard` | credential paths in commands, `sudo`, keychain readers; `.env*` asks |
| `secrets-read` | — (`Read(...)` deny mirror, `docs/secret-paths-claude.md`) | `secrets-guard` (beforeReadFile) | credential paths (`config/secret-paths.txt`) |
| `tool-path` | — (`Read`/`Edit` deny mirror) | `tool-path-guard` (preToolUse, non-Shell tools) | editor/search tools over credential paths and identity files |
| `worktree` | `worktree-guard` | `worktree-guard` | worktrees and clones stay in their identity tree |
| `format` | `format-fast-check` (PostToolUse) | `format-fast-check` (afterFileEdit) | repo-native formatter + fast lint |
| `retro` | `retro-nag` (Stop) | `retro-nag` (stop) | one journal-line reminder per shipped issue |

All PreToolUse/beforeShellExecution guards are registered `failClosed` in Cursor
except `scratch-guard` (it asks). Every adapter allows on internal error.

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

Retire or rename a hook: the Claude Code registration has to be deleted by hand
on each machine — see "Retiring or renaming a hook" in `docs/CONTRACT.md`.
