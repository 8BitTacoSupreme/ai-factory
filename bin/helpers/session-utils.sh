#!/usr/bin/env bash
# session-utils.sh — Session creation functions for the four agent roles
set -euo pipefail

# Create a planner session on the main branch (no worktree)
# Usage: create_planner <project-root>
create_planner() {
  local project_root="${1:-.}"
  agent-deck add "$project_root" \
    -t "Planner" \
    -c claude \
    -g planner
}

# Create a coder session with an isolated worktree
# Usage: create_coder <project-root> <branch-name> [number]
create_coder() {
  local project_root="${1:-.}"
  local branch="$2"
  local n="${3:-1}"
  agent-deck add "$project_root" \
    -t "Coder-${n}" \
    -c claude \
    -g coders \
    --worktree "$branch" \
    --new-branch
}

# Create a tester session pointing at a coder's worktree
# Usage: create_tester <worktree-path> [number]
create_tester() {
  local worktree_path="$1"
  local n="${2:-1}"
  agent-deck add "$worktree_path" \
    -t "Tester-${n}" \
    -c claude \
    -g testers
}

# Create N swarm sessions forked from a failing branch
# Usage: create_swarm <project-root> <base-branch> <count>
create_swarm() {
  local project_root="${1:-.}"
  local base_branch="$2"
  local count="${3:-3}"
  local sessions=()

  for i in $(seq 1 "$count"); do
    local sid
    sid=$(agent-deck add "$project_root" \
      -t "Swarm-${i}" \
      -c claude \
      -g swarm \
      --worktree "${base_branch}-swarm-${i}" \
      --new-branch)
    sessions+=("$sid")
  done
  printf '%s\n' "${sessions[@]}"
}

# Poll agent-deck status until a session goes idle or timeout
# Usage: wait_for_idle <session-id> <timeout-seconds>
wait_for_idle() {
  local session_id="$1"
  local timeout="${2:-600}"
  local elapsed=0
  local interval=5

  while (( elapsed < timeout )); do
    local status
    status=$(agent-deck status --json 2>/dev/null | jq -r \
      --arg sid "$session_id" \
      '.sessions[] | select(.id == $sid) | .status // "unknown"')

    if [[ "$status" == "idle" || "$status" == "exited" ]]; then
      echo "Session $session_id is $status after ${elapsed}s"
      return 0
    fi

    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  echo "TIMEOUT: Session $session_id still active after ${timeout}s" >&2
  return 1
}
