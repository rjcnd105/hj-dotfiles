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

input=$(cat)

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

if [ "$mode" = "claude" ]; then
  may_involve_push "$input" || pass
fi

command -v jq >/dev/null 2>&1 || ask_static

arg_cwd=
top_cwd=
ws_cwds=
if [ "$mode" = "antigravity" ]; then
  printf '%s' "$input" | jq -e 'type == "object"' >/dev/null 2>&1 || ask_static
  tool_name=$(printf '%s' "$input" | jq -r '.toolCall.name // empty') || ask_static
  cmd=$(printf '%s' "$input" | jq -r '.toolCall.args.CommandLine // empty') || ask_static
  arg_cwd=$(printf '%s' "$input" | jq -r '.toolCall.args.Cwd // empty') || ask_static
  top_cwd=$(printf '%s' "$input" | jq -r '.cwd // empty') || ask_static
  ws_cwds=$(printf '%s' "$input" | jq -r '(.workspacePaths // [])[] | select(type == "string")') || ask_static
  if [ -z "$cmd" ]; then
    if [ "$tool_name" = "run_command" ] || [ -z "$tool_name" ] || may_involve_push "$input"; then
      ask "Antigravity 명령 스키마(CommandLine)를 확인할 수 없어 안전을 위해 확인이 필요합니다."
    fi
    pass
  fi
  may_involve_push "$cmd" || pass
else
  printf '%s' "$input" | jq -e 'type == "object"' >/dev/null 2>&1 || ask_static
  cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty') || ask_static
  top_cwd=$(printf '%s' "$input" | jq -r '.cwd // empty') || ask_static
  if [ -z "$cmd" ]; then
    if may_involve_push "$input"; then
      ask "명령 JSON 스키마를 확인할 수 없어 안전을 위해 확인이 필요합니다."
    fi
    pass
  fi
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

# 4) gm 범위 내부: 허용 목록(allowlist) 기반 검증 — 우회/난독화/간접 실행은 무조건 ASK
if printf '%s' "$norm_cmd" | grep -Eq "(^|[;&|({[:space:]])(eval|xargs)([[:space:]]|\$)"; then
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
  # gm 범위에서 단독 push 단어가 보이는데 정상 git/jj push 구문으로 해석되지 않으면 fail-closed(ASK)
  if printf '%s' "$norm_cmd" | grep -Eq "(^|[[:space:];&|({\"'\`])push([[:space:];&|)}\"'\`]|$)"; then
    # 단, 단순 `git commit -m "... push ..."` / `jj describe -m "... push ..."` 같은 메시지 인자는 허용
    if ! printf '%s' "$norm_cmd" | grep -Eq "^[[:space:]]*(([^[:space:]]*/)?(git|jj))[[:space:]]+(commit|describe)[[:space:]]"; then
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
