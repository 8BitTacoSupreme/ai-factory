#!/usr/bin/env bash
# Stop -- ai-factory CLAUDE.md L229: communicate only via TODO.md; no stray
# files. When the session stops with untracked files in the work tree, shows a
# warning listing them (systemMessage). It never blocks: an untracked file may
# be new source the agent has not committed yet, and only a human can tell.
# TODO.md is gitignored, so it never appears here.
#
# Fail mode: OPEN (advisory).
set -euo pipefail
HK_NAME=ai-factory/stop-untracked
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hk_require_jq open
hk_read_input open

DIR="${HK_CWD:-${CLAUDE_PROJECT_DIR:-$PWD}}"

chk_untracked() {
  local st line list="" n=0
  st=$(git -C "$DIR" status --porcelain --untracked-files=all 2>/dev/null) || return 0
  while IFS= read -r line; do
    case "$line" in '?? '*) n=$((n+1)); [ "$n" -le 20 ] && list="$list  ${line#?? }"$'\n' ;; esac
  done <<<"$st"
  [ "$n" -gt 0 ] || return 0
  [ "$n" -le 20 ] || list="$list  ... and $((n-20)) more"$'\n'
  jq -n --arg m "ai-factory: $n untracked file(s) at stop. CLAUDE.md L229: communicate only via TODO.md, no stray files. Commit them if they are task source; otherwise remove them:
$list" '{systemMessage:$m}'
}

chk_untracked
exit 0
