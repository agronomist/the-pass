#!/usr/bin/env bash
set -euo pipefail

# Installer for the-pass
# Usage:
#   ./install.sh                  # Install globally into ~/.claude/{skills,agents,hooks}, ~/.cursor/skills
#   ./install.sh /path/to/project # Install into a specific project's .claude/ and .cursor/ folders

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN=0
TARGET_BASE=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) echo "Usage: ./install.sh [--dry-run] [project-dir]   (no project-dir installs into \$HOME)"; exit 0 ;;
    -*) echo "ERROR: unknown option '$arg'" >&2; exit 1 ;;
    *)
      if [ -n "$TARGET_BASE" ]; then echo "ERROR: give only one project directory" >&2; exit 1; fi
      TARGET_BASE="$arg" ;;
  esac
done
TARGET_BASE="${TARGET_BASE:-$HOME}"
[ "$DRY_RUN" -eq 1 ] || mkdir -p "$TARGET_BASE"
TARGET_ABS="$(cd "$TARGET_BASE" 2>/dev/null && pwd || echo "$TARGET_BASE")"

SKILL_COUNT="$(find "$REPO_ROOT/skills" -mindepth 2 -maxdepth 2 -name 'SKILL.md' | wc -l | tr -d ' ')"
AGENT_COUNT="$(find "$REPO_ROOT/agents" -maxdepth 1 -name '*.md' | wc -l | tr -d ' ')"

# Self-repo idempotency guard: if the caller runs `./install.sh .` inside this repo,
# keep the clean relative directory symlinks (.claude/skills -> ../skills) instead of creating circular links.
if [ "$TARGET_ABS" = "$REPO_ROOT" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then echo "[dry-run] would refresh the in-repo links"; exit 0; fi
  mkdir -p "$REPO_ROOT/.claude" "$REPO_ROOT/.cursor" "$REPO_ROOT/.agents"
  ln -sfn ../skills "$REPO_ROOT/.claude/skills"
  ln -sfn ../agents "$REPO_ROOT/.claude/agents"
  ln -sfn ../hooks "$REPO_ROOT/.claude/hooks"
  ln -sfn ../skills "$REPO_ROOT/.cursor/skills"
  ln -sfn ../skills "$REPO_ROOT/.agents/skills"
  echo "Verified in-repo links for $SKILL_COUNT skills, $AGENT_COUNT agents and the safety hook."
  exit 0
fi

if [ "$TARGET_ABS" = "$HOME" ]; then
  CLAUDE_DIR="$HOME/.claude"
  CURSOR_DIR="$HOME/.cursor"
  AGENTS_DIR="$HOME/.agents"
  HOOK_CMD='bash \"$HOME/.claude/hooks/pre-tool-guard.sh\"'
  SCOPE_LABEL="global ($HOME)"
else
  CLAUDE_DIR="$TARGET_ABS/.claude"
  CURSOR_DIR="$TARGET_ABS/.cursor"
  AGENTS_DIR="$TARGET_ABS/.agents"
  HOOK_CMD='bash \"$CLAUDE_PROJECT_DIR/.claude/hooks/pre-tool-guard.sh\"'
  SCOPE_LABEL="project ($TARGET_ABS)"
fi

# Every link this installer creates, as "source|destination" lines
plan() {
  local skill_dir skill_name agent_md
  for skill_dir in "$REPO_ROOT"/skills/*/; do
    skill_name="$(basename "$skill_dir")"
    printf '%s|%s\n' "$skill_dir" "$CLAUDE_DIR/skills/$skill_name"
    printf '%s|%s\n' "$skill_dir" "$CURSOR_DIR/skills/$skill_name"
    printf '%s|%s\n' "$skill_dir" "$AGENTS_DIR/skills/$skill_name"
  done
  for agent_md in "$REPO_ROOT"/agents/*.md; do
    printf '%s|%s\n' "$agent_md" "$CLAUDE_DIR/agents/$(basename "$agent_md")"
  done
  printf '%s|%s\n' "$REPO_ROOT/hooks/pre-tool-guard.sh" "$CLAUDE_DIR/hooks/pre-tool-guard.sh"
  printf '%s|%s\n' "$REPO_ROOT/hooks/hooks.json" "$CLAUDE_DIR/hooks/hooks.json"
}

# Preflight: change nothing if any destination holds something this clone did not create
CONFLICTS=0
while IFS='|' read -r _ dest; do
  if [ -L "$dest" ]; then
    case "$(readlink "$dest")" in "$REPO_ROOT"/*) continue ;; esac
  elif [ ! -e "$dest" ]; then
    continue
  fi
  echo "CONFLICT: $dest already exists and is not a link to this clone" >&2
  CONFLICTS=$((CONFLICTS + 1))
done < <(plan)
if [ "$CONFLICTS" -gt 0 ]; then
  echo "ERROR: $CONFLICTS conflict(s). Nothing was changed. Move or remove them, then rerun." >&2
  exit 1
fi

if [ "$DRY_RUN" -eq 1 ]; then
  while IFS='|' read -r src dest; do echo "[dry-run] link $dest -> $src"; done < <(plan)
  if [ ! -f "$CLAUDE_DIR/settings.json" ]; then
    echo "[dry-run] create $CLAUDE_DIR/settings.json with the safety hook"
  else
    echo "[dry-run] keep existing $CLAUDE_DIR/settings.json"
  fi
  exit 0
fi

mkdir -p "$CLAUDE_DIR/skills" "$CLAUDE_DIR/agents" "$CLAUDE_DIR/hooks" "$CURSOR_DIR/skills" "$AGENTS_DIR/skills"

# Remove links left by an earlier version of this repo whose targets no longer exist
for link in "$CLAUDE_DIR"/skills/* "$CLAUDE_DIR"/agents/* "$CURSOR_DIR"/skills/* "$AGENTS_DIR"/skills/*; do
  if [ -L "$link" ] && [ ! -e "$link" ]; then
    case "$(readlink "$link")" in "$REPO_ROOT"/*) rm "$link" ;; esac
  fi
done

while IFS='|' read -r src dest; do ln -sfn "$src" "$dest"; done < <(plan)

# Repair the invalid JSON that earlier versions wrote on global installs
BROKEN_LINE='"command": "bash "$HOME/.claude/hooks/pre-tool-guard.sh""'
if [ -f "$CLAUDE_DIR/settings.json" ] && grep -qF "$BROKEN_LINE" "$CLAUDE_DIR/settings.json"; then
  FIXED_LINE='"command": "bash \\"$HOME/.claude/hooks/pre-tool-guard.sh\\""'
  repaired="$(sed "s|\"command\": \"bash \"\$HOME/.claude/hooks/pre-tool-guard.sh\"\"|${FIXED_LINE}|" "$CLAUDE_DIR/settings.json")"
  printf '%s\n' "$repaired" > "$CLAUDE_DIR/settings.json"
  echo "Repaired invalid hook JSON in $CLAUDE_DIR/settings.json"
fi

# Wire .claude/settings.json if not already present so the PreToolUse safety hook runs automatically
if [ ! -f "$CLAUDE_DIR/settings.json" ]; then
  cat <<EOF > "$CLAUDE_DIR/settings.json"
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "$HOOK_CMD"
          }
        ]
      }
    ]
  }
}
EOF
fi

echo "Installed $SKILL_COUNT skills and $AGENT_COUNT agents into $SCOPE_LABEL."
if grep -q 'pre-tool-guard' "$CLAUDE_DIR/settings.json"; then
  echo "Safety hook is wired in $CLAUDE_DIR/settings.json"
else
  echo "WARNING: safety hook NOT wired: $CLAUDE_DIR/settings.json already exists. Add the PreToolUse hook yourself."
fi
echo "Next: run /ship with a task."
