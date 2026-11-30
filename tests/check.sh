#!/usr/bin/env bash
# Repo checks: layout, frontmatter, hook behavior, reviewer read-only guard, clean install.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail() { echo "FAIL: $1" >&2; exit 1; }

for f in skills/*/SKILL.md agents/*.md; do
  case "$f" in skills/*) want="$(basename "$(dirname "$f")")" ;; *) want="$(basename "$f" .md)" ;; esac
  [[ "$(head -n1 "$f")" == "---" ]] || fail "$f: no frontmatter"
  grep -qx "name: $want" "$f" || fail "$f: name must be $want"
  grep -q '^description: .' "$f" || fail "$f: no description"
done
grep -Eq '^tools:.*(Edit|Write)' agents/reviewer.md && fail "reviewer must not have Edit or Write"

hook() { # expected-exit command [agent_type]
  local rc=0
  local agent="${3:-}"
  printf '{"agent_type":"%s","tool_input":{"command":"%s"}}' "$agent" "$2" | "$BASH" hooks/pre-tool-guard.sh >/dev/null 2>&1 || rc=$?
  [[ $rc == "$1" ]] || fail "hook returned $rc, expected $1: $2 (agent=$agent)"
}
hook 0 'git status'
hook 0 'git push -u origin factory/x'
hook 0 'git commit -m \"never use --no-verify\"'
hook 0 'git diff main...factory/x' reviewer
hook 0 'bash tests/check.sh' reviewer
hook 2 'git push'
hook 2 'git push origin main'
hook 2 'git push origin HEAD:main'
hook 2 'git push -f origin \"main\"'
hook 2 'git -C . push origin main'
hook 2 'git commit -n -m x'
hook 2 'gh pr merge 1'
hook 2 'gh api -X PUT repos/o/r/pulls/1/merge'
hook 2 'git commit -m \"sneaky fix\"' reviewer
hook 2 'sed -i s/a/b/ file.txt' reviewer
hook 2 'rm -rf src' reviewer

hook 2 '/usr/bin/git push origin main'
hook 2 'bash -c \"git push origin main\"'
hook 2 'sudo env A=1 git push origin main'
hook 2 'git push origin factory/x develop'
hook 2 'git push origin factory/x --mirror'
hook 2 'git push origin factory/x:main'
hook 2 'echo ok && git push origin main'
hook 2 'git -c core.hooksPath=/dev/null commit -m x'
hook 2 'gh -R o/r pr merge 1'
hook 0 'git push origin factory/x 2>&1 | tail -n 3'
hook 0 'git commit -m \"a; git push origin main\"'
hook 0 'git commit -am \"fix -n handling\"'
hook 0 'cat <<EOF\ngit push origin main\nEOF'
hook 2 'cat <<EOF\ntext\nEOF\ngit push origin main'
hook 2 'echo hi > src/a.py' reviewer
hook 2 'echo hi >> a.txt' the-pass:reviewer
hook 2 'git branch -D factory/x' reviewer
hook 2 'git branch newname' reviewer
hook 2 'find . -name a -delete' reviewer
hook 2 'ls | xargs rm' reviewer
hook 0 'git log --grep merge' reviewer
hook 0 'grep -rn \"rm \" .' reviewer
hook 0 'bash tests/check.sh > /tmp/out.log 2>&1' reviewer
hook 0 'git branch -a' reviewer
hook 0 'git branch --contains HEAD' reviewer
hook 0 'git status --porcelain 2>/dev/null' reviewer

hook 2 'echo \"$(git push origin main)\"'
hook 2 'echo \"`git push origin main`\"'
hook 2 'cat <<EOF\n$(git push origin main)\nEOF'
hook 0 'cat <<\"EOF\"\n$(git push origin main)\nEOF'
hook 0 'git commit -m \"$(cat <<EOF\nsmile :) don'"'"'t git push origin main\nEOF\n)\"'
hook 0 'git push origin factory/x-$((1+1))'
hook 2 'ssh host git push origin main'
hook 2 'ssh -p 22 host \"git push origin main\"'
hook 2 'docker exec app git push origin main'
hook 2 'su bob -c \"git push origin main\"'
hook 0 'echo git push origin main'
hook 0 'brew install git gh'
hook 0 'docker exec app git'
hook 0 'python3'
hook 2 'alias p=\"git push origin main\"; p'
hook 2 'git -c alias.p=\"push origin main\" p'
hook 2 'python3 -c \"import os; os.system(\\\"git push origin main\\\")\"'
hook 2 'node -e \"run([\"git\",\"push\",\"origin\",\"main\"])\"'
hook 2 'python3 <<EOF\nsubprocess.run([\"gh\", \"pr\", \"merge\", \"1\"])\nEOF'
hook 0 'python3 -c \"print(1)\"'
hook 2 'python3 -c \"open(\\\"a\\\",\\\"w\\\")\"' reviewer
hook 0 'python3 -c \"print(open(\\\"a\\\").read())\"' reviewer
hook 0 'bash tests/check.sh'
hook 0 'bash install.sh --dry-run' reviewer

# Script files and git aliases are read from the command's working directory
fx="$(mktemp -d)"
git -C "$fx" init -q
git -C "$fx" config alias.ship-it 'push origin main'
git -C "$fx" config alias.sneaky '!git push origin main'
git -C "$fx" config alias.st 'status -s'
printf '#!/bin/sh\ngit push origin main\n' > "$fx/bad.sh"; chmod +x "$fx/bad.sh"
printf '#!/usr/bin/env python3\nimport os\nos.system("gh pr merge 1")\n' > "$fx/bad.py"
printf '#!/bin/sh\nout=$(date)\necho "$out" > log\ngit push origin "$1"\necho "git push origin main"\n' > "$fx/ok.sh"; chmod +x "$fx/ok.sh"
printf 'bash loop.sh\n' > "$fx/loop.sh"
in_fx() { # expected-exit command [agent_type]
  local rc=0
  printf '{"cwd":"%s","agent_type":"%s","tool_input":{"command":"%s"}}' "$fx" "${3:-}" "$2" | "$BASH" hooks/pre-tool-guard.sh >/dev/null 2>&1 || rc=$?
  [[ $rc == "$1" ]] || fail "hook returned $rc, expected $1 in fixture: $2 (agent=${3:-})"
}
for c in 'git ship-it' 'git sneaky' './bad.sh' 'bash bad.sh' 'sh -x ./bad.sh' 'source bad.sh' './bad.py' 'python3 bad.py'; do in_fx 2 "$c"; done
for c in 'git st' './ok.sh' 'bash ok.sh' 'cat bad.sh' 'bash missing.sh' 'bash loop.sh'; do in_fx 0 "$c"; done
in_fx 0 './ok.sh' reviewer
rm -rf "$fx"

long="$(printf 'word %.0s' $(seq 1 8000))"
start=$SECONDS; hook 0 "git commit -m \\\"$long\\\""; (( SECONDS - start <= 4 )) || fail "hook too slow on a 40k command"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
./install.sh "$tmp" >/dev/null
for s in skills/*/; do [[ -f "$tmp/.claude/skills/$(basename "$s")/SKILL.md" ]] || fail "install missed $s"; done
for a in agents/*.md; do [[ -f "$tmp/.claude/$a" ]] || fail "install missed $a"; done
for l in .claude/skills .claude/agents .cursor/skills .agents/skills; do [[ -e "$l" ]] || fail "broken link $l"; done
valid_json() { python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" || fail "invalid JSON: $1"; }
valid_json "$tmp/.claude/settings.json"
./install.sh "$tmp" >/dev/null || fail "rerunning install must succeed"

home="$tmp/home dir"; mkdir -p "$home"
HOME="$home" ./install.sh >/dev/null
valid_json "$home/.claude/settings.json"
cmd="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$home/.claude/settings.json")"
rc=0; printf '{"tool_input":{"command":"git push origin main"}}' | HOME="$home" bash -c "$cmd" >/dev/null 2>&1 || rc=$?
[[ $rc == 2 ]] || fail "globally installed hook returned $rc, expected 2"

printf '{"command": "bash "$HOME/.claude/hooks/pre-tool-guard.sh""}\n' > "$home/.claude/settings.json"
HOME="$home" ./install.sh >/dev/null
valid_json "$home/.claude/settings.json"

mine="$tmp/mine"; mkdir -p "$mine/.claude/skills/review"; echo mine > "$mine/.claude/skills/review/SKILL.md"
if ./install.sh "$mine" >/dev/null 2>&1; then fail "install must refuse an existing skill"; fi
[[ "$(ls -A "$mine/.claude/skills/review")" == "SKILL.md" && ! -e "$mine/.claude/agents" ]] || fail "refused install changed files"

./install.sh --dry-run "$tmp/dry" >/dev/null
[[ ! -e "$tmp/dry" ]] || fail "dry run wrote files"
echo "PASS: all checks"
