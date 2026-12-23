#!/bin/sh
set -f

mode=claude
if [ "${1:-}" = "--antigravity" ]; then
  mode=antigravity
fi

pass() {
  if [ "$mode" = "antigravity" ]; then
    printf '%s\n' '{"decision":"allow"}'
  fi
  exit 0
}

# Read the complete JSON (including pretty-printed events) without spawning cat.
input=
while IFS= read -r line || [ -n "$line" ]; do
  input="$input$line
"
done

ask_static() {
  if [ "$mode" = "antigravity" ]; then
    printf '%s\n' '{"decision":"force_ask","reason":"push 명령을 안전하게 검증할 수 없어 확인이 필요합니다(jq 오류 또는 미설치)."}'
  else
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"push 명령을 안전하게 검증할 수 없어 확인이 필요합니다(jq 오류 또는 미설치)."}}'
  fi
  exit 0
}

ask() {
  if [ "$mode" = "antigravity" ]; then
    jq -cn --arg r "$1" '{decision:"force_ask",reason:$r}' || ask_static
  else
    jq -cn --arg r "$1" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}' || ask_static
  fi
  exit 0
}

may_involve_push() {
  case "$1" in
    *push* | *alias.* | *eval* | *xargs* | *pu\"* | *pu\'* | *pu\\* | *p\"ush* | *p\'ush* | *p\\ush* | *pus\"h* | *pus\'h* | *pus\\h*)
      return 0
      ;;
  esac
  return 1
}

cd_guard=0
case "${1:-}" in
  --with-cd-guard | --cd-only)
    case "$input" in *'"cd '*) cd_guard=1 ;; esac
    ;;
esac
if [ "$mode" = "claude" ] && [ "$cd_guard" = 0 ]; then
  [ "${1:-}" != --cd-only ] && may_involve_push "$input" || pass
fi

command -v jq >/dev/null 2>&1 || ask_static

arg_cwd=
top_cwd=
ws_cwds=
if [ "$mode" = "antigravity" ]; then
  # Validate exactly one event before trusting even an apparently harmless command.
  event=$(jq -rs '
    if length != 1 or (.[0] | type) != "object" then error("invalid event")
    else .[0] |
      (.toolCall.args.CommandLine // "") as $c |
      if ($c | type) != "string" then error("invalid command")
      elif $c != "" then "CMD:" + $c
      elif (.toolCall.name // "") == "run_command" or (.toolCall.name // "") == "" then "ASK_EMPTY"
      else "CHECK_EMPTY"
      end
    end
  ' 2>/dev/null <<EOF
$input
EOF
  ) || ask_static
  case "$event" in
    CMD:*) cmd=${event#CMD:}; may_involve_push "$cmd" || pass ;;
    ASK_EMPTY | CHECK_EMPTY)
      [ "$event" = CHECK_EMPTY ] && ! may_involve_push "$input" && pass
      ask "Antigravity 명령 스키마(CommandLine)를 확인할 수 없어 안전을 위해 확인이 필요합니다."
      ;;
    *) ask_static ;;
  esac
  arg_cwd=$(printf '%s' "$input" | jq -r '.toolCall.args.Cwd // empty') || ask_static
  top_cwd=$(printf '%s' "$input" | jq -r '.cwd // empty') || ask_static
  ws_cwds=$(printf '%s' "$input" | jq -r '(.workspacePaths // [])[] | select(type == "string")') || ask_static
else
  cmd=$(printf '%s' "$input" | jq -r 'if type == "object" then .tool_input.command // empty else error("not_object") end' 2>/dev/null) || {
    [ "${1:-}" != --cd-only ] && may_involve_push "$input" && ask_static
    pass
  }
  if [ "$cd_guard" = 1 ]; then
    if printf '%s' "$cmd" | grep -Eq '^[[:space:]]*cd[[:space:]]+[^;&|]*(&&|;|\|\|)'; then
      jq -cn --arg r 'cd로 시작하는 복합 명령은 자동 승인 판정에서 막히기 쉽습니다. cd 없이 절대 경로나 git -C, npm --prefix 같은 옵션으로 고쳐 다시 실행하세요. 폴더 이동이 꼭 필요하면 cd만 먼저 따로 실행하세요.' \
        '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}' || ask_static
      exit 0
    fi
    [ "${1:-}" != --cd-only ] && may_involve_push "$input" || pass
  fi
  [ -n "$cmd" ] || ask "명령 JSON 스키마를 확인할 수 없어 안전을 위해 확인이 필요합니다."
  top_cwd=$(printf '%s' "$input" | jq -r '.cwd // empty') || ask_static
fi

# 1) 백슬래시 줄 연속(\+개행)을 합치고, 남은 개행은 세미콜론 구분자로 정규화한다.
norm_cmd=$(printf '%s' "$cmd" | awk '
  BEGIN { out = "" }
  {
    line = $0
    sub(/\r$/, "", line)
    if (sub(/\\$/, "", line)) {
      out = out line
    } else {
      out = out line "\n"
    }
  }
  END {
    sub(/\n$/, "", out)
    gsub(/\n/, " ; ", out)
    print out
  }
')
may_involve_push "$norm_cmd" || pass

# 2) 기본 작업 디렉터리 결정 (Antigravity args.Cwd 우선 -> cwd -> workspacePaths[0] -> PWD)
first_ws=$(printf '%s\n' "$ws_cwds" | head -n 1)
base_cwd=
for cand in "$arg_cwd" "$top_cwd" "$first_ws" "$PWD"; do
  if [ -n "$cand" ] && [ -d "$cand" ]; then
    base_cwd=$cand
    break
  fi
done
[ -n "$base_cwd" ] || base_cwd=$PWD

expand_dir() {
  raw=$(printf '%s' "$1" | tr -d "\"'")
  case "$raw" in
    '~') printf '%s' "$HOME" ;;
    '~'/*) printf '%s' "$HOME${raw#\~}" ;;
    '$HOME') printf '%s' "$HOME" ;;
    '$HOME'/*) printf '%s' "$HOME${raw#\$HOME}" ;;
    '') printf '%s' "$base_cwd" ;;
    /*) printf '%s' "$raw" ;;
    *) printf '%s' "$base_cwd/$raw" ;;
  esac
}

path_is_gm() {
  p=$1
  [ -n "$p" ] || return 1
  case "$p/" in
    */work/gm/*) return 0 ;;
  esac
  if [ -d "$p" ]; then
    common=$(git -C "$p" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
    case "$common/" in */work/gm/*) return 0 ;; esac
    common2=$(git --git-dir="$p" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
    case "$common2/" in */work/gm/*) return 0 ;; esac
    return 1
  fi
  return 2
}

protected='main|dev|master|stg-frontend'
sp='[[:space:]]'

# 3) 명령이 참조할 수 있는 모든 후보 디렉터리 중 하나라도 gm 범위(또는 해석 불가)인지 확인
any_gm=0
check_candidate_dir() {
  raw_d=$1
  [ -n "$raw_d" ] || return 0
  case "$raw_d" in
    *'$'* | *'`'*)
      any_gm=1
      return 0
      ;;
  esac
  exp=$(expand_dir "$raw_d")
  path_is_gm "$exp"
  rc=$?
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]; then
    any_gm=1
  fi
}

check_candidate_dir "$arg_cwd"
check_candidate_dir "$top_cwd"
while IFS= read -r ws; do
  [ -n "$ws" ] || continue
  check_candidate_dir "$ws"
done <<EOF
$ws_cwds
EOF

# 명령 내부의 -C / -R / --git-dir / GIT_DIR / cd / pushd 대상 수집
cmd_dirs=$(printf '%s\n' "$norm_cmd" | awk '
  {
    n = split($0, a, /[[:space:];&|(){}]+/)
    for (i = 1; i <= n; i++) {
      tok = a[i]
      if (tok == "-C" || tok == "-R" || tok == "--git-dir" || tok == "cd" || tok == "pushd") {
        if (i + 1 <= n) print a[i + 1]
      } else if (tok ~ /^--git-dir=/) {
        sub(/^--git-dir=/, "", tok); print tok
      } else if (tok ~ /^GIT_DIR=/) {
        sub(/^GIT_DIR=/, "", tok); print tok
      }
    }
  }
')
while IFS= read -r cd_d; do
  [ -n "$cd_d" ] || continue
  check_candidate_dir "$cd_d"
done <<EOF
$cmd_dirs
EOF

[ "$any_gm" -eq 1 ] || pass

has_unsafe_eval_xargs() {
  printf '%s\n' "$1" | awk '
  function is_space(c) { return c == " " || c == "\t" || c == "\r" || c == "\n" }
  function is_safe_xargs_util(u,    base) {
    if (u == "") return 1
    if (u ~ /\//) {
      if (u !~ /^(\/bin|\/usr\/bin|\/opt\/homebrew\/bin)\/[A-Za-z0-9._-]+$/) return 0
      base = u
      sub(/^.*\//, "", base)
    } else {
      if (u !~ /^[A-Za-z0-9._-]+$/) return 0
      base = u
    }
    return (base ~ /^(wc|grep|egrep|fgrep|rg|head|tail|cat|ls|stat|file|cksum|md5|md5sum|shasum|sha256sum|sort|uniq|cut|tr|dirname|basename|realpath|readlink|du|echo|printf|nl|fold|fmt|diff|cmp|comm|paste|rev|strings|od|hexdump|xxd|rm|mkdir|touch|cp|mv|chmod|tee)$/)
  }
  function is_shell_cmd(u,    base) {
    base = u
    sub(/^.*\//, "", base)
    return (base ~ /^(sh|bash|zsh|dash|ksh|fish|ash)$/)
  }
  function is_wrapper_cmd(u,    base) {
    base = u
    sub(/^.*\//, "", base)
    return (base ~ /^(command|env|nice|sudo|timeout|gtimeout)$/)
  }
  function is_keyword_prefix(u) {
    return (u ~ /^(if|then|elif|else|do|while|until|!|time|nohup|exec|builtin|\{|\})$/)
  }
  function flush_word() {
    if (in_word) {
      ntok++
      ttype[ntok] = "WORD"
      tunq[ntok] = cur_unq
      tdyn[ntok] = cur_dyn
      cur_unq = ""
      cur_dyn = 0
      in_word = 0
    }
  }
  function emit_sep() {
    flush_word()
    if (ntok == 0 || ttype[ntok] != "SEP") {
      ntok++
      ttype[ntok] = "SEP"
      tunq[ntok] = ";"
      tdyn[ntok] = 0
    }
  }
  function check_xargs_segment(idx, seg_end,    j, tok, chars, k, ch, u) {
    j = idx + 1
    while (j <= seg_end) {
      if (tdyn[j]) return 1
      tok = tunq[j]
      if (tok == "--") {
        j++
        break
      }
      if (substr(tok, 1, 2) == "--") {
        if (tok ~ /^--(null|no-run-if-empty|verbose|exit|interactive|open-tty|replace|eof)$/) {
          j++
          continue
        }
        if (tok ~ /^--(max-args|max-lines|max-procs|max-chars|replace|eof|delimiter|arg-file|process-slot-var)=/) {
          j++
          continue
        }
        if (tok ~ /^--(max-args|max-lines|max-procs|max-chars|delimiter|arg-file|process-slot-var)$/) {
          if (j + 1 > seg_end) return 1
          j += 2
          continue
        }
        return 1
      }
      if (substr(tok, 1, 1) == "-" && length(tok) > 1) {
        chars = substr(tok, 2)
        for (k = 1; k <= length(chars); k++) {
          ch = substr(chars, k, 1)
          if (index("0rtpxoei", ch) > 0) {
            continue
          } else if (index("EIJLnPRSsdaf", ch) > 0 && ch != "f") {
            if (k < length(chars)) {
              break
            }
            if (j + 1 > seg_end) return 1
            j++
            break
          } else {
            return 1
          }
        }
        j++
        continue
      }
      break
    }
    if (j > seg_end) return 0
    if (tdyn[j]) return 1
    u = tunq[j]
    return is_safe_xargs_util(u) ? 0 : 1
  }
  {
    s = $0
    len = length(s)
    mode = 0
    sp = 0
    ntok = 0
    in_word = 0
    cur_unq = ""
    cur_dyn = 0
    i = 1
    while (i <= len) {
      c = substr(s, i, 1)
      c2 = (i < len) ? substr(s, i, 2) : ""
      if (mode == 2) {
        if (c == "\047") {
          mode = st_mode[sp]; sp--
        } else {
          cur_unq = cur_unq c
        }
        i++
        continue
      }
      if (mode == 1) {
        if (c == "\"") {
          mode = st_mode[sp]; sp--
          i++
          continue
        }
        if (c == "\\" && i < len) {
          nxt = substr(s, i + 1, 1)
          if (nxt == "\"" || nxt == "\\" || nxt == "$" || nxt == "`") {
            cur_unq = cur_unq nxt
          } else {
            cur_unq = cur_unq c nxt
          }
          i += 2
          continue
        }
        if (c2 == "$(") {
          cur_dyn = 1
          emit_sep()
          sp++; st_mode[sp] = 1; st_kind[sp] = "paren"
          mode = 0
          i += 2
          continue
        }
        if (c == "`") {
          cur_dyn = 1
          emit_sep()
          sp++; st_mode[sp] = 1; st_kind[sp] = "bt"
          mode = 0
          i++
          continue
        }
        if (c == "$") cur_dyn = 1
        cur_unq = cur_unq c
        i++
        continue
      }
      # mode == 0 (unquoted)
      if (is_space(c)) {
        flush_word()
        i++
        continue
      }
      if (c == "\047") {
        in_word = 1
        sp++; st_mode[sp] = 0; st_kind[sp] = "sq"
        mode = 2
        i++
        continue
      }
      if (c == "\"") {
        in_word = 1
        sp++; st_mode[sp] = 0; st_kind[sp] = "dq"
        mode = 1
        i++
        continue
      }
      if (c == "\\" && i < len) {
        in_word = 1
        cur_unq = cur_unq substr(s, i + 1, 1)
        i += 2
        continue
      }
      if (c2 == "$(") {
        cur_dyn = 1
        emit_sep()
        sp++; st_mode[sp] = 0; st_kind[sp] = "paren"
        i += 2
        continue
      }
      if (c == "`") {
        if (sp > 0 && st_kind[sp] == "bt") {
          emit_sep()
          mode = st_mode[sp]; sp--
        } else {
          cur_dyn = 1
          emit_sep()
          sp++; st_mode[sp] = 0; st_kind[sp] = "bt"
        }
        i++
        continue
      }
      if (c == ")" && sp > 0 && st_kind[sp] == "paren") {
        emit_sep()
        mode = st_mode[sp]; sp--
        i++
        continue
      }
      if (c2 == "&&" || c2 == "||" || c2 == "|&") {
        emit_sep()
        i += 2
        continue
      }
      if (index(";|&()", c) > 0) {
        emit_sep()
        i++
        continue
      }
      if (c == "$") cur_dyn = 1
      in_word = 1
      cur_unq = cur_unq c
      i++
    }
    flush_word()
    if (mode != 0 || sp > 0) {
      # Unclosed quote/substitution: fail-closed if eval/xargs appears as word
      if (s ~ /(^|[^A-Za-z0-9_-])(eval|xargs)([^A-Za-z0-9_-]|$)/) exit 0
      exit 1
    }

    # Analyze each command segment between SEPs
    seg_start = 1
    while (seg_start <= ntok) {
      if (ttype[seg_start] == "SEP") {
        seg_start++
        continue
      }
      seg_end = seg_start
      while (seg_end < ntok && ttype[seg_end + 1] != "SEP") seg_end++

      idx = seg_start
      in_wrapper = 0
      while (idx <= seg_end) {
        tok = tunq[idx]
        if (tok ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
          idx++
          continue
        }
        if (!in_wrapper && is_keyword_prefix(tok)) {
          idx++
          continue
        }
        if (in_wrapper) {
          if (tok == "--") {
            in_wrapper = 0
            idx++
            continue
          }
          if (substr(tok, 1, 1) == "-") {
            idx++
            continue
          }
          # If a wrapper flag took an argument and hid the real command, scan rest fail-closed
          in_wrapper = 0
        }
        if (is_wrapper_cmd(tok)) {
          # Fail-closed check for wrapper args like `env -u FOO xargs git push` or `timeout 10 eval ...`
          in_wrapper = 1
          idx++
          continue
        }
        break
      }

      if (idx <= seg_end) {
        cmd = tunq[idx]
        cbase = cmd
        sub(/^.*\//, "", cbase)
        if (cmd == "eval") {
          exit 0
        }
        if (cbase == "xargs") {
          if (check_xargs_segment(idx, seg_end)) exit 0
        } else if (is_shell_cmd(cmd)) {
          for (j = idx + 1; j <= seg_end; j++) {
            if (tunq[j] ~ /(^|[^A-Za-z0-9_-])(eval|xargs)([^A-Za-z0-9_-]|$)/) exit 0
          }
        } else if (seg_start < idx) {
          # A wrapper prefix (e.g. `timeout 10 ...` or `env -u X ...`) may have shifted cmd by 1 token
          for (j = idx + 1; j <= seg_end; j++) {
            t2 = tunq[j]
            tb2 = t2
            sub(/^.*\//, "", tb2)
            if (t2 == "eval") exit 0
            if (tb2 == "xargs" && check_xargs_segment(j, seg_end)) exit 0
            if (is_shell_cmd(t2)) {
              for (m = j + 1; m <= seg_end; m++) {
                if (tunq[m] ~ /(^|[^A-Za-z0-9_-])(eval|xargs)([^A-Za-z0-9_-]|$)/) exit 0
              }
            }
          }
        }
      }

      seg_start = seg_end + 1
    }
    exit 1
  }'
}

# 4) gm 범위 내부: 허용 목록(allowlist) 기반 검증 — 우회/난독화/간접 실행은 무조건 ASK
if has_unsafe_eval_xargs "$norm_cmd"; then
  ask "eval/xargs를 통한 명령은 보호 브랜치($protected) push 여부를 검증할 수 없어 확인이 필요합니다."
fi
if printf '%s' "$norm_cmd" | grep -Eq "(^|[[:space:];&|({\"'])alias\."; then
  ask "git alias 재정의가 포함된 명령은 보호 브랜치($protected) push로 이어질 수 있어 확인이 필요합니다."
fi
if printf '%s' "$norm_cmd" | grep -Eq "(pu['\"\\\\]+sh|p['\"\\\\]+ush|pus['\"\\\\]+h)"; then
  ask "따옴표/이스케이프로 분할된 push 명령은 확인이 필요합니다."
fi
if printf '%s' "$norm_cmd" | grep -Eq "(\\\$[[:alnum:]_{}]+|\`[^\`]*\`)([[:space:]]+[^;&|)}]*)*[[:space:]]+push([[:space:];&|)}]|$)"; then
  ask "변수/치환 명령으로 실행되는 push는 확인이 필요합니다."
fi

# 5) git/jj push 세그먼트 추출 (전체 경로 /usr/bin/git, command git, env git, --git-dir, -C, -R 포함)
opt="($sp+(-[CcR]$sp+[^[:space:]]+|--git-dir($sp+|=)[^[:space:]]+|--work-tree($sp+|=)[^[:space:]]+|--?[[:alnum:]-]+(=[^[:space:]]+)?))*"
segments=$(printf '%s\n' "$norm_cmd" |
  grep -oE "(^|[^[:alnum:]_.-])([^[:space:];&|(){}\"'#\`]*/)?(git|jj)$opt$sp+(git$sp+)?push(${sp}[^;&|)#}]*)?")

if [ -z "$segments" ]; then
  # gm 범위에서 단독 push 단어가 보이는데 정상 git/jj push 구문으로 해석되지 않으면 fail-closed(ASK).
  # 단, 치환/서브셸 없이 단순 검색·출력·커밋 메시지로만 쓰인 읽기/메시지 명령(`rg "push" src`, `git commit -m ...` 등)은 허용.
  if printf '%s' "$norm_cmd" | grep -Eq "(^|[[:space:];&|({\"'\`])push([[:space:];&|)}\"'\`]|$)"; then
    safe_readonly_push=0
    case "$norm_cmd" in
      *'$('* | *'`'* | *';'* | *'&&'* | *'||'* | *'>'* ) ;;
      *)
        if printf '%s' "$norm_cmd" | grep -Eq "^[[:space:]]*(([^[:space:]]*/)?(rg|grep|egrep|fgrep|ag|ack|cat|head|tail|wc|echo|printf|ls)|(([^[:space:]]*/)?git[[:space:]]+(commit|grep|log|show|diff|status|branch|tag))|(([^[:space:]]*/)?jj[[:space:]]+(describe|log|diff|status|bookmark)))([[:space:]]|$)" \
          && printf '%s\n' "$norm_cmd" | awk -F'|' '
            NF == 1 { exit 0 }
            {
              for (i = 2; i <= NF; i++) {
                seg = $i
                sub(/^[[:space:]]+/, "", seg)
                if (seg !~ /^([^[:space:]]*\/)?(head|tail|wc|sort|uniq|cut|tr|cat|grep|egrep|fgrep|rg|less)([[:space:]]|$)/) exit 1
              }
              exit 0
            }'; then
          safe_readonly_push=1
        fi
        ;;
    esac
    if [ "$safe_readonly_push" -eq 0 ]; then
      ask "구문을 확정할 수 없는 push 명령(gm 범위)입니다. 확인이 필요합니다."
    fi
  fi
  pass
fi

is_protected_ref() {
  ref=$(printf '%s' "$1" | sed -E 's/^\+//; s#^refs/heads/##')
  printf '%s' "$ref" | grep -Eqx "$protected"
}

check_refspec_safe() {
  raw=$1
  # 허용 목록: refspec에 따옴표·백슬래시·리다이렉션·변수·백틱·glob·@{·^{ 가 있으면 무조건 ASK
  case "$raw" in
    *'"'* | *"'"* | *'\'* | *'>'* | *'<'* | *'$'* | *'`'* | *'*'* | *'?'* | *'['* | *'@{'* | *'^{'*)
      ask "허용되지 않은 메타문자/따옴표가 포함된 push refspec($raw)입니다."
      ;;
  esac
  case "$raw" in
    *:*)
      src=${raw%%:*}
      dst=${raw#*:}
      ;;
    *)
      src=$raw
      dst=$raw
      ;;
  esac
  src_clean=$(printf '%s' "$src" | sed -E 's/^\+//; s#^refs/heads/##')
  dst_clean=$(printf '%s' "$dst" | sed -E 's/^\+//; s#^refs/heads/##')

  if [ -z "$dst_clean" ]; then
    ask "대상 ref가 비어 있는 push($raw)입니다. 확인이 필요합니다."
  fi
  if is_protected_ref "$src_clean" || is_protected_ref "$dst_clean"; then
    ask "보호 브랜치($protected)를 가리키는 push($raw)입니다."
  fi
  case "$dst_clean" in
    HEAD | @ | HEAD~* | HEAD^* | @~* | @^*)
      return 1
      ;;
  esac
  return 0
}

check_current_branch_safe() {
  target_dir=$1
  git_dir_override=$2
  if [ -n "$git_dir_override" ]; then
    branch=$(git --git-dir="$git_dir_override" branch --show-current 2>/dev/null)
    upstream=$(git --git-dir="$git_dir_override" rev-parse --abbrev-ref '@{u}' 2>/dev/null)
  else
    branch=$(git -C "$target_dir" branch --show-current 2>/dev/null)
    upstream=$(git -C "$target_dir" rev-parse --abbrev-ref '@{u}' 2>/dev/null)
  fi
  if [ -z "$branch" ]; then
    ask "현재 브랜치를 확인할 수 없어 보호 브랜치($protected) 여부를 보장할 수 없습니다."
  fi
  if is_protected_ref "$branch"; then
    ask "현재 브랜치($branch)가 보호 브랜치($protected)입니다."
  fi
  if [ -n "$upstream" ] && is_protected_ref "${upstream#*/}"; then
    ask "현재 upstream($upstream)이 보호 브랜치($protected)입니다."
  fi
}

while IFS= read -r seg; do
  [ -n "$seg" ] || continue
  args=${seg#*push}
  before=${norm_cmd%%"$seg"*}

  # 세그먼트별 작업 디렉터리 / --git-dir / GIT_DIR 추적
  git_dir_override=
  dir_raw=$(printf '%s' "$seg" | sed -nE "s/.*$sp-[CR]$sp+([^[:space:]]+).*/\1/p")
  gd_raw=$(printf '%s' "$seg" | sed -nE "s/.*$sp--git-dir(=|$sp+)([^[:space:]]+).*/\2/p")
  if [ -z "$gd_raw" ]; then
    gd_raw=$(printf '%s\n' "$before" | grep -oE "(^|[;&|({[:space:]])GIT_DIR=[^;&|)}[:space:]]+" | tail -n 1 | sed -E 's/.*GIT_DIR=//')
  fi
  if [ -z "$dir_raw" ] && [ -z "$gd_raw" ]; then
    dir_raw=$(printf '%s\n' "$before" |
      grep -oE "(^|[;&|({[:space:]])(cd|pushd)$sp+[^;&|)}[:space:]]+" | tail -n 1 | sed -E "s/.*(cd|pushd)$sp+//")
  fi

  seg_gm=0
  if [ -n "$gd_raw" ]; then
    case "$gd_raw" in *'$'* | *'`'*) seg_gm=1 ;; esac
    git_dir_override=$(expand_dir "$gd_raw")
    path_is_gm "$git_dir_override"
    rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] && seg_gm=1
    target_dir=$base_cwd
  elif [ -n "$dir_raw" ]; then
    case "$dir_raw" in *'$'* | *'`'*) seg_gm=1 ;; esac
    target_dir=$(expand_dir "$dir_raw")
    path_is_gm "$target_dir"
    rc=$?
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] && seg_gm=1
  else
    target_dir=$base_cwd
    path_is_gm "$target_dir"
    rc=$?
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]; then
      seg_gm=1
    elif [ "$any_gm" -eq 1 ] && [ -z "$arg_cwd" ] && [ -z "$top_cwd" ]; then
      # workspacePaths 중 하나만 gm인 경우 fail-closed
      seg_gm=1
    fi
  fi
  [ "$seg_gm" -eq 1 ] || continue

  if printf '%s' "$args" | grep -Eq -- "(^|$sp)(--all|--mirror|--tracked|--deleted|--tags)($sp|\$)"; then
    ask "여러 브랜치/태그를 한꺼번에 보내는 push라 보호 브랜치($protected)가 포함될 수 있습니다."
  fi

  # 첫 명령 단어의 basename으로 jj 여부 판정 (/usr/bin/jj 포함)
  first_word=$(printf '%s' "$seg" | sed -E 's/^[[:space:];&|(\`'\''"]*([^[:space:]]+).*/\1/')
  cmd_base=${first_word##*/}
  if [ "$cmd_base" = "jj" ]; then
    if ! printf '%s' "$args" | grep -Eq -- "(^|$sp)(-b|--bookmark|-c|--change|--named)($sp|=|\$)"; then
      ask "보낼 bookmark를 지정하지 않은 jj git push입니다. 보호 브랜치($protected)가 포함될 수 있습니다."
    fi
    case "$args" in
      *'*'* | *'$'* | *'`'* | *'?'* | *'['* | *"'"* | *'"'* | *'\'* | *'>'* | *'<'*)
        ask "동적이거나 메타문자가 포함된 jj git push입니다."
        ;;
    esac
    if printf '%s' "$args" |
      grep -Eq "(^|[[:space:]:=+'\"]|refs/heads/)($protected)(\$|[[:space:]:'\")}])"; then
      ask "보호 브랜치($protected)를 가리키는 jj git push입니다."
    fi
    continue
  fi

  pos_count=0
  skip_next=0
  need_branch_check=0
  for tok in $args; do
    if [ "$skip_next" -eq 1 ]; then
      skip_next=0
      continue
    fi
    case "$tok" in
      -o | --push-option | --repo | --receive-pack | --exec)
        skip_next=1
        continue
        ;;
      -*)
        continue
        ;;
      [0-9]*'<'* | [0-9]*'>'* | '<'* | '>'*)
        continue
        ;;
    esac
    pos_count=$((pos_count + 1))
    if [ "$pos_count" -ge 2 ]; then
      if ! check_refspec_safe "$tok"; then
        need_branch_check=1
      fi
    fi
  done

  if [ "$pos_count" -lt 2 ] || [ "$need_branch_check" -eq 1 ]; then
    check_current_branch_safe "$target_dir" "$git_dir_override"
  fi
done <<EOF
$segments
EOF

pass
