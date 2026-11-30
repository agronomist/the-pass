#!/usr/bin/env bash
set -euo pipefail

# Claude Code PreToolUse hook: catches common accidents. It is NOT a security boundary and
# is easy to get around (bash -c, scripts, aliases). GitHub branch protection is the lock.
# Blocks: pushes to main/master/production/release or without a named branch, force pushes
# outside factory/*, PR merges, and skipped commit checks.

block() { echo "BLOCKED by safety hook: $1" >&2; exit 2; }

input="${1:-}"
if [[ -z "$input" && ! -t 0 ]]; then input="$(cat)"; fi
cmd="$input"
if [[ "$input" =~ ^[[:space:]]*\{ ]]; then
  if command -v jq >/dev/null 2>&1; then
    cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // .command // empty' 2>/dev/null || true)"
  else
    cmd="$(printf '%s' "$input" | sed -nE 's/.*"command"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' | sed 's/\\"/"/g')"
  fi
fi

# Drop message text (even multi-line) so mentioning a forbidden command is allowed,
# split into one command per line, then remove the remaining quotes.
commands="$(printf '%s' "$cmd" | tr '\n' '\001' |
  sed -E "s/(-[a-zA-Z]*m|--message|--title|--body|--notes)(=| +)(\"([^\"\\\\]|\\\\.)*\"|'[^']*')/\1\2MSG/g" |
  tr '\001;|&' '\n\n\n\n' | sed -E 's/[0-9]*>+.*$//' | tr -d "\"'")"

git_re='(^|[[:space:]/])git([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|-[^[:space:]]+))*[[:space:]]+'
protected_re='(^|[[:space:]:+]|refs/heads/)(main|master|production|release)([[:space:]]|$)'
force_re='(^|[[:space:]])(--force[^[:space:]]*|-[a-zA-Z]*f[a-zA-Z]*|\+[^[:space:]]+)([[:space:]]|$)'

while IFS= read -r line; do
  if [[ "$line" =~ ${git_re}push([[:space:]]|$) ]]; then
    args="${line#*push}"
    [[ "$args" =~ $protected_re ]] && block "Push to a protected branch. FIX: Push a factory/<ticket> branch."
    [[ "$args" =~ (^|[[:space:]])--(all|mirror)([[:space:]]|$) ]] && block "Push of all branches. FIX: Name one factory/<ticket> branch."
    read -r -a words <<<"$args"
    targets=()
    for word in ${words[@]+"${words[@]}"}; do
      [[ "$word" == -* ]] || targets+=("$word")
    done
    # targets[0] is the remote; the rest are branches
    [[ ${#targets[@]} -ge 2 && " ${targets[*]} " != *" HEAD "* ]] ||
      block "Push without a named branch. FIX: git push -u origin factory/<ticket>"
    if [[ "$args" =~ $force_re ]]; then
      for ref in "${targets[@]:1}"; do
        ref="${ref#+}"; ref="${ref##*:}"; ref="${ref#refs/heads/}"
        [[ "$ref" == factory/* ]] || block "Force push outside factory/*."
      done
    fi
  fi
  if [[ "$line" =~ ${git_re}[a-z-]+.*[[:space:]]--no-verify([[:space:]]|$) ]] ||
     [[ "$line" =~ ${git_re}commit([[:space:]].*)?[[:space:]]-[a-zA-Z]*n[a-zA-Z]*([[:space:]]|$) ]]; then
    block "Skipping commit checks. FIX: Run the checks and fix the failure."
  fi
  if [[ "$line" =~ (^|[[:space:]/])gh[[:space:]].*(pr[[:space:]]+merge([[:space:]]|$)|pulls/[^/[:space:]]+/merge) ]]; then
    block "PR merge. FIX: Leave the PR for a person to merge."
  fi
done <<<"$commands"
exit 0
