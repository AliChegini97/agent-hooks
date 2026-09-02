#!/usr/bin/env bash
# core/identity.sh — keep an agent on the git/gh identity of the tree it is in.
# Policy is active only when ~/.config/agent-identity.env exists (D1: the split
# is machine configuration). For the zone of HOOK_CWD it denies:
#   1. gh auth login|switch|logout|refresh|setup-git|token, gh auth status
#      --show-token/-t, gh config get oauth_token, gh config set git_protocol
#      https (also inside $( ), backticks and one-level sh -c / eval / ssh bodies);
#   2. persistent identity-config WRITES — git config [scope] <identity key>
#      <value>, --unset/--add/--replace-all, git ≥2.46 set/unset/edit,
#      --remove-section/--rename-section on identity sections, git -c <identity
#      key>=…, git commit --author, git filter-branch/filter-repo authorship
#      rewrites, GIT_AUTHOR_*/GIT_COMMITTER_*, GIT_SSH*/GIT_CONFIG_* env twins,
#      GH_TOKEN/GITHUB_TOKEN, GH_CONFIG_DIR pointing anywhere but this zone's
#      dir, and github.com HTTPS remotes/push URLs. Identity keys: user.*
#      (incl. useConfigOnly, the fail-closed switch), author.*, committer.*,
#      include*, credential.*, core.sshCommand, commit.gpgsign, gpg.*,
#      remote.*.url, url.*.insteadOf. Read forms stay allowed;
#   3. the OTHER zones' identity files (gitconfig fragment, gh config dir, SSH
#      key and .pub), `direnv exec` / `source …/.envrc` into another tree, and
#      running gh with a target directory in another tree (`cd <B> && gh …`);
#      outside every zone, ALL zones' identity files and any direnv exec /
#      GH_CONFIG_DIR= are denied.
# Everything else allows. A guardrail against a well-meaning agent "fixing" the
# fail-closed identity — not a sandbox: variable/alias indirection and deeper
# nesting are out of scope by design.
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }
hook_identity_available || { printf 'decision\tallow\n'; exit 0; }

deny() { printf 'decision\tdeny\nreason\t%s\n' "$1"; exit 0; }

zone=$(hook_zone_for_path "$cwd")
B='(^|[;&|(`[:space:]]|\$\()'                          # command position, incl. $( and `
BIN='([^[:space:];&|]*/)?'                             # optional path prefix on the binary
FLAGS='([^;&|]*[[:space:]])?'                          # anything before the subcommand's args
END='([[:space:];&|)>`]|$)'
KEYS='(user\.(name|email|signingkey|useconfigonly)|(author|committer)\.(name|email)|include\.path|includeif\.[^[:space:]=]+|credential\.[^[:space:]=]+|core\.sshcommand|commit\.gpgsign|gpg\.format|gpg\.ssh\.[^[:space:]=]+|remote\.[^[:space:]=]+\.(url|pushurl)|url\.[^[:space:]=]*insteadof)'
SECTIONS='(user|author|committer|include|includeif[^[:space:]]*|credential[^[:space:]]*|gpg|url[^[:space:]]*|remote[^[:space:]]*)'
# a config VALUE may not be a redirection (`user.email 2>/dev/null` is a read)
VAL='[[:space:]]+(--[[:space:]]+)?([^-[:space:];&|<>0-9]|[0-9]+[^[:space:];&|<>0-9])[^;&|<>]*'
HT='https?://([^/[:space:]@"'"'"']*@)?(www\.)?github\.com'
# an env assignment at command-prefix position (not `grep GH_TOKEN= .env`)
ENVP='(^|[;&|(`])[[:space:]]*(export[[:space:]]+|declare[[:space:]]+-x[[:space:]]+|typeset[[:space:]]+|env[[:space:]]+(-i[[:space:]]+)?)?([A-Za-z_][A-Za-z0-9_]*=("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:]]*)[[:space:]]+)*'

# Unquote only key-shaped quoted tokens ("user.email=x y", 'includeIf.gitdir:…')
# so the shape tests see them; ordinary quoted text (commit messages) stays opaque.
unquote_keys() {
  printf '%s' "$1" | sed -E \
    -e 's/"([A-Za-z]+\.[^"[:space:]=]*(=[^"]*)?)"/\1/g' \
    -e "s/'([A-Za-z]+\.[^'[:space:]=]*(=[^']*)?)'/\1/g"
}

check_one() {   # $1 command text (the command itself, or a nested shell body)
  local c="$1" code view lower val mine tgt tz z key f root
  code=$(hook_code_only "$(unquote_keys "$c")")
  view=$(hook_code_view "$c")
  lower=$(printf '%s' "$code" | tr '[:upper:]' '[:lower:]')

  # ---------------------------------------------------------------- 1. gh auth / token
  if printf '%s' "$code" | grep -Eq "${B}${BIN}gh[[:space:]]+auth[[:space:]]+(login|switch|logout|refresh|setup-git|token)${END}"; then
    deny "Blocked: gh auth login/switch/logout/refresh/setup-git/token are off limits — gh identity follows the tree via GH_CONFIG_DIR (set for you in every shell). Outside the identity trees gh is logged out by design."
  fi
  if printf '%s' "$code" | grep -Eq "${B}${BIN}gh[[:space:]]+auth[[:space:]]+status${FLAGS}(-t|--show-token)${END}"; then
    deny "Blocked: gh auth status --show-token prints the live OAuth token. Use plain gh auth status."
  fi
  if printf '%s' "$code" | grep -Eq "${B}${BIN}gh[[:space:]]+config[[:space:]]+get${FLAGS}oauth_token${END}"; then
    deny "Blocked: gh config get oauth_token prints the live OAuth token."
  fi
  if printf '%s' "$lower" | grep -Eq "${B}${BIN}gh[[:space:]]+config[[:space:]]+set${FLAGS}git_protocol${FLAGS}https"; then
    deny "Blocked: switching gh to HTTPS git operations would route git through the token instead of the tree's SSH key."
  fi

  # ---------------------------------------------------------------- 2. identity-config writes
  local GITCFG="${B}${BIN}git[[:space:]]+${GIT_OPTS_RE}config[[:space:]]+"
  if printf '%s' "$lower" | grep -Eq "${GITCFG}${FLAGS}${KEYS}${VAL}" \
     || printf '%s' "$lower" | grep -Eq "${GITCFG}${FLAGS}(--unset(-all)?|--add|--replace-all|unset|set)[[:space:]]+${FLAGS}${KEYS}${END}" \
     || printf '%s' "$lower" | grep -Eq "${GITCFG}${FLAGS}(--edit|-e|edit)${END}" \
     || printf '%s' "$lower" | grep -Eq "${GITCFG}${FLAGS}(--remove-section|--rename-section)[[:space:]]+${SECTIONS}${END}"; then
    deny "Blocked: writing git identity config (user.*, author/committer.*, include*, credential.*, core.sshCommand, commit.gpgsign, gpg.*, remote urls) is not allowed — identity is resolved by includeIf from the repo's location. If a commit fails with 'Author identity unknown', the repo is outside the identity trees: move it, do not set user.email."
  fi
  if printf '%s' "$lower" | grep -Eq "${B}${BIN}git[[:space:]]+${FLAGS}-c[[:space:]]*${KEYS}="; then
    deny "Blocked: git -c <identity key>=… overrides the tree's identity for this command. Not allowed."
  fi
  if printf '%s' "$lower" | grep -Eq "${B}${BIN}git[[:space:]]+${FLAGS}commit${FLAGS}--author([[:space:]=]|$)"; then
    deny "Blocked: git commit --author overrides the tree's identity. Not allowed."
  fi
  if printf '%s' "$code" | grep -Eq "${B}${BIN}git[[:space:]]+${FLAGS}filter-branch" && printf '%s' "$view" | grep -Eq 'GIT_(AUTHOR|COMMITTER)_(NAME|EMAIL)'; then
    deny "Blocked: rewriting authorship with git filter-branch is not allowed."
  fi
  if printf '%s' "$code" | grep -Eq "${B}${BIN}git[[:space:]]+${FLAGS}filter-repo${FLAGS}--(mailmap|email-callback|name-callback|commit-callback)"; then
    deny "Blocked: rewriting authorship with git filter-repo is not allowed."
  fi
  if printf '%s' "$code" | grep -Eq "${ENVP}GIT_(AUTHOR|COMMITTER)_(NAME|EMAIL)="; then
    deny "Blocked: GIT_AUTHOR_*/GIT_COMMITTER_* overrides the tree's identity. Not allowed."
  fi
  if printf '%s' "$code" | grep -Eq "${ENVP}(GIT_SSH_COMMAND|GIT_SSH|GIT_CONFIG_GLOBAL|GIT_CONFIG_SYSTEM|GIT_CONFIG_COUNT|GIT_CONFIG_KEY_[0-9]+)="; then
    deny "Blocked: GIT_SSH*/GIT_CONFIG_* would swap the key or config the tree's identity relies on. Not allowed."
  fi
  if printf '%s' "$code" | grep -Eq "${ENVP}(GH_TOKEN|GH_ENTERPRISE_TOKEN|GITHUB_TOKEN)="; then
    deny "Blocked: GH_TOKEN/GITHUB_TOKEN would authenticate gh/git as whatever that token is — identity must come from the tree's GH_CONFIG_DIR."
  fi
  if printf '%s' "$view" | grep -Eiq "${B}${BIN}git[[:space:]]+${FLAGS}(remote[[:space:]]+(set-url|add)|push|fetch|pull)[[:space:]]+[^;&|]*${HT}"; then
    deny "Blocked: an HTTPS github.com remote or push URL would use keychain credentials (a different identity). Keep origin on SSH (git@github.com:…)."
  fi
  # Detect on the quote-emptied view (assignment text inside quotes is text);
  # read the value from the raw view.
  if printf '%s' "$code" | grep -Eq "${ENVP}GH_CONFIG_DIR="; then
    val=$(printf '%s' "$view" | grep -oE 'GH_CONFIG_DIR=("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:];&|]*)' | head -1 | sed -E 's/^GH_CONFIG_DIR=//')
    val=${val#\"}; val=${val%\"}; val=${val#\'}; val=${val%\'}
    case "$val" in '$HOME/'*) val="${HOME:-}/${val#\$HOME/}" ;; '${HOME}/'*) val="${HOME:-}/${val#\$\{HOME\}/}" ;; esac
    case "$val" in /*|'~'*|'') ;; *) val="$cwd/$val" ;; esac
    val=$(hook_realpath_or_raw "$val")
    mine=""
    [ "$zone" != unknown ] && mine=$(hook_realpath_or_raw "$(hook_zone_var "$zone" GH_CONFIG_DIR)")
    if [ -z "$mine" ] || [ "$val" != "$mine" ]; then
      deny "Blocked: GH_CONFIG_DIR may only point at this tree's gh config dir${mine:+ ($mine)} — it is already exported for you; do not override it."
    fi
  fi

  # ---------------------------------------------------------------- 3. other zones
  tgt=$(hook_target_dir "$c" "$cwd"); tz=$(hook_zone_for_path "$tgt")
  if [ "$tz" != unknown ] && [ "$tz" != "$zone" ] && hook_is_gh_subcommand "$c" '[a-z-]+'; then
    deny "Blocked: running gh in the '$tz' tree from a '$zone' session would use the '$zone' gh identity. Start a session in that tree instead."
  fi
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
    [ -n "$root" ] || continue
    if printf '%s' "$code" | grep -Eq "${B}direnv[[:space:]]+exec[[:space:]]" && hook_text_mentions_path "$view" "$root"; then
      deny "Blocked: direnv exec $root would run under the '$z' identity${zone:+; this tree is '$zone'}. GH_CONFIG_DIR for the current tree is already set."
    fi
    if printf '%s' "$code" | grep -Eq "${B}(source|\.)[[:space:]]" && hook_text_mentions_path "$view" "$root/.envrc"; then
      deny "Blocked: sourcing $root/.envrc would switch this shell to the '$z' identity."
    fi
  done
}

check_one "$cmd"
while IFS= read -r body; do
  [ -n "$body" ] || continue
  check_one "$body"
done <<EOF
$(hook_shell_bodies "$cmd")
EOF

printf 'decision\tallow\n'
exit 0
