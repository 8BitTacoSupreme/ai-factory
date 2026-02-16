#!/usr/bin/env bash
# deck-mission.sh — Unified Mission Control: Serial-to-Swarm pipeline
#
# Usage:
#   bin/deck-mission.sh serial <mission-file> [project-root]   # Plan → Code+Test → Gate → Merge
#   bin/deck-mission.sh swarm  <failing-branch> [project-root]  # 3x parallel debug → Analyze → Merge best
#
# Every agent session is launched inside `flox activate` to guarantee
# a reproducible toolchain (claude-code, agent-deck, jq, coreutils).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FACTORY_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/helpers/session-utils.sh"
source "$SCRIPT_DIR/helpers/handoff.sh"

# ─── Flox enforcement ───────────────────────────────────────────────

FLOX_ENV_DIR="${FLOX_ENV_DIR:-$FACTORY_ROOT}"

# Verify flox is available and the environment can activate
require_flox() {
  if ! command -v flox &>/dev/null; then
    echo "FATAL: flox not found on PATH. Install from https://flox.dev" >&2
    exit 1
  fi
  # Quick probe: activate with a no-op to confirm env is valid
  if ! flox activate -d "$FLOX_ENV_DIR" -- true 2>/dev/null; then
    echo "FATAL: flox activate failed for env at $FLOX_ENV_DIR" >&2
    echo "  Run: cd $FLOX_ENV_DIR && flox activate" >&2
    exit 1
  fi
}

# Wrap any command so it runs inside the flox environment
flox_exec() {
  flox activate -d "$FLOX_ENV_DIR" -- "$@"
}

# ─── Agent-deck helpers (Flox-wrapped) ───────────────────────────────

# Override session-utils to inject flox into agent-deck invocations.
# agent-deck itself must run inside flox so that claude-code, jq, etc. are on PATH.
ad() { flox_exec agent-deck "$@"; }

ad_add()          { ad add "$@"; }
ad_session_send() { ad session send "$@"; }
ad_status_json()  { ad status --json 2>/dev/null; }
ad_worktree_finish() { ad worktree finish "$@" 2>/dev/null; }
ad_worktree_cleanup() { ad worktree cleanup "$@" 2>/dev/null; }

# Poll until session reaches idle/exited or timeout
wait_session() {
  local sid="$1" timeout="${2:-600}" elapsed=0 interval=5
  while (( elapsed < timeout )); do
    local st
    st=$(ad_status_json | jq -r --arg s "$sid" \
      '.sessions[] | select(.id == $s) | .status // "unknown"')
    if [[ "$st" == "idle" || "$st" == "exited" ]]; then
      return 0
    fi
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done
  echo "TIMEOUT: $sid still active after ${timeout}s" >&2
  return 1
}

# Resolve worktree path for a session
worktree_path_for() {
  local sid="$1"
  ad_status_json | jq -r --arg s "$sid" \
    '.sessions[] | select(.id == $s) | .path // empty'
}

# ─── Setup ───────────────────────────────────────────────────────────

setup() {
  local project_root="$1"

  # Symlink agent-deck config
  local ad_dir="$HOME/.agent-deck"
  mkdir -p "$ad_dir"
  local cfg="$FACTORY_ROOT/config/agent-deck-config.toml"
  if [[ ! -L "$ad_dir/config.toml" ]] || \
     [[ "$(readlink "$ad_dir/config.toml" 2>/dev/null)" != "$cfg" ]]; then
    ln -sf "$cfg" "$ad_dir/config.toml"
  fi

  export TODO_FILE="$project_root/TODO.md"
}

# ─── MODE: SERIAL ────────────────────────────────────────────────────
# Plan → Code (with concurrent Tester) → Gate → Swarm if needed → Merge

run_serial() {
  local mission_file="$1"
  local project_root="$2"

  # Resolve mission file
  if [[ ! -f "$mission_file" ]]; then
    mission_file="$FACTORY_ROOT/$mission_file"
  fi
  [[ -f "$mission_file" ]] || { echo "ERROR: Mission file not found: $1" >&2; exit 1; }

  setup "$project_root"
  local ts; ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

  echo "╔══════════════════════════════════════════════╗"
  echo "║         AI FACTORY — SERIAL MISSION          ║"
  echo "╠══════════════════════════════════════════════╣"
  echo "║  Mission : $mission_file"
  echo "║  Project : $project_root"
  echo "║  Time    : $ts"
  echo "╚══════════════════════════════════════════════╝"
  echo ""

  # ── Stage 0: Seed TODO.md ──
  {
    echo "# Mission TODO"
    echo ""
    echo "## Mission Brief"
    echo ""
    cat "$mission_file"
    echo ""
    echo "## Tasks"
    echo ""
    echo "## Handoff Log"
    echo ""
  } > "$TODO_FILE"

  # ── Stage 1: PLAN ──
  echo "[1/4] Planning..."
  local planner_id
  planner_id=$(ad_add "$project_root" -t "Planner" -c claude -g planner)
  echo "  Session: $planner_id"

  ad_session_send "$planner_id" "$(cat <<'PROMPT'
You are the Planner. Read TODO.md for the mission brief. Break it into discrete, parallelizable coding tasks. Write each task under '## Tasks' in TODO.md using:
- [ ] Task title | branch: feature/short-name | description: One-line summary

Rules:
- Each task must be independently implementable on its own branch.
- Include test expectations in each task description.
- When finished, add a handoff log entry: Planner → Orchestrator: Planning complete. N tasks ready.
- Then STOP.
PROMPT
)"
  wait_session "$planner_id" 600
  echo "  Planning complete."

  # ── Stage 2: CODE + TEST (concurrent) ──
  echo ""
  echo "[2/4] Coding + Testing..."

  mapfile -t TASKS < <(grep '^\- \[ \]' "$TODO_FILE" || true)
  if [[ ${#TASKS[@]} -eq 0 ]]; then
    echo "  WARNING: No tasks in TODO.md. Aborting."
    exit 1
  fi

  declare -a CODER_IDS=()
  declare -a TESTER_IDS=()
  declare -a BRANCHES=()

  for i in "${!TASKS[@]}"; do
    local task="${TASKS[$i]}"
    local n=$((i + 1))

    # Extract branch and description
    local branch description
    branch=$(echo "$task" | sed -n 's/.*branch:\s*\([^ |]*\).*/\1/p')
    branch="${branch:-feature/task-${n}}"
    description=$(echo "$task" | sed -n 's/.*description:\s*\(.*\)/\1/p')
    description="${description:-$task}"

    BRANCHES+=("$branch")

    # ── Coder ──
    echo "  Coder-${n} → branch: $branch"
    local coder_id
    coder_id=$(ad_add "$project_root" -t "Coder-${n}" -c claude -g coders \
      --worktree "$branch" --new-branch)
    CODER_IDS+=("$coder_id")

    ad_session_send "$coder_id" "$(cat <<EOF
You are Coder-${n}. Read TODO.md for context. Your task:
${description}

Branch: ${branch}
Commit often. Update your task in TODO.md: [ ] → [>] when starting, [x] when done.
If blocked, mark [!] with 'priority: URGENT | needs-swarm', describe the failure, and STOP.

Handoff signal when done: "Handoff to Tester: READY branch=${branch}"
EOF
)"

    # ── Tester (concurrent, watches the coder's worktree) ──
    # Small delay so the worktree exists before the tester attaches
    sleep 2
    local wt_path
    wt_path=$(worktree_path_for "$coder_id")
    wt_path="${wt_path:-$project_root}"

    echo "  Tester-${n} → watching: $wt_path"
    local tester_id
    tester_id=$(ad_add "$wt_path" -t "Tester-${n}" -c claude -g testers)
    TESTER_IDS+=("$tester_id")

    ad_session_send "$tester_id" "$(cat <<EOF
You are Tester-${n}. You are testing branch ${branch} in this worktree.

Continuous test loop:
1. Wait for files to change (poll every 15s or watch for new commits).
2. Run the full test suite: go test ./... (or the project's equivalent).
3. If tests PASS → update the task in TODO.md to [x] and log:
   "Handoff to Orchestrator: PASS branch=${branch}"
4. If tests FAIL 3 consecutive times → mark [!] with 'priority: URGENT | needs-swarm',
   include the failure output, and log:
   "Handoff to Orchestrator: FAIL branch=${branch} — [summary]"
5. Then STOP.
EOF
)"
  done

  echo "  Waiting for coders (timeout: 900s)..."
  for cid in "${CODER_IDS[@]}"; do
    wait_session "$cid" 900 || echo "  WARNING: Coder $cid timed out"
  done

  echo "  Waiting for testers (timeout: 300s)..."
  for tid in "${TESTER_IDS[@]}"; do
    wait_session "$tid" 300 || echo "  WARNING: Tester $tid timed out"
  done
  echo "  Code+Test phase complete."

  # ── Stage 3: GATE — Check for failures, trigger swarm if needed ──
  echo ""
  echo "[3/4] Quality gate..."

  if has_urgent_tasks "$TODO_FILE"; then
    echo "  URGENT failures detected — escalating to swarm..."
    while IFS= read -r line; do
      local fail_branch
      fail_branch=$(echo "$line" | sed -n 's/.*branch:\s*\([^ |]*\).*/\1/p')
      if [[ -n "$fail_branch" ]]; then
        echo "  Triggering swarm for: $fail_branch"
        run_swarm "$fail_branch" "$project_root"
      fi
    done < <(grep '^\- \[!\]' "$TODO_FILE" || true)
  else
    echo "  All clear — no failures."
  fi

  # ── Stage 4: MERGE ──
  echo ""
  echo "[4/4] Merging..."

  for i in "${!CODER_IDS[@]}"; do
    local branch="${BRANCHES[$i]}"
    local cid="${CODER_IDS[$i]}"
    if grep -q "\[x\].*${branch}" "$TODO_FILE" 2>/dev/null; then
      echo "  Merging $branch..."
      ad_worktree_finish "$cid" || echo "  WARNING: merge failed for $cid"
    else
      echo "  Skipping $branch (not marked complete)"
    fi
  done

  echo ""
  echo "╔══════════════════════════════════════════════╗"
  echo "║            SERIAL MISSION COMPLETE           ║"
  echo "╚══════════════════════════════════════════════╝"
  echo "TODO.md : $TODO_FILE"
  echo "Review  : agent-deck  (open TUI)"
}

# ─── MODE: SWARM ─────────────────────────────────────────────────────
# 3x parallel debug → Analyzer picks best → Merge winner → Cleanup losers

run_swarm() {
  local failing_branch="$1"
  local project_root="$2"
  local swarm_count=3

  setup "$project_root"

  echo ""
  echo "┌──────────────────────────────────────────────┐"
  echo "│  SWARM DEBUG: $failing_branch"
  echo "│  Spawning $swarm_count parallel sessions...         │"
  echo "└──────────────────────────────────────────────┘"

  # Extract bug report from TODO.md
  local bug_report
  bug_report=$(grep -A10 '^\- \[!\]' "$TODO_FILE" 2>/dev/null | head -30 || echo "No bug report in TODO.md")

  # ── Spawn swarm agents ──
  declare -a SWARM_IDS=()
  local hypotheses=(
    "Root cause is a logic error in the core algorithm. Trace the data flow and fix the transformation."
    "Root cause is a missing edge case or boundary condition. Add guards and handle the untested path."
    "Root cause is a dependency or interface mismatch. Check types, signatures, and API contracts."
  )

  for i in $(seq 1 "$swarm_count"); do
    local sid
    sid=$(ad_add "$project_root" -t "Swarm-${i}" -c claude -g swarm \
      --worktree "${failing_branch}-swarm-${i}" --new-branch)
    SWARM_IDS+=("$sid")
    echo "  Swarm-${i}: $sid"

    ad_session_send "$sid" "$(cat <<EOF
You are Swarm-${i}, an independent debugger. Branch '$failing_branch' has a persistent test failure.

Bug report:
$bug_report

Your hypothesis: ${hypotheses[$((i-1))]}

Instructions:
1. Read the failing code and tests.
2. Apply a MINIMAL fix guided by your hypothesis.
3. Run the test suite to verify.
4. Commit with message: "swarm-${i}: [one-line explanation of fix]"
5. Log: "Handoff to Analyzer: Swarm-${i} fix committed."
6. STOP.
EOF
)"
  done

  echo "  Waiting for swarm agents (timeout: 600s)..."
  for sid in "${SWARM_IDS[@]}"; do
    wait_session "$sid" 600 || echo "  WARNING: $sid timed out"
  done

  # ── Collect diffs ──
  echo "  Collecting diffs..."
  declare -a DIFFS=()
  for sid in "${SWARM_IDS[@]}"; do
    local wt
    wt=$(worktree_path_for "$sid")
    if [[ -n "$wt" && -d "$wt" ]]; then
      DIFFS+=("$(extract_diffs "$wt")")
    else
      DIFFS+=("No diff available")
    fi
  done

  # ── Analyzer ──
  echo "  Launching Analyzer..."
  local analyzer_id
  analyzer_id=$(ad_add "$project_root" -t "Analyzer" -c claude -g swarm)

  ad_session_send "$analyzer_id" "$(cat <<EOF
You are the Swarm Analyzer. 3 independent agents attempted to fix a bug on branch '$failing_branch'.

Bug report:
$bug_report

=== Solution 1 (Swarm-1) ===
${DIFFS[0]:-No diff}

=== Solution 2 (Swarm-2) ===
${DIFFS[1]:-No diff}

=== Solution 3 (Swarm-3) ===
${DIFFS[2]:-No diff}

Analyze all three:
1. Rank by minimality, correctness, and test coverage.
2. Identify common patterns across solutions.
3. State your winner: BEST=1, BEST=2, or BEST=3
4. Write analysis to TODO.md under '## Swarm Analysis'.
5. Log: "Handoff to Orchestrator: Analysis complete. Winner: Swarm-N"
6. STOP.
EOF
)"

  wait_session "$analyzer_id" 300

  # ── Merge winner, cleanup losers ──
  local best
  best=$(grep -oP 'BEST=\K[0-9]+' "$TODO_FILE" 2>/dev/null | tail -1 || echo "1")
  best="${best:-1}"
  local best_idx=$((best - 1))

  echo "  Winner: Swarm-${best}"

  local best_sid="${SWARM_IDS[$best_idx]:-}"
  if [[ -n "$best_sid" ]]; then
    echo "  Merging Swarm-${best}..."
    ad_worktree_finish "$best_sid" || echo "  WARNING: merge failed"
  fi

  for i in "${!SWARM_IDS[@]}"; do
    if [[ $i -ne $best_idx ]]; then
      ad_worktree_cleanup "${SWARM_IDS[$i]}" || true
    fi
  done

  # Update the failed task to complete
  if command -v sed &>/dev/null; then
    sed -i.bak "s/\[!\]\(.*${failing_branch}\)/[x]\1/" "$TODO_FILE" 2>/dev/null && rm -f "${TODO_FILE}.bak"
  fi

  append_handoff_log "Swarm-Analyzer" "Orchestrator" \
    "Swarm debug complete. Winner: Swarm-${best}. Merged and cleaned up."

  echo ""
  echo "  Swarm debug complete."
}

# ─── Main dispatch ───────────────────────────────────────────────────

usage() {
  cat <<EOF
Usage:
  $(basename "$0") serial <mission-file> [project-root]
  $(basename "$0") swarm  <failing-branch> [project-root]

Modes:
  serial  Plan → Code+Test → Gate → Merge (escalates to swarm on failure)
  swarm   3x parallel debug → Analyze → Merge best solution

Environment:
  FLOX_ENV_DIR   Path to flox environment (default: ai-factory root)

Every agent session runs inside 'flox activate' to guarantee toolchain consistency.
EOF
  exit 1
}

MODE="${1:-}"
shift || true

case "$MODE" in
  serial)
    MISSION="${1:?Missing mission file. Run: $(basename "$0") serial <mission-file> [project-root]}"
    PROJECT="${2:-$FACTORY_ROOT}"
    require_flox
    run_serial "$MISSION" "$PROJECT"
    ;;
  swarm)
    BRANCH="${1:?Missing branch. Run: $(basename "$0") swarm <failing-branch> [project-root]}"
    PROJECT="${2:-$FACTORY_ROOT}"
    require_flox
    setup "$PROJECT"
    run_swarm "$BRANCH" "$PROJECT"
    ;;
  *)
    usage
    ;;
esac
