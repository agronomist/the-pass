#!/usr/bin/env bash
set -uo pipefail

# Claude Code PreToolUse Guard Hook
# Blocks:
#   1. Direct or bare git push to protected branches (main, master, production, release),
#      including git -C <dir> push, quoted branch names ("main"), or refspecs (HEAD:main).
#   2. Autonomous PR merges via `gh pr merge` or `gh api .../pulls/.../merge`.
#   3. Verification bypass flags (`--no-verify` or `git commit -n`) outside quoted message strings.
#   4. Common file or git mutations (including output redirects) by the `reviewer` subagent.
# The command is split into words with quotes honored. Also inspected: $(...) and backticks,
# `bash -c`, `eval`, ssh and other wrappers, git and shell aliases, script files being run,
# and inline interpreter code (by text match).
# Not inspected: values built at run time (variables, encoded strings), scripts created and run
# in the same command, shell aliases from the user's profile, and compiled programs.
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
HOOK_CWD=""
if command -v jq >/dev/null 2>&1; then
  HOOK_CWD="$(printf '%s' "$RAW_INPUT" | jq -r '.cwd // empty' 2>/dev/null || true)"
else
  HOOK_CWD="$(printf '%s' "$RAW_INPUT" | sed -nE 's/.*"cwd"[[:space:]]*:[[:space:]]*"([^"\\]*)".*/\1/p')"
fi
[[ -d "$HOOK_CWD" ]] || HOOK_CWD="$PWD"
LC_ALL=C
DEPTH=0      # nesting of commands inside commands
IN_SCRIPT=0  # 1 while reading a script file: only unambiguous violations block
MAX_DEPTH=6
MAX_SCRIPT_BYTES=32768

block() { echo "BLOCKED by safety hook: $1" >&2; exit 2; }
block_push() { block "$1 FIX: Push only to an explicit 'factory/<ticket-slug>' branch (e.g., 'git push -u origin factory/<ticket-slug>') and enable GitHub branch protection as the server-side lock."; }
block_reviewer() { block "Reviewer is read-only and cannot modify files or git state via Bash ($1). FIX: Report the finding in your review verdict for the implementer to fix."; }

is_reviewer() { [[ $IN_SCRIPT -eq 0 ]] && [[ "$AGENT_TYPE" == "reviewer" || "$AGENT_TYPE" == *":reviewer" ]]; }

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
      --tags|--follow-tags) [[ $IN_SCRIPT -eq 1 ]] || block_push "'git push $a' pushes more than the named factory branch." ;;
      --all|--mirror|--branches) block_push "'git push $a' pushes more than the named factory branch." ;;
      -o|--push-option|--receive-pack|--exec|--repo) [[ $# -gt 0 ]] && shift ;;
      -*) ;;
      *)
        if [[ -z "$remote" ]]; then remote="$a"; continue; fi
        refs=$((refs + 1))
        dest="${a#+}"; dest="${dest##*:}"; dest="${dest#refs/heads/}"
        if [[ $IN_SCRIPT -eq 1 ]]; then
          case "$dest" in main|master|production|release) block_push "A script pushes to '$dest'." ;; esac
        else
          [[ "$dest" == factory/?* ]] || block_push "Push target '$a' is not a factory/* branch."
        fi
        ;;
    esac
  done
  [[ $refs -gt 0 || $IN_SCRIPT -eq 1 ]] || block_push "Bare git push detected."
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
  local a sub dir="$HOOK_CWD" alias_value="" inline_aliases=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -c)
        case "${2:-}" in
          [Cc]ore.[Hh]ooks[Pp]ath=*) block "Overriding core.hooksPath skips commit checks. FIX: Run git without it." ;;
          alias.*=*) inline_aliases[${#inline_aliases[@]}]="${2#alias.}" ;;
        esac
        shift; [[ $# -gt 0 ]] && shift ;;
      -C)
        case "${2:-}" in /*) dir="$2" ;; *) dir="$dir/${2:-}" ;; esac
        shift; [[ $# -gt 0 ]] && shift ;;
      --git-dir|--work-tree|--namespace) shift; [[ $# -gt 0 ]] && shift ;;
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
    add|status|diff|log|show|fetch|pull|checkout|switch|branch|merge|rebase|reset|restore|stash|tag|remote|config|clone|init|rev-parse|ls-files|worktree) ;;
    *)
      # Anything else may be an alias; git ignores aliases that shadow real commands
      if [[ ${#inline_aliases[@]} -gt 0 ]]; then
        for a in "${inline_aliases[@]}"; do [[ "${a%%=*}" == "$sub" ]] && alias_value="${a#*=}"; done
      fi
      if [[ -z "$alias_value" && "$sub" =~ ^[A-Za-z0-9_.-]+$ ]] && command -v git >/dev/null 2>&1; then
        alias_value="$(git -C "$dir" config --get "alias.$sub" 2>/dev/null || true)"
      fi
      [[ -n "$alias_value" ]] || return 0
      local quoted=""
      for a in "$@"; do quoted+=" '${a//\'/}'"; done
      case "$alias_value" in
        '!'*) scan "${alias_value#!}$quoted" ;;
        *) scan "git $alias_value$quoted" ;;
      esac ;;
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
  if [[ "${words[0]:-}" == "alias" && "${words[*]}" == *"pr merge"* ]]; then
    block "A gh alias that merges PRs is forbidden. FIX: Leave the PR for a person to merge."
  fi
  if [[ "${words[0]:-}" == "pr" && "${words[1]:-}" == "merge" ]]; then
    block "Autonomous PR merges are forbidden. FIX: Leave the PR for a person to merge."
  fi
}

check_code() { # source text handed to an interpreter; matched as text, not parsed
  local flat="$1"
  flat="${flat//[\"\'\[\],()]/ }"
  local sp='[[:space:]]+'
  if [[ "$flat" =~ git${sp}push[^$'\n'\;]*[[:space:]:/+](main|master|production|release)([[:space:]]|$) ]]; then
    block_push "Inline or script code pushes to '${BASH_REMATCH[1]}'."
  fi
  [[ "$flat" =~ gh${sp}pr${sp}merge || "$flat" =~ pulls/[^/[:space:]]+/merge || "$flat" == *mergePullRequest* ]] &&
    block "Inline or script code merges a PR. FIX: Leave the PR for a person to merge."
  [[ "$flat" =~ git${sp}(commit|push|merge)[^$'\n'\;]*--no-verify ]] &&
    block "Inline or script code uses --no-verify. FIX: Fix the failing check."
  if is_reviewer; then
    local writes='(write_text|write_bytes|writeFile|appendFile|rmtree|rmSync|unlink|os\.remove|os\.rename|shutil\.(move|copy)|File\.write)'
    local opens='open[[:space:]]*\([^)]*,[[:space:]]*(mode[[:space:]]*=[[:space:]]*)?.[rbt]*[wax+]'
    [[ "$1" =~ $writes || "$1" =~ $opens ]] && block_reviewer "interpreter code that writes files"
  fi
  return 0
}

check_script() { # path of a script about to run
  local path="$1" content first
  case "$path" in /*) ;; *) path="$HOOK_CWD/$path" ;; esac
  [[ -f "$path" && -r "$path" && $DEPTH -lt $MAX_DEPTH ]] || return 0
  IFS= read -r -n 200 first < "$path" || true
  content="$(head -c "$MAX_SCRIPT_BYTES" "$path" 2>/dev/null | tr -d '\000')"
  case "$first" in
    '#!'*python*|'#!'*node*|'#!'*ruby*|'#!'*perl*) local saved=$IN_SCRIPT; IN_SCRIPT=1; check_code "$content"; IN_SCRIPT=$saved ;;
    '#!'*sh*) scan_script "$content" ;;
    '#!'*) ;;
    *) [[ -n "${2:-}" ]] && scan_script "$content" ;;
  esac
}

scan_script() {
  local saved=$IN_SCRIPT
  IN_SCRIPT=1; scan "$1"; IN_SCRIPT=$saved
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
  local program="$1"
  name="${1##*/}"; shift
  case "$name" in
    git) check_git "$@"; return 0 ;;
    gh) check_gh "$@"; return 0 ;;
    eval) scan "$*"; return 0 ;;
    alias) for a in "$@"; do [[ "$a" == *=* ]] && scan "${a#*=}"; done; return 0 ;;
    source|.) [[ $# -gt 0 ]] && check_script "$1" shell; return 0 ;;
    echo|printf|grep|egrep|fgrep|rg|ag|man|which|type|whereis) [[ "$program" == */* ]] && check_script "$program"; ;;
    ssh)
      while [[ $# -gt 0 ]]; do
        case "$1" in
          -[bcDEeFIiJLlmOopQRSWw]) shift; [[ $# -gt 0 ]] && shift ;;
          -*) shift ;;
          *) break ;;
        esac
      done
      [[ $# -gt 1 ]] && { shift; scan "$*"; }
      return 0 ;;
    su|flock)
      while [[ $# -gt 0 ]]; do
        if [[ "$1" == "-c" && $# -gt 1 ]]; then scan "$2"; return 0; fi
        shift
      done
      return 0 ;;
    watch)
      while [[ $# -gt 0 ]]; do
        case "$1" in -n|--interval) shift; [[ $# -gt 0 ]] && shift ;; -*) shift ;; *) break ;; esac
      done
      scan "$*"; return 0 ;;
    python|python[0-9]*|node|ruby|perl)
      local flag
      case "$name" in python*) flag='-c' ;; *) flag='-[eE]' ;; esac
      local args=("$@") k=0
      while [[ $k -lt $# ]]; do
        a="${args[$k]}"
        # shellcheck disable=SC2053 # $flag is a pattern
        if [[ "$a" == $flag || ( "$name" == "node" && "$a" == "--eval" ) ]]; then
          check_code "${args[$((k + 1))]:-}"; break
        fi
        [[ "$a" == "-m" ]] && break
        if [[ "$a" != -* ]]; then check_script "$a"; break; fi
        k=$((k + 1))
      done ;;
    bash|sh|zsh|dash|ksh)
      while [[ $# -gt 0 ]]; do
        a="$1"; shift
        case "$a" in
          --*) ;;
          -*c*) [[ $# -gt 0 ]] && scan "$1"; return 0 ;;
          -*) ;;
          *) check_script "$a" shell; return 0 ;;
        esac
      done
      return 0 ;;
    *)
      [[ "$program" == */* ]] && check_script "$program"
      # An unrecognized wrapper (docker exec, kubectl exec, ...) may still run git or gh
      local rest=("$@") k=0
      while [[ $k -lt $# ]]; do
        case "${rest[$k]##*/}" in
          git) check_git "${rest[@]:$((k + 1))}"; break ;;
          gh) check_gh "${rest[@]:$((k + 1))}"; break ;;
        esac
        k=$((k + 1))
      done ;;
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
# redirects, here-documents and command substitutions, then check each simple command.
# S is the text, P the position. BUF is a small window on S, because indexing a long
# string one character at a time is slow in bash.
peek() { # sets C to the character at P+$1
  local at=$((P + ${1:-0}))
  if (( at < BS || at >= BS + ${#BUF} )); then BS=$at; BUF="${S:at:256}"; fi
  C="${BUF:at-BS:1}"
}

scan() {
  [[ $DEPTH -lt $MAX_DEPTH ]] || block "Commands are nested too deeply to inspect. FIX: Run them directly."
  DEPTH=$((DEPTH + 1))
  local S="$1" P=0 BUF="" BS=0 C="" N=${#1}
  parse ""
  DEPTH=$((DEPTH - 1))
}

substitutions() { # run the $(...) found in an unquoted here-document body
  local S="$1" P=0 BUF="" BS=0 C="" N=${#1} rest
  while [[ "${S:P}" == *'$('* ]]; do
    rest="${S:P}"; rest="${rest%%'$('*}"
    P=$((P + ${#rest} + 2))
    parse ")"
    P=$((P + 1))
  done
}

skip_arithmetic() { # P is at `$((`; leave P on the last closing parenthesis
  local open=0
  P=$((P + 1))
  while (( P < N )); do
    peek
    case "$C" in '(') open=$((open + 1)) ;; ')') open=$((open - 1)); (( open == 0 )) && return 0 ;; esac
    P=$((P + 1))
  done
}

parse() { # $1: character that ends this level: "", ")" or "`"
  local close="$1" c d word="" has=0 quoted=0 redir="" line delim pending="" literal=0 body depth=0
  local words=()

  end_word() {
    [[ $has -eq 1 ]] || return 0
    case "$redir" in
      out) check_redirect "$word" ;;
      in) ;;
      here) pending="$word"; literal=$quoted ;;
      *) words[${#words[@]}]="$word" ;;
    esac
    redir=""; word=""; has=0; quoted=0
  }
  end_command() {
    end_word
    if [[ ${#words[@]} -gt 0 ]]; then check_command "${words[@]}"; fi
    words=(); redir=""
  }

  while (( P < N )); do
    peek; c="$C"
    if [[ -n "$close" && "$c" == "$close" ]] && (( depth == 0 )); then break; fi
    case "$c" in
      "'")
        has=1; quoted=1; P=$((P + 1))
        while (( P < N )); do peek; [[ "$C" == "'" ]] && break; word+="$C"; P=$((P + 1)); done ;;
      '"')
        has=1; quoted=1; P=$((P + 1))
        while (( P < N )); do
          peek; d="$C"
          [[ "$d" == '"' ]] && break
          if [[ "$d" == "\\" ]]; then
            peek 1
            case "$C" in '"'|"\\"|'$'|'`') P=$((P + 1)); d="$C" ;; esac
          elif [[ "$d" == '$' ]]; then
            peek 1
            if [[ "$C" == "(" ]]; then
              peek 2
              if [[ "$C" == "(" ]]; then skip_arithmetic; else P=$((P + 2)); parse ")"; fi
              word+='$()'; P=$((P + 1)); continue
            fi
          elif [[ "$d" == '`' ]]; then
            P=$((P + 1)); parse '`'; word+='$()'; P=$((P + 1)); continue
          fi
          word+="$d"; P=$((P + 1))
        done ;;
      "\\")
        P=$((P + 1)); peek
        if [[ "$C" != $'\n' ]]; then word+="$C"; has=1; quoted=1; fi ;;
      ' '|$'\t') end_word ;;
      '#')
        if [[ $has -eq 1 ]]; then word+="$c"
        else
          while (( P + 1 < N )); do peek 1; [[ "$C" == $'\n' ]] && break; P=$((P + 1)); done
        fi ;;
      $'\n')
        end_word
        local fed=""
        if [[ -n "$pending" ]]; then
          case " ${words[*]:-} " in
            *" bash "*|*" sh "*|*" zsh "*|*" ssh "*) pending="" ;; # the body is run: scan it as commands
            *" python"*|*" node "*|*" ruby "*|*" perl "*) fed="code" ;;
          esac
        fi
        end_command
        if [[ -n "$pending" ]]; then
          delim="$pending"; pending=""; body=""
          while (( P + 1 < N )); do
            line="${S:P+1}"; line="${line%%$'\n'*}"
            P=$((P + ${#line} + 1))
            [[ "${line#"${line%%[!$'\t']*}"}" == "$delim" ]] && break
            body+="$line"$'\n'
          done
          [[ "$fed" == "code" ]] && check_code "$body"
          [[ $literal -eq 0 && "$body" == *'$('* ]] && substitutions "$body"
        fi ;;
      '(') depth=$((depth + 1)); end_command ;;
      ')') depth=$((depth - 1)); end_command ;;
      ';'|'|') end_command ;;
      '`') end_command ;;
      '$')
        peek 1; d="$C"; peek 2
        if [[ "$d" == "(" && "$C" == "(" ]]; then skip_arithmetic; word+='$()'; has=1
        else word+="$c"; has=1; fi ;;
      '&')
        peek 1
        if [[ "$C" == ">" ]]; then end_word; else end_command; fi ;;
      '>'|'<')
        if [[ $has -eq 1 && "$word" =~ ^[0-9]+$ ]]; then word=""; has=0; else end_word; fi
        if [[ "$c" == "<" ]]; then
          peek 1; d="$C"; peek 2
          if [[ "$d$C" == "<<" ]]; then redir="in"; P=$((P + 2))
          elif [[ "$d" == "<" ]]; then redir="here"; P=$((P + 1)); [[ "$C" == "-" ]] && P=$((P + 1))
          else redir="in"; fi
        else
          redir="out"
          peek 1
          [[ "$C" == ">" || "$C" == "|" ]] && P=$((P + 1))
          peek 1
          if [[ "$C" == "&" ]]; then
            P=$((P + 1)); peek 1
            [[ "$C" =~ [0-9-] ]] && redir="in"
          fi
        fi ;;
      *) word+="$c"; has=1 ;;
    esac
    P=$((P + 1))
  done
  end_command
}

scan "$COMMAND_STR"
exit 0
