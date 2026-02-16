#!/usr/bin/env bash
# swarm-debug.sh — Parallel debug with diff comparison
# Usage: bin/swarm-debug.sh <failing-branch> [project-root]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FACTORY_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/helpers/session-utils.sh"
source "$SCRIPT_DIR/helpers/handoff.sh"

FAILING_BRANCH="${1:?Usage: swarm-debug.sh <failing-branch> [project-root]}"
PROJECT_ROOT="${2:-$FACTORY_ROOT}"
SWARM_COUNT=3

export TODO_FILE="$PROJECT_ROOT/TODO.md"

echo "=== Swarm Debug: $FAILING_BRANCH ==="
echo "Spawning $SWARM_COUNT parallel debug sessions..."

# --- Step 1: Spawn swarm sessions ---
mapfile -t SWARM_IDS < <(create_swarm "$PROJECT_ROOT" "$FAILING_BRANCH" "$SWARM_COUNT")

# Extract bug report from TODO.md (the URGENT/blocked items)
BUG_REPORT=$(grep -A5 '^\- \[!\]' "$TODO_FILE" 2>/dev/null || echo "No bug report found in TODO.md")

# --- Step 2: Send identical bug report to all ---
BUG_PROMPT="You are a Swarm debugger. A previous coder's solution on branch '$FAILING_BRANCH' has failed testing.

Bug report:
$BUG_REPORT

Your mission: Fix the failing code. Take a different approach than you normally would — be creative.
Commit your fix with a clear message explaining your approach. Then stop."

for sid in "${SWARM_IDS[@]}"; do
  echo "  Sending bug report to $sid"
  agent-deck session send "$sid" "$BUG_PROMPT"
done

# --- Step 3: Wait for all to complete ---
echo "Waiting for swarm sessions to complete..."
for sid in "${SWARM_IDS[@]}"; do
  wait_for_idle "$sid" 600 || echo "WARNING: Swarm $sid timed out"
done

# --- Step 4: Extract diffs ---
echo ""
echo "Collecting diffs from swarm sessions..."
declare -a DIFFS=()
declare -a WORKTREE_PATHS=()

for sid in "${SWARM_IDS[@]}"; do
  wt_path=$(agent-deck status --json 2>/dev/null | \
    jq -r --arg sid "$sid" '.sessions[] | select(.id == $sid) | .path // empty') || \
    wt_path=""

  if [[ -n "$wt_path" && -d "$wt_path" ]]; then
    WORKTREE_PATHS+=("$wt_path")
    diff_output=$(extract_diffs "$wt_path")
    DIFFS+=("$diff_output")
    echo "  Collected diff from $sid ($(echo "$diff_output" | wc -l | tr -d ' ') lines)"
  else
    WORKTREE_PATHS+=("")
    DIFFS+=("No worktree found for $sid")
    echo "  WARNING: No worktree path for $sid"
  fi
done

# --- Step 5: Create analyzer session ---
echo ""
echo "Creating Analyzer session..."
ANALYZER_ID=$(agent-deck add "$PROJECT_ROOT" \
  -t "Analyzer" \
  -c claude \
  -g swarm)

ANALYSIS_PROMPT="You are the Swarm Analyzer. ${SWARM_COUNT} independent agents attempted to fix a bug on branch '$FAILING_BRANCH'.

Bug report:
$BUG_REPORT

=== Solution 1 (Swarm-1) ===
${DIFFS[0]:-No diff}

=== Solution 2 (Swarm-2) ===
${DIFFS[1]:-No diff}

=== Solution 3 (Swarm-3) ===
${DIFFS[2]:-No diff}

Analyze all three solutions:
1. Rank them by minimality and correctness
2. Identify common patterns across solutions
3. Pick the BEST solution (reply with exactly one of: BEST=1, BEST=2, or BEST=3)
4. Write your analysis to TODO.md under a new '## Swarm Analysis' section

Be decisive. Pick one winner."

agent-deck session send "$ANALYZER_ID" "$ANALYSIS_PROMPT"
echo "  Waiting for analysis..."
wait_for_idle "$ANALYZER_ID" 300

# --- Step 6: Auto-merge best solution ---
echo ""
echo "Determining best solution..."

# Try to read the analyzer's pick from TODO.md
BEST=$(grep -oP 'BEST=\K[0-9]+' "$TODO_FILE" 2>/dev/null | tail -1 || echo "")

if [[ -z "$BEST" ]]; then
  # Fallback: pick solution 1
  echo "  Could not determine best from TODO.md, defaulting to Swarm-1"
  BEST=1
fi

BEST_INDEX=$((BEST - 1))
BEST_SID="${SWARM_IDS[$BEST_INDEX]:-}"

if [[ -n "$BEST_SID" ]]; then
  echo "  Merging Swarm-${BEST} solution ($BEST_SID)..."
  agent-deck worktree finish "$BEST_SID" 2>/dev/null || \
    echo "  WARNING: Auto-finish failed for $BEST_SID"
fi

# Cleanup losing worktrees
echo "  Cleaning up losing swarm worktrees..."
for i in "${!SWARM_IDS[@]}"; do
  if [[ $i -ne $BEST_INDEX ]]; then
    agent-deck worktree cleanup "${SWARM_IDS[$i]}" 2>/dev/null || true
  fi
done

append_handoff_log "Swarm-Analyzer" "Orchestrator" \
  "Swarm debug complete. Best solution: Swarm-${BEST}. Merged and cleaned up."

echo ""
echo "=== Swarm Debug Complete ==="
echo "Winner: Swarm-${BEST}"
