#!/usr/bin/env bash
# start-mission.sh — Main pipeline orchestrator for ai-factory missions
# Usage: bin/start-mission.sh <mission-file> [project-root]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FACTORY_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/helpers/session-utils.sh"
source "$SCRIPT_DIR/helpers/handoff.sh"

# --- Arguments ---
MISSION_FILE="${1:?Usage: start-mission.sh <mission-file> [project-root]}"
PROJECT_ROOT="${2:-$FACTORY_ROOT}"

if [[ ! -f "$MISSION_FILE" ]]; then
  # Try relative to factory root
  MISSION_FILE="$FACTORY_ROOT/$MISSION_FILE"
fi

if [[ ! -f "$MISSION_FILE" ]]; then
  echo "ERROR: Mission file not found: $1" >&2
  exit 1
fi

echo "=== AI Factory: Mission Start ==="
echo "Mission:  $MISSION_FILE"
echo "Project:  $PROJECT_ROOT"
echo "Time:     $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo ""

# --- Stage 0: Setup ---
echo "[0/5] Setup..."

# Symlink agent-deck config
AGENT_DECK_DIR="$HOME/.agent-deck"
mkdir -p "$AGENT_DECK_DIR"
if [[ ! -L "$AGENT_DECK_DIR/config.toml" ]] || \
   [[ "$(readlink "$AGENT_DECK_DIR/config.toml")" != "$FACTORY_ROOT/config/agent-deck-config.toml" ]]; then
  ln -sf "$FACTORY_ROOT/config/agent-deck-config.toml" "$AGENT_DECK_DIR/config.toml"
  echo "  Symlinked agent-deck config"
fi

# Initialize TODO.md from mission file
export TODO_FILE="$PROJECT_ROOT/TODO.md"
{
  echo "# Mission TODO"
  echo ""
  echo "## Mission Brief"
  echo ""
  cat "$MISSION_FILE"
  echo ""
  echo "## Tasks"
  echo ""
  echo "## Handoff Log"
  echo ""
} > "$TODO_FILE"
echo "  Initialized TODO.md"

# --- Stage 1: Plan ---
echo ""
echo "[1/5] Planning..."

PLANNER_ID=$(create_planner "$PROJECT_ROOT")
echo "  Planner session: $PLANNER_ID"

PLAN_PROMPT="You are the Planner. Read TODO.md for the mission brief. Break it down into discrete, parallelizable coding tasks. Write each task as a checklist item under '## Tasks' in TODO.md using the format:
- [ ] Task title | branch: feature/short-name | description: One-line summary

When done, add a handoff log entry and stop."

agent-deck session send "$PLANNER_ID" "$PLAN_PROMPT"
echo "  Sent planning prompt, waiting for completion..."
wait_for_idle "$PLANNER_ID" 600
echo "  Planning complete."

# --- Stage 2: Code ---
echo ""
echo "[2/5] Coding..."

# Parse tasks from TODO.md
mapfile -t TASKS < <(grep '^\- \[ \]' "$TODO_FILE" || true)

if [[ ${#TASKS[@]} -eq 0 ]]; then
  echo "  WARNING: No tasks found in TODO.md. Check planner output."
  echo "  Continuing with empty task list..."
fi

declare -a CODER_IDS=()
declare -a CODER_BRANCHES=()

for i in "${!TASKS[@]}"; do
  task="${TASKS[$i]}"
  n=$((i + 1))

  # Extract branch name if present, otherwise generate one
  branch=$(echo "$task" | grep -oP 'branch:\s*\K[^\s|]+' || echo "feature/task-${n}")
  description=$(echo "$task" | grep -oP 'description:\s*\K.+' || echo "$task")

  echo "  Starting Coder-${n} on branch: $branch"
  coder_id=$(create_coder "$PROJECT_ROOT" "$branch" "$n")
  CODER_IDS+=("$coder_id")
  CODER_BRANCHES+=("$branch")

  code_prompt="You are Coder-${n}. Read TODO.md for context. Your task:
${description}

Work on branch: ${branch}
Commit often with clear messages. Update your task in TODO.md from [ ] to [>] when starting and [x] when done.
If you hit a blocker, mark it [!] with 'priority: URGENT' and 'needs-swarm' tag, then stop."

  agent-deck session send "$coder_id" "$code_prompt"
done

echo "  Waiting for all coders to complete..."
for cid in "${CODER_IDS[@]}"; do
  wait_for_idle "$cid" 900 || echo "  WARNING: Coder $cid may not have finished"
done
echo "  Coding phase complete."

# --- Stage 3: Test ---
echo ""
echo "[3/5] Testing..."

declare -a TESTER_IDS=()

for i in "${!CODER_IDS[@]}"; do
  n=$((i + 1))
  coder_id="${CODER_IDS[$i]}"
  branch="${CODER_BRANCHES[$i]}"

  # Resolve worktree path from agent-deck
  worktree_path=$(agent-deck status --json 2>/dev/null | \
    jq -r --arg sid "$coder_id" '.sessions[] | select(.id == $sid) | .path // empty') || \
    worktree_path="$PROJECT_ROOT"

  echo "  Starting Tester-${n} on: $worktree_path"
  tester_id=$(create_tester "$worktree_path" "$n")
  TESTER_IDS+=("$tester_id")

  test_prompt="You are Tester-${n}. Read TODO.md for context. Review and test the code on this branch.
Run all relevant tests. If tests pass, update the task in TODO.md to [x].
If tests fail, update to [!] with 'priority: URGENT', describe the failure, and tag 'needs-swarm'."

  agent-deck session send "$tester_id" "$test_prompt"
done

echo "  Waiting for testers (timeout: 300s)..."
for tid in "${TESTER_IDS[@]}"; do
  wait_for_idle "$tid" 300 || echo "  WARNING: Tester $tid timed out"
done
echo "  Testing phase complete."

# --- Stage 4: Gate ---
echo ""
echo "[4/5] Quality gate..."

if has_urgent_tasks "$TODO_FILE"; then
  echo "  URGENT issues detected — invoking swarm debug..."
  # Find the failing branches
  while IFS= read -r line; do
    branch=$(echo "$line" | grep -oP 'branch:\s*\K[^\s|]+' || continue)
    if [[ -n "$branch" ]]; then
      echo "  Running swarm-debug on: $branch"
      "$SCRIPT_DIR/swarm-debug.sh" "$branch" "$PROJECT_ROOT"
    fi
  done < <(grep '^\- \[!\]' "$TODO_FILE" || true)
else
  echo "  All clear — no urgent issues."
fi

# --- Stage 5: Merge ---
echo ""
echo "[5/5] Merging..."

for i in "${!CODER_IDS[@]}"; do
  coder_id="${CODER_IDS[$i]}"
  branch="${CODER_BRANCHES[$i]}"

  # Only merge if task is marked complete
  if grep -q "\[x\].*${branch}" "$TODO_FILE" 2>/dev/null; then
    echo "  Merging $branch..."
    agent-deck worktree finish "$coder_id" 2>/dev/null || \
      echo "  WARNING: Could not auto-finish worktree for $coder_id"
  else
    echo "  Skipping $branch (not marked complete)"
  fi
done

echo ""
echo "=== Mission Complete ==="
echo "TODO.md: $TODO_FILE"
echo "Sessions: agent-deck  (open TUI to review)"
