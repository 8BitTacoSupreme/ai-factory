#!/usr/bin/env bash
# handoff.sh — TODO.md read/write utilities for inter-agent communication
set -euo pipefail

TODO_FILE="${TODO_FILE:-TODO.md}"

# Parse pending tasks (unchecked items) from TODO.md
# Usage: read_pending_tasks [todo-file]
read_pending_tasks() {
  local file="${1:-$TODO_FILE}"
  if [[ ! -f "$file" ]]; then
    echo "No TODO.md found at $file" >&2
    return 1
  fi
  grep -n '^\- \[ \]' "$file" || true
}

# Parse in-progress tasks from TODO.md
# Usage: read_active_tasks [todo-file]
read_active_tasks() {
  local file="${1:-$TODO_FILE}"
  if [[ ! -f "$file" ]]; then
    echo "No TODO.md found at $file" >&2
    return 1
  fi
  grep -n '^\- \[>\]' "$file" || true
}

# Parse failed/blocked tasks from TODO.md
# Usage: read_blocked_tasks [todo-file]
read_blocked_tasks() {
  local file="${1:-$TODO_FILE}"
  if [[ ! -f "$file" ]]; then
    echo "No TODO.md found at $file" >&2
    return 1
  fi
  grep -n '^\- \[!\]' "$file" || true
}

# Append a timestamped handoff log entry to TODO.md
# Usage: append_handoff_log <from-role> <to-role> <message> [todo-file]
append_handoff_log() {
  local from="$1"
  local to="$2"
  local message="$3"
  local file="${4:-$TODO_FILE}"
  local timestamp
  timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

  # Ensure handoff log section exists
  if ! grep -q '## Handoff Log' "$file" 2>/dev/null; then
    printf '\n## Handoff Log\n\n' >> "$file"
  fi

  printf '- **[%s]** %s → %s: %s\n' "$timestamp" "$from" "$to" "$message" >> "$file"
}

# Check if any task is marked as URGENT
# Usage: has_urgent_tasks [todo-file]
has_urgent_tasks() {
  local file="${1:-$TODO_FILE}"
  grep -qi 'priority: URGENT' "$file" 2>/dev/null
}

# Extract git diff from a worktree against main
# Usage: extract_diffs <worktree-path>
extract_diffs() {
  local worktree_path="$1"
  git -C "$worktree_path" diff main 2>/dev/null || \
    git -C "$worktree_path" diff HEAD~1 2>/dev/null || \
    echo "No diff available for $worktree_path"
}
