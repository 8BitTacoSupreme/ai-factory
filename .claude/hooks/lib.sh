# lib.sh -- shared helpers for this repo's Claude Code hooks. Sourced, never executed.
#
# Why a tokenizer and not a regex over the raw command: the 2026-12-17 audit
# (~/.claude/audits/hard-rules-2026-12-17/hard-rules.md section 0) proved that
# prefix deny rules miss `git -C dir push`, `git -c k=v push`, `--git-dir=`,
# trailing or bundled flags and alternate spellings. These hooks split the
# command into simple commands (quote-aware, including $(...), backticks,
# heredoc bodies and `bash -c '...'`), strip env assignments and wrappers
# (env, command, xargs, nohup, ...), then look at the program and its arguments.
#
# Limits, stated rather than hidden: a command assembled at runtime ($VAR,
# eval of a variable), a git or shell alias, or a script on disk that runs the
# banned command is invisible to any PreToolUse hook. These hooks are a stronger
# speed bump than a deny rule, not a guarantee.
#
# Bash 3.2 compatible (macOS /bin/bash): no associative arrays, no mapfile, and
# every array read is guarded for `set -u`.

HK_NAME=${HK_NAME:-hook}

# Quote-aware splitter: prints one simple command per line with quoting removed.
# Boundaries: ; & | newline ( ) $( and backticks. Heredoc bodies are appended to
# the command that opened them, so `python3 - <<EOF ... EOF` carries its body.
HK_AWK_SPLIT='
function emit() { gsub(/^[ \t]+/, "", seg); gsub(/[ \t]+$/, "", seg); if (seg != "") print seg; seg = "" }
BEGIN { RS = "\001" }
{
  s = $0; n = length(s); seg = ""; sq = 0; dq = 0; depth = 0; nhd = 0; i = 1
  while (i <= n) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (sq) { if (c == "\047") sq = 0; else seg = seg (c == "\n" ? " " : c); i++; continue }
    if (c == "\\") { if (nx != "\n") seg = seg nx; i += 2; continue }
    if (dq) {
      if (c == "\"") { dq = 0; i++; continue }
      if (c == "$" && nx == "(") { emit(); stk[++depth] = "dq"; dq = 0; i += 2; continue }
      if (c == "`") { emit(); i++; continue }
      seg = seg (c == "\n" ? " " : c); i++; continue
    }
    if (c == "\047") { sq = 1; i++; continue }
    if (c == "\"") { dq = 1; i++; continue }
    if (c == "#" && (seg == "" || substr(seg, length(seg), 1) ~ /[ \t]/)) { while (i <= n && substr(s, i, 1) != "\n") i++; continue }
    if (c == "`") { emit(); i++; continue }
    if (c == "(") { emit(); stk[++depth] = "u"; i++; continue }
    if (c == ")") { emit(); if (depth > 0) { if (stk[depth] == "dq") dq = 1; depth-- } i++; continue }
    if (c == "<" && nx == "<") {
      if (substr(s, i + 2, 1) == "<") { seg = seg "<<<"; i += 3; continue }
      j = i + 2; strip = 0
      if (substr(s, j, 1) == "-") { strip = 1; j++ }
      while (substr(s, j, 1) == " " || substr(s, j, 1) == "\t") j++
      q = substr(s, j, 1); if (q == "\047" || q == "\"") j++; else q = ""
      d = ""
      if (substr(s, j, 1) ~ /[A-Za-z_]/) { while (j <= n && substr(s, j, 1) ~ /[A-Za-z0-9_]/) { d = d substr(s, j, 1); j++ } }
      if (d != "") { if (q != "" && substr(s, j, 1) == q) j++; hd[++nhd] = d; hs[nhd] = strip; seg = seg " <<" d; i = j; continue }
      seg = seg "<<"; i += 2; continue
    }
    if (c == "\n") {
      i++
      if (nhd > 0) {
        for (h = 1; h <= nhd; h++) {
          while (i <= n) {
            e = index(substr(s, i), "\n")
            if (e == 0) { line = substr(s, i); i = n + 1 } else { line = substr(s, i, e - 1); i += e }
            chk = line; if (hs[h]) sub(/^\t+/, "", chk)
            if (chk == hd[h]) break
            seg = seg " " line
          }
        }
        nhd = 0
      }
      emit(); continue
    }
    if (c == ";" || c == "&" || c == "|") { emit(); i++; continue }
    seg = seg c; i++
  }
  emit()
}'

# hk_require_jq closed|open -- closed: block when jq is missing; open: allow.
hk_require_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  if [ "${1:-closed}" = closed ]; then
    printf '%s: jq not found on PATH -- failing closed (blocking): this guard cannot read its input.\n' "$HK_NAME" >&2
    exit 2
  fi
  exit 0
}

hk_jq() { printf '%s' "$HK_INPUT" | jq -r "$1"; }

# hk_read_input closed|open -- reads hook JSON from stdin into HK_* variables.
hk_read_input() {
  HK_INPUT=$(cat)
  if ! printf '%s' "$HK_INPUT" | jq -e . >/dev/null 2>&1; then
    if [ "${1:-closed}" = closed ]; then
      printf '%s: hook input is not JSON -- failing closed (blocking).\n' "$HK_NAME" >&2
      exit 2
    fi
    exit 0
  fi
  HK_TOOL=$(hk_jq '.tool_name // empty')
  HK_CMD=$(hk_jq '.tool_input.command // empty')
  HK_FILE=$(hk_jq '.tool_input.file_path // .tool_input.notebook_path // empty')
  HK_CWD=$(hk_jq '.cwd // empty')
  HK_TRANSCRIPT=$(hk_jq '.transcript_path // empty')
}

hk_block() { printf '%s: BLOCKED -- %s\n' "$HK_NAME" "$*" >&2; exit 2; }

hk_ask() {
  jq -n --arg r "$HK_NAME: $*" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}'
  exit 0
}

# hk_unwrap SEGMENT -- sets HK_W (words with env assignments and wrappers
# stripped), HK_PROG (basename of HK_W[0]), HK_ENV (stripped VAR=val words) and
# HK_INNER (non-empty when the segment is `bash -c STR`, `eval STR`,
# `env -S STR` or `flox activate -- CMD`: the command text to re-split).
hk_unwrap() {
  local seg="$1" i=0 n w0 j
  local -a w=()
  HK_W=(); HK_PROG=""; HK_ENV=""; HK_INNER=""
  read -r -a w <<<"$seg" || true
  n=${#w[@]}
  while [ "$i" -lt "$n" ]; do
    w0="${w[$i]}"
    case "$w0" in
      [A-Za-z_]*=*) HK_ENV="$HK_ENV $w0"; i=$((i+1)); continue ;;
      command|builtin|exec|nohup|time|noglob|then|do|else|elif|if|while|until|'!'|'{'|'}'|caffeinate) i=$((i+1)); continue ;;
      env)
        i=$((i+1))
        while [ "$i" -lt "$n" ]; do
          case "${w[$i]}" in
            -S|--split-string) HK_INNER="${w[*]:$((i+1))}"; return 0 ;;
            -u|--unset|-C|--chdir|-P) i=$((i+2)) ;;
            -*) i=$((i+1)) ;;
            [A-Za-z_]*=*) HK_ENV="$HK_ENV ${w[$i]}"; i=$((i+1)) ;;
            *) break ;;
          esac
        done
        continue ;;
      nice|watch|stdbuf|ionice|chrt|taskset)
        i=$((i+1))
        while [ "$i" -lt "$n" ]; do
          case "${w[$i]}" in -n|-p|-c) i=$((i+2)) ;; -*) i=$((i+1)) ;; *) break ;; esac
        done
        continue ;;
      timeout|gtimeout)
        i=$((i+1))
        while [ "$i" -lt "$n" ]; do
          case "${w[$i]}" in -s|-k|--signal|--kill-after) i=$((i+2)) ;; -*) i=$((i+1)) ;; *) break ;; esac
        done
        i=$((i+1)); continue ;;
      sudo|doas)
        i=$((i+1))
        while [ "$i" -lt "$n" ]; do
          case "${w[$i]}" in -u|-g|-C|-D|-h|-p|-r|-t|-U) i=$((i+2)) ;; -*) i=$((i+1)) ;; *) break ;; esac
        done
        continue ;;
      xargs)
        i=$((i+1))
        while [ "$i" -lt "$n" ]; do
          case "${w[$i]}" in -I|-J|-L|-n|-P|-R|-s|-S|-d|-E|-a) i=$((i+2)) ;; -*) i=$((i+1)) ;; *) break ;; esac
        done
        continue ;;
      eval) HK_INNER="${w[*]:$((i+1))}"; return 0 ;;
    esac
    case "${w0##*/}" in
      bash|sh|zsh|dash|ksh|mksh|fish)
        j=$((i+1))
        while [ "$j" -lt "$n" ]; do
          case "${w[$j]}" in
            -c|-[!-]*c*) HK_INNER="${w[*]:$((j+1))}"; return 0 ;;
            -o|+o|-O|+O|--rcfile|--init-file) j=$((j+2)) ;;
            -*) j=$((j+1)) ;;
            *) break ;;
          esac
        done ;;
      flox)
        if [ "${w[$((i+1))]:-}" = activate ]; then
          j=$((i+2))
          while [ "$j" -lt "$n" ]; do
            case "${w[$j]}" in
              --) HK_INNER="${w[*]:$((j+1))}"; return 0 ;;
              -c|--command) HK_INNER="${w[*]:$((j+1))}"; return 0 ;;
              -d|--dir|-r|--remote|-m|--mode) j=$((j+2)) ;;
              *) j=$((j+1)) ;;
            esac
          done
        fi ;;
    esac
    break
  done
  if [ "$i" -lt "$n" ]; then
    HK_W=("${w[@]:$i}")
    HK_PROG="${HK_W[0]##*/}"
  fi
  return 0
}

# hk_each_simple_command CALLBACK COMMAND -- runs CALLBACK once per simple
# command with HK_SEG, HK_W, HK_PROG, HK_ENV set. Tracks `cd DIR` in HK_CDDIR.
hk_each_simple_command() {
  local cb="$1" text="$2" depth="${3:-0}" segs seg inner
  [ "$depth" -eq 0 ] && HK_CDDIR=""
  segs=$(printf '%s\n' "$text" | awk "$HK_AWK_SPLIT") || hk_block "the command splitter failed; refusing to guess what this command runs"
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    hk_unwrap "$seg"
    if [ -n "$HK_INNER" ]; then
      if [ "$depth" -lt 4 ]; then
        inner="$HK_INNER"
        hk_each_simple_command "$cb" "$inner" $((depth+1))
        continue
      fi
      hk_block "command nesting deeper than 4 levels; refusing to guess what it runs"
    fi
    [ "${#HK_W[@]}" -gt 0 ] || continue
    [ "$HK_PROG" = cd ] && HK_CDDIR="${HK_W[1]:-}"
    HK_SEG="$seg"
    "$cb"
  done <<EOF
$segs
EOF
}

# hk_git_parse -- if HK_W is a git invocation: sets HK_GITSUB, HK_GITARGS,
# HK_GITC (values of -c), HK_GITDIR (last -C); returns 1 otherwise.
hk_git_parse() {
  local n=${#HK_W[@]} i=1
  [ "$n" -gt 0 ] && [ "$HK_PROG" = git ] || return 1
  HK_GITC=(); HK_GITDIR=""; HK_GITSUB=""; HK_GITARGS=()
  while [ "$i" -lt "$n" ]; do
    case "${HK_W[$i]}" in
      -C) HK_GITDIR="${HK_W[$((i+1))]:-}"; i=$((i+2)) ;;
      -c) HK_GITC+=("${HK_W[$((i+1))]:-}"); i=$((i+2)) ;;
      --git-dir|--work-tree|--namespace|--super-prefix|--config-env) i=$((i+2)) ;;
      -*) i=$((i+1)) ;;
      *) break ;;
    esac
  done
  HK_GITSUB="${HK_W[$i]:-}"
  if [ $((i+1)) -lt "$n" ]; then HK_GITARGS=("${HK_W[@]:$((i+1))}"); fi
  return 0
}

# hk_has_word WORD... -- true if any HK_W word equals one of the arguments.
hk_has_word() {
  local x y
  for x in "${HK_W[@]}"; do
    for y in "$@"; do [ "$x" = "$y" ] && return 0; done
  done
  return 1
}

# hk_mentions TEXT ERE -- true if TEXT names ERE as a whole path component
# (a filename character on either side means it is a different name).
hk_mentions() {
  local re="(^|[^A-Za-z0-9_.-])($2)(\$|[^A-Za-z0-9_.-])"
  [[ $1 =~ $re ]]
}

# hk_redirects_to ERE -- true if HK_SEG redirects output (> >> >| &>) into ERE.
hk_redirects_to() {
  local s="$HK_SEG" re='>[>|]?[[:space:]]*([^[:space:]<>]*)'
  while [[ $s =~ $re ]]; do
    hk_mentions "${BASH_REMATCH[1]}" "$1" && return 0
    s="${s#*"${BASH_REMATCH[0]}"}"
    [ -n "${BASH_REMATCH[0]}" ] || break
  done
  return 1
}

# hk_readonly -- true if HK_W's program cannot write a file named in its
# arguments (output redirection is checked separately by hk_redirects_to).
# Interpreters, sed, awk, perl, cp, mv, tee and editors are deliberately absent.
hk_readonly() {
  local a
  case "$HK_PROG" in
    cat|less|more|head|tail|wc|grep|egrep|fgrep|rg|ag|diff|cmp|ls|stat|file|shasum|sha1sum|sha256sum|md5|md5sum|cksum|nl|xxd|hexdump|od|strings|echo|printf|test|'['|'[['|realpath|readlink|dirname|basename|true|false|cd|pwd|jq)
      return 0 ;;
    git)
      hk_git_parse || return 1
      case "$HK_GITSUB" in
        log|diff|show|blame|status|ls-files|grep|cat-file|add|commit|check-ignore|rev-parse|shortlog|ls-tree|annotate|whatchanged|describe|rev-list)
          for a in ${HK_GITARGS[@]+"${HK_GITARGS[@]}"}; do
            case "$a" in --output|--output=*|-o) return 1 ;; esac
          done
          return 0 ;;
      esac
      return 1 ;;
    find)
      for a in "${HK_W[@]}"; do
        case "$a" in -delete|-exec|-execdir|-ok|-okdir|-fprint|-fprint0|-fprintf|-fls) return 1 ;; esac
      done
      return 0 ;;
  esac
  return 1
}

# hk_abspath PATH BASE -- PATH made absolute against BASE and normalised
# lexically (. and .. collapsed; symlinks are not resolved).
hk_abspath() {
  local p="$1" out="" seg IFS=/
  case "$p" in
    /*) ;;
    '~'|'~/'*) p="$HOME${p#\~}" ;;
    *) p="$2/$p" ;;
  esac
  set -f
  for seg in $p; do
    case "$seg" in ''|.) ;; ..) out="${out%/*}" ;; *) out="$out/$seg" ;; esac
  done
  set +f
  printf '%s' "${out:-/}"
}

# hk_effdir -- the directory the current simple command runs in: the hook's cwd,
# moved by the last `cd` seen earlier in the same command line.
hk_effdir() {
  local d="${HK_CWD:-${CLAUDE_PROJECT_DIR:-$PWD}}"
  [ -n "${HK_CDDIR:-}" ] && d=$(hk_abspath "$HK_CDDIR" "$d")
  printf '%s' "$d"
}

# hk_transcript_tool_inputs TOOLNAME -- prints each input (compact JSON) of a
# tool_use named TOOLNAME in this session's transcript. Empty if unreadable.
hk_transcript_tool_inputs() {
  [ -n "${HK_TRANSCRIPT:-}" ] && [ -r "$HK_TRANSCRIPT" ] || return 0
  jq -c --arg t "$1" 'select(.type=="assistant") | .message.content[]? | select(type=="object" and .type=="tool_use" and .name==$t) | .input' "$HK_TRANSCRIPT" 2>/dev/null || true
}
