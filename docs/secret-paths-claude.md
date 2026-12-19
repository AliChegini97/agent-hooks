# secret-paths → Claude Code `permissions.deny`

Claude Code has no `secrets-guard` adapter. Its `Read(...)` permission-deny rules
already do the job — and, unlike Cursor's `beforeReadFile`, they also cover
`cat`/`head`/`sed` of those paths from Bash — so Claude mirrors
`config/secret-paths.txt` declaratively. Paste this block into
`claude-code-starter/settings.template.json` under `permissions.deny`, in place
of the `Read(...)` rules already there, keeping the `Edit(...)` rules (below)
and `"Bash(sudo:*)"`:

```json
"Read(**/.env)",
"Read(**/.env.*)",
"Read(~/.ssh/**)",
"Read(~/.aws/**)",
"Read(~/.config/gh*/**)",
"Read(~/.netrc)",
"Read(~/.docker/config.json)",
"Read(~/.kube/**)",
"Read(~/.claude/.credentials.json)",
"Read(~/.claude.json)",
"Read(~/.codex/auth.json)",
"Read(~/.npmrc)",
"Read(~/.pypirc)"
```

Regenerate the block from the list (positive entries only, `!` exceptions and
comments dropped):

```bash
grep -Ev '^[[:space:]]*(#|!|$)' config/secret-paths.txt | sed 's/.*/"Read(&)",/'
```

## Write side: `Edit(...)` mirror

Cursor's `tool-path-guard` (preToolUse, `core/tool-path.sh`) denies editor
writes and deletes to credential stores and to the identity files of every
zone, and content searches (Grep) rooted above a protected directory. Claude
mirrors the write half with `Edit(...)` deny rules — they govern Edit, Write,
MultiEdit and NotebookEdit — while `Read(...)` rules already govern Grep, Glob
and LS. The `**/.env*` entries are deliberately absent: an agent may create or
edit a `.env` file (reading one stays denied), matching the Cursor core.

```json
"Edit(~/.ssh/**)",
"Edit(~/.aws/**)",
"Edit(~/.config/gh*/**)",
"Edit(~/.netrc)",
"Edit(~/.docker/config.json)",
"Edit(~/.kube/**)",
"Edit(~/.claude/.credentials.json)",
"Edit(~/.claude.json)",
"Edit(~/.codex/auth.json)",
"Edit(~/.npmrc)",
"Edit(~/.pypirc)",
"Edit(~/.gitconfig)",
"Edit(~/.gitconfig-*)"
```

Regenerate (home-directory entries only, plus the two gitconfig rules, which
stand in for the machine's `ZONE_*_GITCONFIG` fragments):

```bash
grep -Ev '^[[:space:]]*(#|!|$)' config/secret-paths.txt | grep -v '^\*\*/' | sed 's/.*/"Edit(&)",/'
printf '"Edit(~/.gitconfig)",\n"Edit(~/.gitconfig-*)"\n'
```

## On a machine, rules are only added

The template is not the file Claude Code reads. The `claude-code-starter`
installer joins the template's `permissions.deny` into each machine's
`~/.claude/settings.json` and never removes a rule from it. A rule added to the
template reaches a machine at its next starter install. A rule dropped from the
template (because its entry left `config/secret-paths.txt`) stays on every
machine that already has it, until it is deleted from that machine's
`~/.claude/settings.json` by hand.

## Mapping notes

| `secret-paths.txt` | Claude rule | Cursor core |
|---|---|---|
| `**/NAME` | `Read(**/NAME)` — gitignore-style, any depth | basename glob |
| `~/dir/**` | `Read(~/dir/**)` — `~` = home, `*` allowed in the segment | dir itself + anything under it |
| `~/file` | `Read(~/file)` | exact path (raw, lexical and realpath spellings) |
| `!ENTRY` | **no equivalent** — see below | exception, evaluated first |

## Known divergences

- **`.env.example` / `.env.sample` / `.env.template`.** Claude's permission
  system has no negation and `deny` beats `allow`, so `Read(**/.env.*)` also
  denies the three template files that Cursor allows (and, since `Read` deny
  rules cover Bash too, `cat .env.example` is blocked as well). Accepted for
  now: the agent is told the variable names instead. Revisit if this bites.
- **Bash reads.** Claude's `Read(...)` deny also blocks `cat ~/.ssh/id_rsa` in
  Bash; Cursor's `beforeReadFile` sees only the editor's read tool. A Cursor
  `beforeShellExecution` guard for the same list is not part of this hook.
- **Symlinks / `..`.** The Cursor core tests the raw, lexically-normalised and
  realpath spellings of the path. Claude's rule matcher canonicalises on its own
  terms; this repo does not verify it.
