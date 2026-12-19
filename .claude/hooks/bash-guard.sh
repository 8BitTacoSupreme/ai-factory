#!/usr/bin/env bash
# PreToolUse:Bash -- ai-factory protocol (CLAUDE.md), the rules that bind EVERY
# role and can be checked from the command line alone:
#   L232            don't break out of `flox activate` (no env -i / env - / unset FLOX_*).
#                   An empty FLOX_ENV is NOT blocked here: by user decision
#                   (2026-12-18) session-start.sh warns once per session instead.
#   L7              no package installs, no PATH changes, no tools outside the manifest
#   L69,114,199     never merge -- the orchestrator merges via agent-deck worktree finish
#   L80,114,138,200 stay on your branch -- no checkout/switch to another branch
#   L62,198 (+L130) conventional commit messages (swarm agents: `swarm-N: ...`)
#   L82,227         do not modify CLAUDE.md
#
# Backs the deny rules in .claude/settings.json, which the 2026-12-17 audit
# (section 0) showed are bypassed by `pip3`, `python3 -m pip`, `npm add`/`npm i`,
# `npm --prefix x install`, `go -C dir install`, `git -C`/`-c`, `git pull`, and
# python/perl writes.
#
# Role-scoped rules (Planner, Coder, Tester, Swarm, Analyzer) are NOT enforced
# here: a project hook cannot tell which role a session is. See the rollout
# report for the mechanism (agent-deck per-role --settings, or an AGENT_ROLE env var).
#
# Fail mode: CLOSED. Missing jq or non-JSON input blocks the command.
set -euo pipefail
HK_NAME=ai-factory/bash-guard
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
hk_require_jq closed
hk_read_input closed
[ "$HK_TOOL" = Bash ] || exit 0
[ -n "$HK_CMD" ] || exit 0

CONV_RE='^((feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([^)]+\))?!?: .+|swarm-[0-9]+: .+)$'
ENVI_RE='(^|[[:space:]/;&|(])env([[:space:]]+-[A-Za-z0-9]*|[[:space:]]+--[a-z-]+(=[^[:space:]]*)?)*[[:space:]]+(-[A-Za-z]*i[A-Za-z]*|--ignore-environment|-)([[:space:]]|$)'
PATHENV_RE='[[:space:]](PATH|path)\+?='
PATHARG_RE='^(PATH|path)\+?='
ACTIVATE_RE='(^|/)activate([._-][A-Za-z]*)?$'
HEREDOC_MSG_RE='(-[A-Za-z]*m|--message|-F|--file)[=[:space:]].*<<'
MSG_RE="(^|[[:space:]])(-[A-Za-z]*m|--message)(=|[[:space:]]+)?(\"([^\"]*)\"|'([^']*)'|([^[:space:]\"']+))"
FILE_RE='(^|[[:space:]])(-F|--file)(=|[[:space:]]+)([^[:space:]]+)'
SAW_COMMIT=0; COMMIT_SKIP=0; COMMIT_DIR=""

# --- L232: don't break out of flox (empty FLOX_ENV is session-start.sh's warning) --
chk_inside_flox() {
  if [[ $HK_CMD =~ $ENVI_RE ]]; then
    hk_block "\`env -i\` clears the Flox environment -- that is breaking out of flox activate (CLAUDE.md L232)."
  fi
  return 0
}

# --- L7: PATH changes, including bare assignments the callback never sees -----
path_in_env() { [[ " $HK_ENV" =~ $PATHENV_RE ]]; }
scan_path_assign() {  # scan_path_assign TEXT DEPTH
  local seg segs
  segs=$(printf '%s\n' "$1" | awk "$HK_AWK_SPLIT") || hk_block "the command splitter failed; refusing to guess what this command runs"
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    hk_unwrap "$seg"
    path_in_env && hk_block "this command changes PATH (CLAUDE.md L7: do not modify PATH; use only tools in the Flox manifest)."
    if [ -n "$HK_INNER" ] && [ "$2" -lt 4 ]; then scan_path_assign "$HK_INNER" $(( $2 + 1 )); fi
  done <<EOF
$segs
EOF
  return 0
}

chk_path_change() {
  local a
  case "$HK_PROG" in
    export|declare|typeset|readonly|local)
      for a in "${HK_W[@]:1}"; do
        [[ $a =~ $PATHARG_RE ]] && hk_block "\`$HK_PROG $a\` changes PATH (CLAUDE.md L7)."
      done ;;
    brew) [ "${HK_W[1]:-}" = shellenv ] && hk_block "\`brew shellenv\` rewrites PATH (CLAUDE.md L7)." ;;
    source|.)
      [[ ${HK_W[1]:-} =~ $ACTIVATE_RE ]] && hk_block "sourcing ${HK_W[1]} changes PATH / the active environment (CLAUDE.md L7)." ;;
    nvm) case "${HK_W[1]:-}" in use|install) hk_block "\`nvm ${HK_W[1]}\` switches the toolchain outside the Flox manifest (CLAUDE.md L7)." ;; esac ;;
    conda|mamba|micromamba) [ "${HK_W[1]:-}" = activate ] && hk_block "\`$HK_PROG activate\` changes PATH (CLAUDE.md L7)." ;;
    pyenv) case "${HK_W[1]:-}" in shell|local|global) hk_block "\`pyenv ${HK_W[1]}\` switches the toolchain outside the Flox manifest (CLAUDE.md L7)." ;; esac ;;
    unset) for a in "${HK_W[@]:1}"; do case "$a" in PATH|FLOX_ENV|FLOX_*) hk_block "\`unset $a\` breaks the Flox environment (CLAUDE.md L7, L232)." ;; esac; done ;;
  esac
  return 0
}

# --- L7: package installs -------------------------------------------------------
# first_positional / positional_count over HK_W[1..], skipping options that take a value.
pm_parse() {
  local i=1 n=${#HK_W[@]} w
  PM_SUB=""; PM_POS=0; PM_GLOBAL=0
  while [ "$i" -lt "$n" ]; do
    w="${HK_W[$i]}"
    case "$w" in
      --prefix|--dir|--cwd|-C|-w|--workspace|--loglevel|--registry|--cache|--userconfig|--tag|--filter) i=$((i+2)); continue ;;
      -g|--global|--location=global) PM_GLOBAL=1 ;;
      -*) ;;
      *) if [ -z "$PM_SUB" ]; then PM_SUB="$w"; else PM_POS=$((PM_POS+1)); fi ;;
    esac
    i=$((i+1))
  done
}

chk_installs() {
  local msg="installs packages (CLAUDE.md L7: do not install packages; if a tool is missing, STOP and report ENV_MISSING <tool>)" i n
  case "$HK_PROG" in
    pip|pip3|pip3.*|pip2|pipx)
      hk_has_word install && hk_block "\`$HK_PROG install\` $msg" ;;
    python|python2|python3|python3.*)
      n=${#HK_W[@]}; i=1
      while [ "$i" -lt "$n" ]; do
        if [ "${HK_W[$i]}" = -m ]; then
          case "${HK_W[$((i+1))]:-}" in
            pip|pip3|pipx) hk_has_word install && hk_block "\`$HK_PROG -m ${HK_W[$((i+1))]} install\` $msg" ;;
            ensurepip) hk_block "\`$HK_PROG -m ensurepip\` $msg" ;;
          esac
        fi
        i=$((i+1))
      done ;;
    uv)
      case "${HK_W[1]:-}:${HK_W[2]:-}" in
        pip:install|add:*|tool:install) hk_block "\`uv ${HK_W[1]} ${HK_W[2]:-}\` $msg" ;;
      esac ;;
    npm|pnpm|yarn|bun)
      pm_parse
      [ "$HK_PROG" = yarn ] && [ "$PM_SUB" = global ] && hk_block "\`yarn global\` $msg"
      case "$PM_SUB" in
        install|i|in|ins|inst|insta|instal|isnt|isnta|isntal|isntall|add|a)
          if [ "$PM_POS" -gt 0 ] || [ "$PM_GLOBAL" = 1 ]; then hk_block "\`$HK_PROG $PM_SUB\` with packages $msg"; fi ;;
      esac ;;
    brew)
      case "${HK_W[1]:-}" in install|reinstall|upgrade|bundle) hk_block "\`brew ${HK_W[1]}\` $msg" ;; esac ;;
    flox)
      case "${HK_W[1]:-}" in install|i|upgrade) hk_block "\`flox ${HK_W[1]}\` changes the Flox manifest -- $msg" ;; esac ;;
    go)
      n=${#HK_W[@]}; i=1
      while [ "$i" -lt "$n" ]; do
        case "${HK_W[$i]}" in -C) i=$((i+2)) ;; -*) i=$((i+1)) ;; *) break ;; esac
      done
      [ "${HK_W[$i]:-}" = install ] && hk_block "\`go install\` $msg" ;;
    cargo|gem|apt|apt-get|port|mas)
      [ "${HK_W[1]:-}" = install ] && hk_block "\`$HK_PROG install\` $msg" ;;
    nix)
      [ "${HK_W[1]:-}" = profile ] && case "${HK_W[2]:-}" in install|add) hk_block "\`nix profile ${HK_W[2]}\` $msg" ;; esac ;;
    nix-env)
      for i in "${HK_W[@]:1}"; do case "$i" in -i|-iA|--install|-i*) hk_block "\`nix-env $i\` $msg" ;; esac; done ;;
  esac
  return 0
}

# --- L69/114/199 never merge; L80/114/138/200 stay on your branch --------------
git_dir_of_seg() {
  local d; d=$(hk_effdir)
  [ -n "${HK_GITDIR:-}" ] && d=$(hk_abspath "$HK_GITDIR" "$d")
  printf '%s' "$d"
}

chk_git_merge() {
  local c
  if [ "$HK_PROG" = agent-deck ] && [ "${HK_W[1]:-}" = worktree ] && [ "${HK_W[2]:-}" = finish ]; then
    hk_block "\`agent-deck worktree finish\` merges -- only the orchestrator merges (CLAUDE.md L69)."
  fi
  hk_git_parse || return 0
  for c in ${HK_GITC[@]+"${HK_GITC[@]}"}; do
    case "$c" in alias.*|ALIAS.*|Alias.*) hk_block "\`git -c $c\` defines an alias on the fly, which can run merge/checkout past this guard." ;; esac
  done
  case "$HK_GITSUB" in
    merge)
      hk_has_word --abort --quit && return 0
      hk_block "agents never merge -- the orchestrator merges via \`agent-deck worktree finish\` (CLAUDE.md L69, L199)." ;;
    pull)
      hk_has_word --ff-only --rebase -r --rebase=true --rebase=merges --rebase=interactive && return 0
      for c in ${HK_GITC[@]+"${HK_GITC[@]}"}; do
        case "$c" in pull.rebase=true|pull.rebase=merges|pull.ff=only) return 0 ;; esac
      done
      hk_block "\`git pull\` without --ff-only or --rebase creates a merge commit; agents never merge (CLAUDE.md L69). Use \`git pull --ff-only\` or \`git pull --rebase\`." ;;
  esac
  return 0
}

chk_git_branch() {
  local a gd cur target="" npos=0 dashdash=0
  hk_git_parse || return 0
  case "$HK_GITSUB" in checkout|switch) ;; *) return 0 ;; esac
  gd=$(git_dir_of_seg)
  cur=$(git -C "$gd" symbolic-ref --quiet --short HEAD 2>/dev/null) || cur=""
  for a in ${HK_GITARGS[@]+"${HK_GITARGS[@]}"}; do
    if [ "$dashdash" = 1 ]; then continue; fi
    case "$a" in
      --) dashdash=1 ;;
      -b|-B|-c|-C|--create|--force-create|--orphan|--orphan=*)
        hk_block "\`git $HK_GITSUB $a\` creates or switches to a new branch; stay on your assigned branch (CLAUDE.md L80, L200)." ;;
      --detach|-d) hk_block "\`git $HK_GITSUB $a\` leaves your branch (CLAUDE.md L80)." ;;
      -) hk_block "\`git $HK_GITSUB -\` switches to the previous branch (CLAUDE.md L80)." ;;
      -*) ;;
      *) npos=$((npos+1)); [ -n "$target" ] || target="$a" ;;
    esac
  done
  [ -n "$target" ] || return 0
  [ "$target" = "$cur" ] && return 0
  if [ "$HK_GITSUB" = checkout ]; then
    [ "$dashdash" = 1 ] && return 0          # git checkout [<tree-ish>] -- <paths>: restores files
    [ "$npos" -ge 2 ] && return 0            # git checkout <tree-ish> <paths>
    [ "$target" = HEAD ] && return 0
    git -C "$gd" rev-parse --verify --quiet "$target^{commit}" >/dev/null 2>&1 || return 0   # a path, not a ref
  fi
  hk_block "\`git $HK_GITSUB $target\` leaves your branch (${cur:-detached}). Stay on your assigned branch; never check out other branches or main (CLAUDE.md L80, L114, L138, L200)."
}

# --- L62/198/130 commit messages ------------------------------------------------
note_commit() {
  hk_git_parse || return 0
  [ "$HK_GITSUB" = commit ] || return 0
  SAW_COMMIT=1; COMMIT_DIR=$(git_dir_of_seg)
  local a
  for a in ${HK_GITARGS[@]+"${HK_GITARGS[@]}"}; do
    case "$a" in
      --no-edit|-C|-c|--reuse-message|--reuse-message=*|--reedit-message|--reedit-message=*|--fixup|--fixup=*|--squash|--squash=*) COMMIT_SKIP=1 ;;
    esac
  done
  return 0
}

# Prints the commit subject from the raw command, or nothing if it cannot be seen
# (editor, reused message, unreadable -F file).
commit_subject() {
  local rest="${HK_CMD#*commit}" first body f
  first="${rest%%$'\n'*}"
  if [[ $first =~ $HEREDOC_MSG_RE ]]; then
    body="${rest#*$'\n'}"
    while IFS= read -r f; do
      f="${f#"${f%%[![:space:]]*}"}"
      [ -n "$f" ] && { printf '%s' "$f"; return 0; }
    done <<<"$body"
    return 0
  fi
  if [[ $rest =~ $MSG_RE ]]; then
    body="${BASH_REMATCH[5]}${BASH_REMATCH[6]}${BASH_REMATCH[7]}"
    printf '%s' "${body%%$'\n'*}"; return 0
  fi
  if [[ $rest =~ $FILE_RE ]]; then
    f="${BASH_REMATCH[4]}"; f="${f//\"/}"; f="${f//\'/}"
    f=$(hk_abspath "$f" "${COMMIT_DIR:-$PWD}")
    [ -r "$f" ] && head -n 1 "$f"
  fi
  return 0
}

chk_commit_message() {
  local subj
  [ "$SAW_COMMIT" = 1 ] && [ "$COMMIT_SKIP" = 0 ] || return 0
  subj=$(commit_subject)
  subj="${subj%$'\r'}"
  [ -n "$subj" ] || return 0
  [[ $subj =~ $CONV_RE ]] && return 0
  hk_block "commit subject \"$subj\" is not a conventional commit (CLAUDE.md L62, L198): use type(scope)?: summary with type one of feat fix docs style refactor perf test build ci chore revert -- or \`swarm-N: <one line>\` for swarm agents (L130)."
}

# --- L82/227 CLAUDE.md is read-only ---------------------------------------------
chk_claude_md() {
  hk_mentions "$HK_SEG" 'CLAUDE\.md' || return 0
  if hk_readonly; then
    hk_redirects_to 'CLAUDE\.md' || return 0
  elif [ "$HK_PROG" = cp ]; then
    hk_mentions "${HK_W[$((${#HK_W[@]}-1))]}" 'CLAUDE\.md' || return 0
  fi
  hk_block "this command can modify CLAUDE.md. The protocol file is read-only for every agent (CLAUDE.md L82, L227)."
}

on_cmd() {
  chk_path_change
  chk_installs
  chk_git_merge
  chk_git_branch
  note_commit
  chk_claude_md
}

chk_inside_flox
scan_path_assign "$HK_CMD" 0
hk_each_simple_command on_cmd "$HK_CMD"
chk_commit_message
exit 0
