#!/usr/bin/env bash
# SessionStart -- ai-factory CLAUDE.md:
#   L232    every command runs inside `flox activate` -> one-line warning when
#           FLOX_ENV is empty (a warning, not a block, by user decision 2026-12-18;
#           bash-guard.sh still blocks env -i / unset FLOX_* escapes)
#   L13-14  read TODO.md completely before doing anything -> its contents go into
#           the session context (stdout), so the read cannot be skipped
#   L201    pull latest main before branching -> fetch origin main and warn when
#           origin/main is not an ancestor of HEAD
#
# The fetch talks to the real `origin` remote (it is what the rule asks for).
# It is bounded by a 15 s watchdog and GIT_TERMINAL_PROMPT=0 so it can never
# hang the session on a credential prompt.
#
# Fail mode: OPEN (advisory). Never blocks.
set -euo pipefail
HK_NAME=ai-factory/session-start
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hk_require_jq open
hk_read_input open

DIR="${CLAUDE_PROJECT_DIR:-${HK_CWD:-$PWD}}"
MAXLINES=400

chk_flox_env() {
  [ -z "${FLOX_ENV:-}" ] || return 0
  echo "ai-factory WARNING: FLOX_ENV is empty -- this session is not inside \`flox activate\` (CLAUDE.md L232); tools outside the Flox manifest may be on PATH. Restart it with \`flox activate -- claude\`."
}

chk_print_todo() {
  local f="${TODO_FILE:-$DIR/TODO.md}" n
  if [ ! -r "$f" ]; then
    echo "ai-factory: no TODO.md at $f. CLAUDE.md section 1: TODO.md is the single source of truth -- if this is an agent session, stop and report."
    return 0
  fi
  n=$(wc -l <"$f" | tr -d ' ')
  echo "=== $f -- CLAUDE.md section 1: read TODO.md completely before doing anything ==="
  head -n "$MAXLINES" "$f"
  [ "$n" -le "$MAXLINES" ] || echo "=== truncated at $MAXLINES of $n lines: Read $f for the rest ==="
  echo "=== end of TODO.md ==="
}

chk_main_fresh() {
  local root fp wp rc=0 head
  root=$(git -C "$DIR" rev-parse --show-toplevel 2>/dev/null) || return 0
  git -C "$root" remote get-url origin >/dev/null 2>&1 || return 0
  GIT_TERMINAL_PROMPT=0 git -C "$root" fetch --quiet origin main >/dev/null 2>&1 &
  fp=$!
  ( sleep 15; kill "$fp" 2>/dev/null ) >/dev/null 2>&1 &
  wp=$!
  wait "$fp" || rc=$?
  kill "$wp" 2>/dev/null || true
  wait "$wp" 2>/dev/null || true   # reap quietly: no "Terminated: 15" job notice on stderr
  [ "$rc" -eq 0 ] || echo "ai-factory WARNING: \`git fetch origin main\` failed or timed out (exit $rc); the check below uses the last-fetched origin/main."
  if ! git -C "$root" rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
    echo "ai-factory WARNING: no origin/main ref, so 'pull before starting' (CLAUDE.md L201) cannot be checked."
    return 0
  fi
  if ! git -C "$root" merge-base --is-ancestor origin/main HEAD 2>/dev/null; then
    head=$(git -C "$root" symbolic-ref --quiet --short HEAD 2>/dev/null) || head="detached HEAD"
    echo "ai-factory WARNING: origin/main ($(git -C "$root" rev-parse --short origin/main)) is not an ancestor of $head. CLAUDE.md L201: pull the latest main before branching -- tell the orchestrator before writing code on a stale base."
  fi
}

chk_flox_env
chk_print_todo
chk_main_fresh
exit 0
