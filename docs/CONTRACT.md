# agent-hooks — the core / adapter contract

One decision, two dialects. Every rule is implemented **once** as a *core* script
that knows nothing about Claude Code or Cursor; a thin *adapter* per platform
parses that platform's stdin JSON, calls the core, and emits that platform's
response. The parity test feeds identical situations to both adapters and asserts
identical decisions.

```
adapters/claude/<name>.sh   ──┐                       ┌── ~/.claude/hooks/<name>.sh   (symlink)
                              ├─→ core/<rule>.sh  ←───┤
adapters/cursor/<name>.sh   ──┘                       └── ~/.cursor/hooks/<name>.sh   (symlink)
```

Hook *registration* (which script runs on which event) stays in the starters:
`claude-code-starter/settings.template.json` (`hooks:` block) and
`cursor-starter/hooks.json`. Both reference hooks by file name, so the adapter
file names are the contract with the starters. Adding a hook = adding a core +
two adapters here **and** an entry in each starter.

## Retiring or renaming a hook

The two starters deliver a registration differently:

- **Cursor:** `~/.cursor/hooks.json` is a symlink to the tracked file, so an
  entry removed or renamed in `cursor-starter` is gone from the machine at once.
- **Claude Code:** the `claude-code-starter` installer builds each machine's
  `~/.claude/settings.json` by adding the template's registrations to what the
  machine already has. It never removes one.

So after any of these, delete the old entry from each machine's
`~/.claude/settings.json` by hand:

| Change | What a machine is left with until then |
|---|---|
| adapter retired | its registration stays and names a script that is no longer linked |
| adapter renamed | the new name is added; the old one stays and names a script that is no longer linked |
| matcher changed in the template | the entry under the old matcher stays, so the script runs under both |

`install.sh` here ends by printing every hook command in the live settings;
compare that list with `adapters/claude/` to find a leftover.

## Core scripts (`core/<rule>.sh`)

Input is environment variables set by the adapter — never stdin, never JSON:

| Variable | Meaning |
|---|---|
| `HOOK_PLATFORM` | `claude` or `cursor` (cores rarely need it) |
| `HOOK_COMMAND` | the shell command about to run (shell hooks) |
| `HOOK_CWD` | where the agent is: stdin `cwd`, else `workspace_roots[0]`, else `CLAUDE_PROJECT_DIR`, else `PWD` |
| `HOOK_FILE_PATH` | file being read / edited (read and edit hooks) |
| `HOOK_SOURCE` | session-start source: `startup`, `resume`, `clear`, `compact`, … |
| `HOOK_TOOL_NAME` | platform tool name (`Bash`, `Shell`, `Read`, …) |

Output is TAB-separated `key<TAB>value` lines on stdout:

| Key | Value | Used by |
|---|---|---|
| `decision` | `allow` \| `deny` \| `ask` (missing = allow) | permission hooks |
| `reason` | one line shown to the user and the model | permission hooks |
| `updated_command` | rewritten command (adapter emits `updatedInput` / `updated_input`); repeatable — one record per line of a multi-line command, joined in order | permission hooks |
| `context` | text for the model (repeatable) | session-start, post-edit |
| `env` | `KEY=VALUE` (repeatable) | session-start |
| `env_under` | `DIR<TAB>KEY=VALUE` (repeatable; `DIR` = `*` is the fallback): `KEY` takes `VALUE` when the command's physical cwd is under `DIR`, resolved when the env file is sourced | session-start, cwd-change (Claude only) |
| `followup` | one-shot follow-up message | stop |

Cores **always exit 0** and print nothing on stderr in normal operation. A core
that cannot decide prints `decision<TAB>allow`. Cores may touch the filesystem only
in the ways the original hooks did (scratch excludes, retro marker files).

Cores source `lib/hooklib.sh` for payload-independent helpers: command shape
tests (`hook_is_git_subcommand`, `hook_is_gh_subcommand`, `hook_cmd_matches`,
`hook_code_only` = quotes emptied, `hook_code_view` = quotes kept, both free of
comments and heredoc bodies; `hook_shell_bodies` = one-level `sh -c`/`eval`/`ssh`
bodies; `hook_mask_cmdsubs` = command substitutions (`$(…)`/backtick) replaced by
a placeholder, a publish-detection aid so a sub in a `-C`/`cd` target does not
break the `git … push` span — detection-only, never used to hide sub contents
from a guard that needs them), repo resolution (`hook_target_dir cmd cwd [sub]` — pass the git
subcommand so `-C` is read from that command only; **first matching span only**, the
contract every single-target core relies on; `hook_target_dirs cmd cwd [sub]` — the
plural for the publish gate: one target per matching span, one per line in command
order, at least one line; a span with `-C` composes that `-C` against the cwd
after command-position `cd` hops in the text before that span (`cd <gated> &&
git -C .` is the gated repo); a span without `-C` is that prefix cwd (not only a
leading chain), so a later bare push after an intervening `cd` is judged
(ALI-34); `hook_target_unexpandable
cmd cwd [sub]` — the first `-C`/`cd` target token that embeds a shell expansion
($VAR, ${VAR}, $(…), backtick), including a `cd` in every span's prefix, for a publish guard that must not let an unresolvable
target fall back to cwd; `hook_in_git_repo`,
`hook_work_tree_of`, `hook_common_dir`, `hook_ensure_scratch_excludes`), path
matching with boundaries (`hook_text_mentions_path`, `hook_path_under`,
`hook_realpath_or_raw`), and the identity-zone helpers (`hook_zone_for_path`,
`hook_zone_var`, `hook_zones`, `hook_other_zones`).

`env` keys must be shell identifiers (`[A-Za-z_][A-Za-z0-9_]*`); both emitters
drop anything else, because Claude Code sources `CLAUDE_ENV_FILE` before every
Bash call. `decision` values other than `allow|deny|ask` are treated as `ask`
with a "malformed core output" reason so a broken core is visible, not silent.

`env_under` is for a value that depends on where the shell is. Claude Code keeps
one env file per hook (`setup` < `sessionstart` < `cwdchanged` < `filechanged`,
then hook index) and splices their concatenation into **every** Bash call's
command string, so `claude_emit_session` renders the rows as one `case` per key
on `/bin/pwd -P` (getcwd-based and unshadowable, `builtin pwd -P` as fallback) —
the first `DIR` the physical cwd is under wins, `*` last — and the value is
recomputed at the start of each call. That is what survives the silent
cwd reset (below); a static `env` export written at a CwdChanged cannot. The
Cursor emitter ignores `env_under` (its sessionStart env never reaches the
Shell tool).

## Adapters (`adapters/<platform>/<name>.sh`)

Each adapter is ~15 lines:

```bash
#!/usr/bin/env bash
set -u
_self="${BASH_SOURCE[0]}"; while [ -L "$_self" ]; do _t=$(readlink "$_self"); case "$_t" in /*) _self="$_t" ;; *) _self="$(dirname "$_self")/$_t" ;; esac; done
. "$(cd "$(dirname "$_self")/../.." && pwd)/lib/hooklib.sh"
hook_read_payload
HOOK_PLATFORM=claude HOOK_COMMAND=$(hook_command) HOOK_CWD=$(hook_cwd) HOOK_TOOL_NAME=$(hook_tool_name)
export HOOK_PLATFORM HOOK_COMMAND HOOK_CWD HOOK_TOOL_NAME
claude_emit_pretool "$(hook_core attribution)"
exit 0
```

Emitters in `lib/hooklib.sh` do the dialect mapping:

| Situation | Claude Code | Cursor |
|---|---|---|
| permission (pre-tool) | `claude_emit_pretool` → `hookSpecificOutput.permissionDecision` (+`updatedInput`) | `cursor_emit_permission` → `{permission, user_message, agent_message}` (+`updated_input`, preToolUse only) |
| text for the model after an edit | `claude_emit_block_if … context` → exit 2 + stderr (the only channel) | `cursor_emit_context` → `{additional_context}` |
| stop-time follow-up | `claude_emit_block_if … followup` → exit 2 + stderr | `cursor_emit_followup` → `{followup_message}` |
| session start / cwd change | `claude_emit_session` → stdout context; `env` → `export` lines and `env_under` → a `case` on `/bin/pwd -P`, appended to `$CLAUDE_ENV_FILE` | `cursor_emit_context` → `{additional_context, env}` (`env_under` ignored) |

Platform facts the adapters encode (do not re-derive):

- Claude's `CLAUDE_PROJECT_DIR` stays at the session's start root inside worktrees
  and after `cd`; stdin `cwd` follows the agent. Always prefer `cwd`.
- Claude Code resets the shell to the session's original dir after a Bash
  command leaves it outside the allowed working directories ("Shell cwd was
  reset to …") **without** firing `CwdChanged` and without clearing the
  `cwdchanged` env file — while the `cd` itself did fire `CwdChanged` for the
  outside dir. Anything cwd-dependent in the session env must be `env_under`.
- Cursor frequently sends `cwd: ""`; `workspace_roots[0]` is the fallback.
- Cursor's sessionStart `env` reaches later *hook processes only*, never the
  agent's Shell tool. Only a `preToolUse` hook can rewrite a command
  (`updated_input`); `beforeShellExecution` cannot.
- Cursor honours `ask` on `beforeShellExecution` but not on `preToolUse`;
  `failClosed: true` on a crashing script blocks every tool — adapters must emit
  a decision on every path.
- Claude's `Read(...)` permission-deny rules also cover `cat`/`head`/`sed` of
  those paths from Bash; Cursor's `beforeReadFile` does not.
  Cursor's `beforeReadFile` also fires for the Read tool only — Grep, ListDir
  and the write tools never reach it — so `tool-path-guard` (preToolUse, every
  non-Shell tool) applies the same list plus the zones' identity files to the
  tool_input's path field (core/tool-path.sh).

## Fail-open by design

Adapters allow on any internal error (missing `jq`, unparsable payload, missing
core). Guards that must fail closed rely on the platform: Cursor
`failClosed: true` on the hooks.json entry; Claude has no equivalent, so a Claude
guard failing open is a known limitation documented per hook.

## Tests

`tests/parity.sh [hook …]` builds throwaway git fixtures, runs every case in
`tests/cases/<hook>.tsv` through both adapters, and fails on any expectation or
parity mismatch. Case format (TAB-separated, `#` comments, `\n` escapes honoured):

```
expect	cwd	input	note	[requires]
```

`expect` ∈ `allow deny ask context nocontext followup nofollowup rewrite env noenv kept`.
`cwd`/`input` may use `$T` (temp root), `$REPO` (main checkout, branch
`ach/pending` with an unapproved `.plans/pending.md`), `$WT` (worktree on
`ach/approved` with `.plans/approved.md` + `.plans/approved.approved`, no RETRO).
`input` is the command (shell hooks), file path (read/edit hooks), source (session)
or `-` (stop). For `session-env` hooks it is `<source>` (SessionStart) or
`cwdchanged` (CwdChanged into `cwd`), optionally followed by `@<dir>`: the
directory the shell is really in when the env file is sourced (default `cwd`).
The file is evaluated under bash and zsh (both must agree) with a sentinel
exported first: `env` means `GH_CONFIG_DIR` resolves to that directory's zone
dir, `noenv` that it was exported empty, `kept` that the hook wrote nothing and
the sentinel survived. `requires` names a binary the case needs (e.g. `ruff`);
the case is skipped when it is absent.

`$HOME` is redirected to `$T/home` for the whole run, so `~/…` entries of
`config/secret-paths.txt` resolve inside the fixture and never touch the real
home. The identity fixture (`$AGENT_IDENTITY_ENV`) defines zones `A` and `B`
rooted at `$T/zoneA` and `$T/zoneB`, with gh config dirs at
`$T/home/.config/gh-A` and `gh-B` — under `~/.config/gh*` exactly as on the
machine, so a case can exercise the credential list and the identity zones
against the same path.
