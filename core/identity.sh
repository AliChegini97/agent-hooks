#!/usr/bin/env bash
# core/identity.sh — keep an agent on the git/gh identity of the tree it is in.
# Policy is active only when ~/.config/agent-identity.env exists (D1: the split
# is machine configuration). Denies, for the zone of HOOK_CWD:
#   1. gh auth login|switch|logout|refresh|setup-git|token and
#      gh auth status --show-token/-t (also inside $( ) and backticks);
#   2. persistent identity-config WRITES: git config [scope] <identity key>
#      <value> / --unset / --add / --replace-all / --edit, git -c <identity
#      key>=…, git commit --author, GIT_AUTHOR_*/GIT_COMMITTER_* assignments,
#      GH_TOKEN / GH_ENTERPRISE_TOKEN / GITHUB_TOKEN assignments,
#      GH_CONFIG_DIR= pointing anywhere but this zone's dir, and
#      git remote set-url|add … https://github.com (HTTPS pulls keychain
#      credentials — a different identity). Read forms (git config user.email,
#      --get, -l, --show-origin) stay allowed;
#   3. the OTHER zones' identity files (gitconfig fragment, gh config dir, SSH
#      key and .pub) and `direnv exec <other tree>`; outside every zone, ALL
#      zones' identity files and any direnv exec / GH_CONFIG_DIR= are denied.
# Everything else allows. This is a guardrail against a well-meaning agent
# "fixing" the fail-closed identity, not a sandbox.
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }
hook_identity_available || { printf 'decision\tallow\n'; exit 0; }

deny() { printf 'decision\tdeny\nreason\t%s\n' "$1"; exit 0; }

code=$(hook_code_only "$cmd")                           # shape tests (quotes emptied)
view=$(hook_code_view "$cmd")                           # literal args (quotes kept)
lower=$(printf '%s' "$code" | tr '[:upper:]' '[:lower:]')
zone=$(hook_zone_for_path "$cwd")
B='(^|[;&|(`[:space:]]|\$\()'                          # command position, incl. $( and `
FLAGS='([^;&|]*[[:space:]])?'                          # anything before the subcommand's args

# ---------------------------------------------------------------- 1. gh auth
if printf '%s' "$code" | grep -Eq "${B}gh[[:space:]]+auth[[:space:]]+(login|switch|logout|refresh|setup-git|token)([[:space:];&|)>\`]|$)"; then
  deny "Blocked: gh auth login/switch/logout/refresh/setup-git/token are off limits — gh identity follows the tree via GH_CONFIG_DIR (set for you in every shell). Outside ~/<zone> trees gh is logged out by design."
fi
if printf '%s' "$code" | grep -Eq "${B}gh[[:space:]]+auth[[:space:]]+status${FLAGS}(-t|--show-token)([[:space:];&|)>\`]|$)"; then
  deny "Blocked: gh auth status --show-token prints the live OAuth token. Use plain gh auth status."
fi

# ---------------------------------------------------------------- 2. identity-config writes
KEYS='(user\.(name|email|signingkey)|include\.path|includeif\.[^[:space:]=]+|credential\.[^[:space:]=]+|core\.sshcommand|commit\.gpgsign|gpg\.format|gpg\.ssh\.[^[:space:]=]+)'
GITCFG="${B}git[[:space:]]+${GIT_OPTS_RE}config[[:space:]]+"
# value after the key (a token not starting with '-'), or an explicit write flag
if printf '%s' "$lower" | grep -Eq "${GITCFG}${FLAGS}${KEYS}[[:space:]]+[^-[:space:];&|][^;&|]*" \
   || printf '%s' "$lower" | grep -Eq "${GITCFG}${FLAGS}(--unset(-all)?|--add|--replace-all)[[:space:]]+${FLAGS}${KEYS}([[:space:];&|)>\`]|$)" \
   || printf '%s' "$lower" | grep -Eq "${GITCFG}${FLAGS}(--edit|-e)([[:space:];&|)>\`]|$)"; then
  deny "Blocked: writing git identity config (user.*, include*, credential.*, core.sshCommand, commit.gpgsign, gpg.*) is not allowed — identity is resolved by includeIf from the repo's location. If a commit fails with 'Author identity unknown', the repo is outside the identity trees: move it, do not set user.email."
fi
if printf '%s' "$lower" | grep -Eq "${B}git[[:space:]]+${FLAGS}-c[[:space:]]*${KEYS}="; then
  deny "Blocked: git -c <identity key>=… overrides the tree's identity for this command. Not allowed."
fi
if printf '%s' "$lower" | grep -Eq "${B}git[[:space:]]+${FLAGS}commit${FLAGS}--author([[:space:]=]|$)"; then
  deny "Blocked: git commit --author overrides the tree's identity. Not allowed."
fi
if printf '%s' "$code" | grep -Eq '(^|[;&|(`[:space:]])(export[[:space:]]+)?GIT_(AUTHOR|COMMITTER)_(NAME|EMAIL)='; then
  deny "Blocked: GIT_AUTHOR_*/GIT_COMMITTER_* overrides the tree's identity. Not allowed."
fi
if printf '%s' "$code" | grep -Eq '(^|[;&|(`[:space:]])(export[[:space:]]+)?(GH_TOKEN|GH_ENTERPRISE_TOKEN|GITHUB_TOKEN)='; then
  deny "Blocked: GH_TOKEN/GITHUB_TOKEN would authenticate gh/git as whatever that token is — identity must come from the tree's GH_CONFIG_DIR."
fi
if printf '%s' "$view" | grep -Eq "${B}git[[:space:]]+${FLAGS}remote[[:space:]]+(set-url|add)[[:space:]]+[^;&|]*https://github\.com"; then
  deny "Blocked: an HTTPS github.com remote would use keychain credentials (a different identity). Keep origin on SSH (git@github.com:…)."
fi
if printf '%s' "$view" | grep -Eq '(^|[;&|(`[:space:]])(export[[:space:]]+)?GH_CONFIG_DIR='; then
  val=$(printf '%s' "$view" | grep -oE 'GH_CONFIG_DIR=("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:];&|]*)' | head -1 | sed -E 's/^GH_CONFIG_DIR=//')
  val=${val#\"}; val=${val%\"}; val=${val#\'}; val=${val%\'}
  case "$val" in '$HOME/'*) val="${HOME:-}/${val#\$HOME/}" ;; '${HOME}/'*) val="${HOME:-}/${val#\$\{HOME\}/}" ;; esac
  val=$(hook_realpath_or_raw "$val")
  mine=""
  [ "$zone" != unknown ] && mine=$(hook_realpath_or_raw "$(hook_zone_var "$zone" GH_CONFIG_DIR)")
  if [ -z "$mine" ] || [ "$val" != "$mine" ]; then
    deny "Blocked: GH_CONFIG_DIR may only point at this tree's gh config dir${mine:+ ($mine)} — it is already exported for you; do not override it."
  fi
fi

# ---------------------------------------------------------------- 3. other zones' identity files
for z in $(hook_zones); do
  [ "$zone" != unknown ] && [ "$z" = "$zone" ] && continue
  for key in GITCONFIG GH_CONFIG_DIR SSH_KEY; do
    f=$(hook_expand_tilde "$(hook_zone_var "$z" "$key")")
    [ -n "$f" ] || continue
    if hook_text_mentions_path "$view" "$f" || { [ "$key" = SSH_KEY ] && hook_text_mentions_path "$view" "$f.pub"; }; then
      if [ "$zone" = unknown ]; then
        deny "Blocked: $f belongs to the '$z' identity and this directory is outside every identity tree. Work inside a tree, or ask the user."
      else
        deny "Blocked: $f belongs to the '$z' identity; this tree is '$zone'. Do not read, copy or use another identity's config or keys."
      fi
    fi
  done
  root=$(hook_expand_tilde "$(hook_zone_var "$z" ROOT)")
  if [ -n "$root" ] && printf '%s' "$code" | grep -Eq "${B}direnv[[:space:]]+exec[[:space:]]" && hook_text_mentions_path "$view" "$root"; then
    deny "Blocked: direnv exec $root would run under the '$z' identity${zone:+; this tree is '$zone'}. GH_CONFIG_DIR for the current tree is already set."
  fi
done

printf 'decision\tallow\n'
exit 0
