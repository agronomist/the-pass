#!/usr/bin/env bash
# Repo checks: layout, frontmatter, hook behavior, clean install.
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

hook() { # expected-exit command
  local rc=0
  printf '{"tool_input":{"command":"%s"}}' "$2" | "$BASH" hooks/pre-tool-guard.sh >/dev/null 2>&1 || rc=$?
  [[ $rc == "$1" ]] || fail "hook returned $rc, expected $1: $2"
}
hook 0 'git status'
hook 0 'git push -u origin factory/x'
hook 0 'git push origin factory/x 2>&1 | tail -n 3'
hook 0 'git push --force-with-lease origin factory/x'
hook 0 'git push origin my-feature'
hook 0 'git commit -m \"never use --no-verify\"'
hook 0 'git commit -am \"a; git push origin main\"'
hook 0 'git commit -m \"first line\ngit push origin main\"'
hook 0 'gh pr create --title \"gh pr merge\" --body x'
hook 2 'git push'
hook 2 'git push origin'
hook 2 'git push origin HEAD'
hook 2 'git push origin main'
hook 2 'git push origin HEAD:main'
hook 2 'git push origin refs/heads/master'
hook 2 'git push -f origin \"main\"'
hook 2 'git -C . push origin main'
hook 2 '/usr/bin/git push origin main'
hook 2 'git push --all origin'
hook 2 'git push -f origin my-feature'
hook 2 'git push origin +my-feature'
hook 2 'git push --force origin factory/x other'
hook 2 'cd x && git push origin main'
hook 2 'git commit -n -m x'
hook 2 'git commit -m x --no-verify'
hook 2 'gh pr merge 1'
hook 2 'gh api -X PUT repos/o/r/pulls/1/merge'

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
