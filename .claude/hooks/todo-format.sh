#!/usr/bin/env bash
# PostToolUse:Edit|MultiEdit|Write|Bash -- ai-factory CLAUDE.md L36/L191 and
# L172: TODO.md is parsed by the orchestrator (`grep '^\- \[ \]'`, `BEST=`), so
# its lines must keep the exact formats:
#   ## Tasks        - [ ] Title | branch: feature/x | description: ...   ([ ] [>] [x] [!])
#   ## Handoff Log  - **[<ISO-8601>]** From-Role → To-Role: <status> ...
# After an edit, every top-level `- ` line in those two sections that the edit
# introduced (for Bash writes: every such line) is checked; malformed lines are
# fed back to Claude (exit 2). The edit has already happened.
#
# Fail mode: OPEN (advisory). Missing jq, bad input or no TODO.md -> exit 0.
set -euo pipefail
HK_NAME=ai-factory/todo-format
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hk_require_jq open
hk_read_input open

TASK_RE='^- \[[ >x!]\] [^|]+ \| branch: [^ |]+ \| description: .+'
LOG_RE='^- \*\*\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|[+-][0-9]{2}:?[0-9]{2})\]\*\* [A-Za-z][A-Za-z0-9-]* → [A-Za-z][A-Za-z0-9-]*: .+'

TODO=""; NEW=""; ALL=0

on_cmd() {
  hk_mentions "$HK_SEG" 'TODO\.md' || return 0
  if hk_readonly && ! hk_redirects_to 'TODO\.md'; then return 0; fi
  local d; d=$(hk_effdir)
  if [ -n "${TODO_FILE:-}" ] && [ -f "$TODO_FILE" ]; then TODO="$TODO_FILE"
  elif [ -f "$d/TODO.md" ]; then TODO="$d/TODO.md"
  else TODO="${CLAUDE_PROJECT_DIR:-$d}/TODO.md"; fi
  ALL=1
}

chk_find_target() {
  case "$HK_TOOL" in
    Edit|MultiEdit|Write)
      [ "$(basename "$HK_FILE")" = TODO.md ] || return 0
      TODO=$(hk_abspath "$HK_FILE" "${HK_CWD:-${CLAUDE_PROJECT_DIR:-$PWD}}")
      NEW=$(hk_jq '[.tool_input.new_string?, .tool_input.content?, (.tool_input.edits[]?.new_string)] | map(select(. != null)) | join("\n")') ;;
    Bash)
      [ -n "$HK_CMD" ] && hk_each_simple_command on_cmd "$HK_CMD" ;;
  esac
  return 0
}

chk_line_formats() {
  local line section="" bad=""
  [ -f "$TODO" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in '## '*) section="${line#\#\# }"; section="${section%"${section##*[![:space:]]}"}"; continue ;; esac
    case "$line" in '- '*) ;; *) continue ;; esac
    case "$section" in
      Tasks) [[ $line =~ $TASK_RE ]] && continue ;;
      'Handoff Log') [[ $line =~ $LOG_RE ]] && continue ;;
      *) continue ;;
    esac
    if [ "$ALL" = 0 ]; then grep -qxF -- "$line" <<<"$NEW" || continue; fi
    bad="$bad  [$section] $line"$'\n'
  done <"$TODO"
  [ -n "$bad" ] || return 0
  printf '%s: %s has lines the orchestrator cannot parse:\n%sExpected formats (CLAUDE.md sections 4 and 5):\n  - [ ] Task title | branch: feature/short-name | description: One-line summary\n  - **[2026-02-16T10:45:00Z]** Coder-1 → Tester: READY branch=feature/auth\nFix these lines now.\n' "$HK_NAME" "$TODO" "$bad" >&2
  exit 2
}

chk_find_target
[ -n "$TODO" ] || exit 0
chk_line_formats
exit 0
