#!/usr/bin/env bash
set -uo pipefail

# Claude Code PreToolUse Guard Hook
# Blocks:
#   1. Direct or bare git push to protected branches (main, master, production, release),
#      including git -C <dir> push, quoted branch names ("main"), or refspecs (HEAD:main).
#   2. Autonomous PR merges via `gh pr merge` or `gh api .../pulls/.../merge`.
#   3. Verification bypass flags (`--no-verify` or `git commit -n`) outside quoted message strings.
#   4. Common file or git mutations (including output redirects) by the `reviewer` subagent.
# The command is split into words with quotes honored, so quoted text is never read as a command,
# while `bash -c`, `eval`, wrappers (sudo, env, xargs...) and full paths to git are inspected.
# Not inspected: interpreter code (python -c), scripts, aliases, $(...) inside double quotes.
# Note: Real enforcement relies on GitHub branch protection rules; this hook prevents accidental agent tool calls.

RAW_INPUT="${1:-}"
if [[ -z "$RAW_INPUT" ]] && [[ ! -t 0 ]]; then
  RAW_INPUT="$(cat)"
fi

# Extract command string and optional agent_type from Claude Code PreToolUse JSON payload
COMMAND_STR="$RAW_INPUT"
AGENT_TYPE="${THE_PASS_AGENT:-}"
if command -v jq >/dev/null 2>&1 && printf '%s' "$RAW_INPUT" | grep -q '^[[:space:]]*{'; then
  EXTRACTED="$(printf '%s' "$RAW_INPUT" | jq -r '.tool_input.command // .command // empty' 2>/dev/null || true)"
  if [[ -n "$EXTRACTED" ]]; then
    COMMAND_STR="$EXTRACTED"
  fi
  EXTRACTED_AGENT="$(printf '%s' "$RAW_INPUT" | jq -r '.agent_type // .subagent_type // .tool_input.agent_type // empty' 2>/dev/null || true)"
  if [[ -n "$EXTRACTED_AGENT" ]]; then
    AGENT_TYPE="$EXTRACTED_AGENT"
  fi
elif printf '%s' "$RAW_INPUT" | grep -q '"command"'; then
  EXTRACTED="$(printf '%s' "$RAW_INPUT" | sed -nE 's/.*"command"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' | sed 's/\\"/"/g; s/\\\\/\\/g')"
    NL=$'\n'
    EXTRACTED="${EXTRACTED//\\n/$NL}"
  if [[ -n "$EXTRACTED" ]]; then
    COMMAND_STR="$EXTRACTED"
  fi
  EXTRACTED_AGENT="$(printf '%s' "$RAW_INPUT" | sed -nE 's/.*"(sub)?agent_type"[[:space:]]*:[[:space:]]*"([^"]*)".*/\2/p')"
  if [[ -n "$EXTRACTED_AGENT" ]]; then
    AGENT_TYPE="$EXTRACTED_AGENT"
  fi
fi

[[ -z "$COMMAND_STR" ]] && exit 0
LC_ALL=C

block() { echo "BLOCKED by safety hook: $1" >&2; exit 2; }
block_push() { block "$1 FIX: Push only to an explicit 'factory/<ticket-slug>' branch (e.g., 'git push -u origin factory/<ticket-slug>') and enable GitHub branch protection as the server-side lock."; }
block_reviewer() { block "Reviewer is read-only and cannot modify files or git state via Bash ($1). FIX: Report the finding in your review verdict for the implementer to fix."; }

is_reviewer() { [[ "$AGENT_TYPE" == "reviewer" || "$AGENT_TYPE" == *":reviewer" ]]; }

check_redirect() { # target of > or >>
  is_reviewer || return 0
  case "$1" in
    /dev/null|/dev/stdout|/dev/stderr) return 0 ;;
    *..*) ;;
    /tmp/*) [[ -n "${CLAUDE_PROJECT_DIR:-}" && "$1" == "$CLAUDE_PROJECT_DIR"/* ]] || return 0 ;;
  esac
  block_reviewer "redirect to '$1'"
}

check_push() { # arguments after `git push`
  local a dest remote="" refs=0
  while [[ $# -gt 0 ]]; do
    a="$1"; shift
    case "$a" in
      --all|--mirror|--branches|--tags|--follow-tags) block_push "'git push $a' pushes more than the named factory branch." ;;
      -o|--push-option|--receive-pack|--exec|--repo) [[ $# -gt 0 ]] && shift ;;
      -*) ;;
      *)
        if [[ -z "$remote" ]]; then remote="$a"; continue; fi
        refs=$((refs + 1))
        dest="${a#+}"; dest="${dest##*:}"; dest="${dest#refs/heads/}"
        [[ "$dest" == factory/?* ]] || block_push "Push target '$a' is not a factory/* branch."
        ;;
    esac
  done
  [[ $refs -gt 0 ]] || block_push "Bare git push detected."
}

check_commit() { # arguments after `git commit`
  local a flags
  while [[ $# -gt 0 ]]; do
    a="$1"; shift
    case "$a" in
      --) return 0 ;;
      --*) ;;
      -?*)
        flags="${a#-}"
        while [[ -n "$flags" ]]; do
          case "${flags:0:1}" in
            n) block "Bypassing commit hooks with 'git commit -n' is forbidden. FIX: Run 'git commit' without '-n' and fix any pre-commit failure." ;;
            m|F|C|c|t) [[ ${#flags} -eq 1 && $# -gt 0 ]] && shift; break ;;
            S|u) break ;;
          esac
          flags="${flags:1}"
        done
        ;;
    esac
  done
}

check_reviewer_git() { # subcommand and its arguments
  local sub="$1" a positional=0 listing=0
  shift
  case "$sub" in
    add|commit|push|pull|reset|checkout|switch|restore|clean|rm|mv|apply|am|cherry-pick|revert|rebase|merge|update-ref|init)
      block_reviewer "git $sub" ;;
    stash) [[ "${1:-}" == "list" || "${1:-}" == "show" ]] || block_reviewer "git stash" ;;
    worktree) [[ "${1:-}" == "list" ]] || block_reviewer "git worktree ${1:-}" ;;
    remote) case "${1:-}" in add|remove|rm|rename|set-*|prune) block_reviewer "git remote $1" ;; esac ;;
    config)
      for a in "$@"; do
        case "$a" in
          set|unset|--unset*|--add|--replace-all|--rename-section|--remove-section|-e|--edit) block_reviewer "git config $a" ;;
          get|list|--get*|--list|-l) listing=1 ;;
          -*) ;;
          *) positional=$((positional + 1)) ;;
        esac
      done
      [[ $listing -eq 1 || $positional -lt 2 ]] || block_reviewer "git config write" ;;
    branch|tag)
      for a in "$@"; do
        case "$a" in
          --delete|--move|--copy|--force|--annotate|--sign|--set-upstream-to*|--unset-upstream|--edit-description) block_reviewer "git $sub $a" ;;
          --list|--contains*|--no-contains*|--merged*|--no-merged*|--points-at*|--verify) listing=1 ;;
          --*) ;;
          -*)
            # -a lists all branches but creates an annotated tag
            if [[ "$sub" == "branch" && "$a" == -*[dDmMcCfu]* ]] || [[ "$sub" == "tag" && "$a" == -*[dasfumF]* ]]; then
              block_reviewer "git $sub $a"
            fi
            [[ "$a" == -*[lv]* ]] && listing=1 ;;
          *) positional=$((positional + 1)) ;;
        esac
      done
      [[ $listing -eq 1 || $positional -eq 0 ]] || block_reviewer "git $sub create" ;;
  esac
}

check_git() { # arguments after `git`
  local a sub
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -c)
        case "${2:-}" in [Cc]ore.[Hh]ooks[Pp]ath=*) block "Overriding core.hooksPath skips commit checks. FIX: Run git without it." ;; esac
        shift; [[ $# -gt 0 ]] && shift ;;
      -C|--git-dir|--work-tree|--namespace) shift; [[ $# -gt 0 ]] && shift ;;
      -*) shift ;;
      *) break ;;
    esac
  done
  [[ $# -gt 0 ]] || return 0
  sub="$1"; shift
  local skip=0
  for a in "$@"; do
    if [[ $skip -eq 1 ]]; then skip=0; continue; fi
    case "$a" in
      -m|--message) skip=1 ;;
      --no-verify) block "Bypassing verification hooks with --no-verify is forbidden. FIX: Run the full verification check and fix the underlying failure." ;;
    esac
  done
  is_reviewer && check_reviewer_git "$sub" "$@"
  case "$sub" in
    push) check_push "$@" ;;
    commit) check_commit "$@" ;;
  esac
}

check_gh() { # arguments after `gh`
  local a words=()
  while [[ $# -gt 0 ]]; do
    a="$1"; shift
    case "$a" in
      -R|--repo) [[ $# -gt 0 ]] && shift ;;
      -*) ;;
      *) words[${#words[@]}]="$a" ;;
    esac
    if [[ "${words[0]:-}" == "api" ]] && [[ "$a" =~ pulls/[^/]+/merge || "$a" == *mergePullRequest* || "$a" == *enablePullRequestAutoMerge* ]]; then
      block "Merging a PR through gh api is forbidden. FIX: Leave the PR for a person to merge."
    fi
  done
  if [[ "${words[0]:-}" == "pr" && "${words[1]:-}" == "merge" ]]; then
    block "Autonomous PR merges are forbidden. FIX: Leave the PR for a person to merge."
  fi
}

check_command() { # words of one simple command
  local name a
  # Skip assignments, shell keywords and wrappers to reach the real program.
  while [[ $# -gt 0 ]]; do
    name="${1##*/}"
    case "$name" in
      [A-Za-z_]*=*|if|then|elif|else|while|until|do|'!'|'{') shift ;;
      sudo|env|command|builtin|exec|nohup|time|nice|ionice|stdbuf|setsid|timeout|xargs)
        shift
        while [[ $# -gt 0 ]]; do
          case "$1" in
            -u|-g|-n|-I|-L|-P|-s|-k|-C)
              if [[ "$name" == "env" || "$name" == "sudo" || "$name" == "xargs" || "$name" == "nice" || "$name" == "timeout" ]]; then shift; fi
              [[ $# -gt 0 ]] && shift ;;
            -*|[0-9]*|[A-Za-z_]*=*) shift ;;
            *) break ;;
          esac
        done ;;
      *) break ;;
    esac
  done
  [[ $# -gt 0 ]] || return 0
  name="${1##*/}"; shift
  case "$name" in
    git) check_git "$@"; return 0 ;;
    gh) check_gh "$@"; return 0 ;;
    eval) scan "$*"; return 0 ;;
    bash|sh|zsh|dash|ksh)
      while [[ $# -gt 0 ]]; do
        a="$1"; shift
        case "$a" in
          --*) ;;
          -*c*) [[ $# -gt 0 ]] && scan "$1"; return 0 ;;
          -*) ;;
          *) return 0 ;;
        esac
      done
      return 0 ;;
  esac
  is_reviewer || return 0
  case "$name" in
    rm|rmdir|mv|cp|tee|chmod|chown|touch|ln|truncate|dd|install|rsync|patch) block_reviewer "$name" ;;
    sed) for a in "$@"; do case "$a" in --in-place*|-i*|-[nrEsz]*i*) block_reviewer "sed -i" ;; esac; done ;;
    perl) for a in "$@"; do case "$a" in -i*|-[pnlw0]*i*) block_reviewer "perl -i" ;; esac; done ;;
    find)
      while [[ $# -gt 0 ]]; do
        a="$1"; shift
        case "$a" in
          -delete) block_reviewer "find -delete" ;;
          -exec|-execdir|-ok) check_command "$@" ;;
        esac
      done ;;
  esac
}

# Split a command line into simple commands and words, honoring quotes, comments,
# redirects and here-documents, then check each simple command.
scan() {
  local s="$1" i=0 n c d word="" has=0 redir="" line delim pending=""
  local words=()
  n=${#s}

  end_word() {
    [[ $has -eq 1 ]] || return 0
    case "$redir" in
      out) check_redirect "$word" ;;
      in) ;;
      here) pending="$word" ;;
      *) words[${#words[@]}]="$word" ;;
    esac
    redir=""; word=""; has=0
  }
  end_command() {
    end_word
    if [[ ${#words[@]} -gt 0 ]]; then check_command "${words[@]}"; fi
    words=(); redir=""
  }

  while (( i < n )); do
    c="${s:i:1}"
    case "$c" in
      "'")
        has=1; i=$((i + 1))
        while (( i < n )) && [[ "${s:i:1}" != "'" ]]; do word+="${s:i:1}"; i=$((i + 1)); done ;;
      '"')
        has=1; i=$((i + 1))
        while (( i < n )) && [[ "${s:i:1}" != '"' ]]; do
          if [[ "${s:i:1}" == "\\" ]]; then
            d="${s:i+1:1}"
            case "$d" in '"'|"\\"|'$'|'`') i=$((i + 1)) ;; esac
          fi
          word+="${s:i:1}"; i=$((i + 1))
        done ;;
      "\\")
        i=$((i + 1))
        if [[ "${s:i:1}" != $'\n' ]]; then word+="${s:i:1}"; has=1; fi ;;
      ' '|$'\t') end_word ;;
      '#')
        if [[ $has -eq 1 ]]; then word+="$c"
        else
          while (( i + 1 < n )) && [[ "${s:i+1:1}" != $'\n' ]]; do i=$((i + 1)); done
        fi ;;
      $'\n')
        end_word
        if [[ -n "$pending" ]]; then
          # Here-document body is data, unless it is being fed to a shell.
          case " ${words[*]:-} " in
            *" bash "*|*" sh "*|*" zsh "*) pending="" ;;
          esac
        fi
        end_command
        if [[ -n "$pending" ]]; then
          delim="$pending"; pending=""
          while (( i + 1 < n )); do
            line="${s:i+1}"; line="${line%%$'\n'*}"
            i=$((i + ${#line} + 1))
            [[ "${line#"${line%%[!$'\t']*}"}" == "$delim" ]] && break
          done
        fi ;;
      ';'|'|'|'('|')'|'`') end_command ;;
      '&')
        if [[ "${s:i+1:1}" == ">" ]]; then end_word; else end_command; fi ;;
      '>'|'<')
        if [[ $has -eq 1 && "$word" =~ ^[0-9]+$ ]]; then word=""; has=0; else end_word; fi
        if [[ "$c" == "<" ]]; then
          if [[ "${s:i+1:2}" == "<<" ]]; then redir="in"; i=$((i + 2))
          elif [[ "${s:i+1:1}" == "<" ]]; then redir="here"; i=$((i + 1)); [[ "${s:i+1:1}" == "-" ]] && i=$((i + 1))
          else redir="in"; fi
        else
          redir="out"
          [[ "${s:i+1:1}" == ">" || "${s:i+1:1}" == "|" ]] && i=$((i + 1))
          if [[ "${s:i+1:1}" == "&" ]]; then
            i=$((i + 1))
            [[ "${s:i+1:1}" =~ [0-9-] ]] && redir="in"
          fi
        fi ;;
      *) word+="$c"; has=1 ;;
    esac
    i=$((i + 1))
  done
  end_command
}

scan "$COMMAND_STR"
exit 0
