#!/usr/bin/env bash
# core/secrets-shell.sh — the shell-side twin of secrets-read: a command whose
# arguments name a credential path (config/secret-paths.txt) is denied; a bare
# existing .env file is `ask` (one click for legitimate local dev); the keychain
# readers (`security find-*-password … -w|-g`, `security dump-keychain`) and
# sudo/doas/pkexec at a command position are denied; a shell whose cwd (or
# `cd` target) is inside a protected directory is denied outright.
# Path-looking tokens are taken from the command with quotes and backslashes
# normalised the way the shell would, heredoc BODIES included (a heredoc fed to
# bash or an interpreter is as good as a command), option-glued paths split
# off (`-d@~/.netrc`), globs expanded (`~/.s*/id_rsa`) and one level of braces
# expanded — then all of them are decided by ONE call to core/secrets-read.sh
# (batch mode), so the two guards can never disagree about a path.
# Claude Code's Read(...) deny rules already cover cat/head of denied paths from
# Bash; this core adds the keychain, sudo, exfiltration-by-argument and glob
# cases, and gives Cursor a shell guard at all. One exemption: a GH_CONFIG_DIR
# assignment whose value is THIS tree's gh config dir (what Cursor's
# identity-rewrite prepends) is not a path token — the dir itself stays denied.
# Not a sandbox: variable indirection and command substitution that build a
# path are out of scope.
# Input: HOOK_COMMAND, HOOK_CWD. Output: core protocol (docs/CONTRACT.md).
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/hooklib.sh"

cmd="${HOOK_COMMAND:-}"; cwd="${HOOK_CWD:-$PWD}"
[ -n "$cmd" ] || { printf 'decision\tallow\n'; exit 0; }

deny() { printf 'decision\tdeny\nreason\t%s\n' "$1"; exit 0; }
ask()  { printf 'decision\task\nreason\t%s\n' "$1"; exit 0; }

codehd=$(hook_code_only_hd "$cmd")      # quotes emptied, heredoc bodies kept
viewhd=$(hook_code_view_hd "$cmd")      # quotes kept, heredoc bodies kept
CMDPOS='(^|[;&|(`{]|&&|\|\||then|else|do)[[:space:]]*'
WRAP='(([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|(env|command|nice|time|exec|nohup|xargs)([[:space:]]+(-[^[:space:]]+|[0-9]+|[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*))*)[[:space:]]+)*'
if printf '%s' "$codehd" | grep -Eq "${CMDPOS}${WRAP}(\\\\|/usr/bin/|/bin/)?(sudo|doas|pkexec)([[:space:]]|$)"; then
  deny "Blocked: sudo is not available to the agent. Say what needs elevated rights and let the user run it."
fi
if printf '%s' "$codehd" | grep -Eq '(^|[;&|(`[:space:]]|\$\()(/usr/bin/)?security([[:space:]]+-[ilpqv]+([[:space:]]+[^[:space:]-][^[:space:]]*)?)*[[:space:]]+(find-(generic|internet)-password([[:space:]][^;&|]*)?[[:space:]]-[A-Za-z]*[wg][A-Za-z]*([[:space:];&|)>`]|$)|dump-keychain)'; then
  deny "Blocked: reading passwords/tokens out of the keychain (security … -w/-g, dump-keychain) is not allowed."
fi

SECRETS_READ="$AGENT_HOOKS_ROOT/core/secrets-read.sh"
[ -f "$SECRETS_READ" ] || { printf 'decision\tallow\n'; exit 0; }

# The directory the command runs in (cwd, or the `cd`/-C target).
eff=$(hook_target_dir "$cmd" "$cwd")
expand_home() {
  local p="${1-}"
  case "$p" in
    '$HOME'|'${HOME}') p="${HOME:-}" ;;
    '$HOME/'*) p="${HOME:-}/${p#\$HOME/}" ;;
    '${HOME}/'*) p="${HOME:-}/${p#\$\{HOME\}/}" ;;
    *) p=$(hook_expand_tilde "$p") ;;
  esac
  printf '%s' "$p"
}
# One level of {a,b} expansion.
expand_braces() {
  local t="$1" pre inner post alt
  case "$t" in *\{*,*\}*) ;; *) printf '%s\n' "$t"; return 0 ;; esac
  pre="${t%%\{*}"; inner="${t#*\{}"; post="${inner#*\}}"; inner="${inner%%\}*}"
  printf '%s\n' "$inner" | tr ',' '\n' | while IFS= read -r alt; do printf '%s\n' "$pre$alt$post"; done
}
# Glob expansion (no eval; compgen handles * ? [ ]), capped; the literal
# pattern stays in the list too, so `~/.ssh/*` is caught even when it matches nothing.
expand_glob() {
  local t="$1" p suffix="" m
  case "$t" in *[*?[]*) ;; *) printf '%s\n' "$t"; return 0 ;; esac
  printf '%s\n' "$t"
  # Walk up until a prefix expands (the leaf may not exist: ~/.s*/id_x must
  # still resolve ~/.s* → ~/.ssh), then re-attach the remainder.
  p="$t"
  while :; do
    # (no `--`: compgen -G takes the pattern as the option's argument)
    m=$( cd "$eff" 2>/dev/null || cd / ; compgen -G "$p" 2>/dev/null | head -50 ) || m=""
    [ -n "$m" ] && break
    case "$p" in */*) suffix="/$(basename "$p")$suffix"; p=$(dirname "$p") ;; *) return 0 ;; esac
    case "$p" in *[*?[]*) ;; *) return 0 ;; esac
  done
  printf '%s\n' "$m" | while IFS= read -r m; do [ -n "$m" ] && printf '%s%s\n' "$m" "$suffix"; done
}
# Cursor's identity-rewrite prepends `export GH_CONFIG_DIR=<this tree's gh
# config dir>; ` to every gh command, and that dir lives under ~/.config/gh*, a
# protected directory. Assigning THIS zone's dir to GH_CONFIG_DIR is identity
# plumbing, not a read: blank that value (and only that value) before path
# tokens are taken. The same directory anywhere else in the command is still a
# token and still denied; any other dir stays a match here, and the identity
# guard denies GH_CONFIG_DIR pointing anywhere but this zone's dir.
zone=$(hook_zone_for_path "$cwd"); mine=""
[ "$zone" != unknown ] && mine=$(hook_realpath_or_raw "$(hook_expand_tilde "$(hook_zone_var "$zone" GH_CONFIG_DIR)")")
if [ -n "$mine" ]; then
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    v="${a#GH_CONFIG_DIR=}"; v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}
    v=$(printf '%s' "$v" | sed -E 's/\\(.)/\1/g')    # printf %q escapes
    v=$(expand_home "$v")
    case "$v" in /*) ;; *) v="$cwd/$v" ;; esac
    [ "$(hook_realpath_or_raw "$v")" = "$mine" ] && viewhd="${viewhd//"$a"/GH_CONFIG_DIR=}"
  done <<EOA
$(printf '%s' "$viewhd" | grep -oE 'GH_CONFIG_DIR=("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:];&|]*)' | sort -u)
EOA
fi
paths="$cwd
$eff"
tokens=$(printf '%s' "$viewhd" \
  | tr ' \t;&|()<>=@' '\n' \
  | sed -E -e 's/["'"'"']//g' -e 's/\\(.)/\1/g' -e 's/^--?[A-Za-z0-9-]*@//; s/^-[A-Za-z]([~/$.].*)$/\1/' \
  | grep -E '/|^~|^\$HOME|^\.' \
  | grep -Ev '^(https?|ssh|git|ftp)://|^git@|^-' \
  | sort -u)
# Collect everything into one batch.
all=$(
  printf '%s\n' "$paths"
  while IFS= read -r tok; do
    [ -n "$tok" ] || continue
    tok=$(expand_home "$tok")
    expand_braces "$tok" | while IFS= read -r b; do expand_glob "$b"; done
  done <<EOT
$tokens
EOT
)
res=$(HOOK_FILE_PATHS="$all" HOOK_CWD="$eff" bash "$SECRETS_READ" 2>/dev/null) || res=""

verdict=allow; deny_msg=""; ask_msg=""
while IFS=$'\t' read -r p d e x; do
  [ -n "$p" ] || continue
  [ "$d" = deny ] || continue
  if [ "$p" = "$cwd" ] || [ "$p" = "$eff" ]; then
    verdict=deny; deny_msg="Blocked: the shell would run inside a credential directory ($p matches $e). Change directory first."; break
  fi
  case "$e" in
    '**/.env'*)
      # A .env that does not exist cannot be read (cp .env.example .env, .gitignore edits) → allow.
      if [ "$x" = 1 ] && [ "$verdict" != deny ]; then
        verdict=ask; ask_msg="[secrets-guard] $p is an environment file (matches $e). Confirm if this local .env is meant to be read; never paste its contents into a commit, PR, or chat."
      fi ;;
    *)
      verdict=deny; deny_msg="Blocked: $p is a credential path (matches $e in agent-hooks/config/secret-paths.txt). The agent must not read, copy, or send it."; break ;;
  esac
done <<EOR
$res
EOR
case "$verdict" in
  deny) deny "$deny_msg" ;;
  ask)  ask "$ask_msg" ;;
esac
printf 'decision\tallow\n'
exit 0
