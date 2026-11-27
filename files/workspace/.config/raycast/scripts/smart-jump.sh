#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Smart Jump
# @raycast.mode silent

# Optional parameters:
# @raycast.packageName simple-pr
# @raycast.icon 🧭
# @raycast.description .mise.toml 설정(JIRA_HOST/BITBUCKET_*·등록 호스트) 기준으로 Jira 키·PR·커밋·URL을 맞는 브라우저(Chrome Beta / ego lite)로 연다. 비우면 클립보드를 쓴다
# @raycast.argument1 { "type": "text", "placeholder": "ABC-123 · pr 812 · 커밋 · URL (비우면 클립보드)", "optional": true }

export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/etc/profiles/per-user/$USER/bin:/usr/local/bin:/usr/bin:/bin"
set -uo pipefail

if ! . "${BASH_SOURCE[0]%/*}/.lib/env-hosts.sh"; then
  echo "공통 호스트 표(.lib/env-hosts.sh)를 읽지 못했습니다"
  exit 1
fi
env_hosts_load || exit 1

WORK="Google Chrome Beta"   # 리서치·협업
DEV="ego lite"              # 등록된 업무 서비스(local·dev·stg·어드민 포함)와 localhost

# 라우팅 값(JIRA_HOST, BITBUCKET_WORKSPACE, BITBUCKET_REPO_SLUG) 우선순위:
#   1. 환경변수
#   2. .mise.toml [env] (.lib/config.sh)
#   3. 기존 호환: ~/.config/raycast/routing.env (비밀 없음, RAYCAST_ROUTING_FILE로 바꿀 수 있음)
#   4. 기존 호환: simple-pr .env에서 위 세 키만. 앞에서 모두 채워지면 열지 않고, 열어도 한 번만 읽는다.
# 기본값은 없다. 끝까지 비면 .mise.toml을 채우라고 안내하고 끝낸다.
JIRA="$(rc_get JIRA_HOST)"
WS="$(rc_get BITBUCKET_WORKSPACE)"
REPO="$(rc_get BITBUCKET_REPO_SLUG)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}"
ROUTING_FILE="${RAYCAST_ROUTING_FILE:-$CONFIG_DIR/raycast/routing.env}"
LEGACY_ENV_FILE="$CONFIG_DIR/simple-pr/.env"

# KEY=VALUE 파일에서 허용한 세 키만 "KEY<TAB>VALUE"로 출력한다. 다른 줄은 출력하지 않는다.
# export 접두어, 주석 줄, 따옴표 값, 따옴표 없는 값 뒤의 " #" 주석을 처리한다.
read_routing_keys() {
  awk '
    /^[[:space:]]*(#|$)/ { next }
    {
      line = $0
      sub(/^[[:space:]]*export[[:space:]]+/, "", line)
      eq = index(line, "=")
      if (eq == 0) next
      key = substr(line, 1, eq - 1)
      gsub(/[[:space:]]+/, "", key)
      if (key != "JIRA_HOST" && key != "BITBUCKET_WORKSPACE" && key != "BITBUCKET_REPO_SLUG") next
      val = substr(line, eq + 1)
      sub(/^[[:space:]]+/, "", val)
      q = substr(val, 1, 1)
      if (q == "\"" || q == "\047") {
        rest = substr(val, 2)
        end = index(rest, q)
        val = (end > 0) ? substr(rest, 1, end - 1) : rest
      } else {
        sub(/[[:space:]]+#.*$/, "", val)
        sub(/[[:space:]]+$/, "", val)
      }
      if (!(key in seen)) { seen[key] = 1; printf "%s\t%s\n", key, val }
    }
  ' "$1"
}

fill_routing_from() {
  local file="$1" key val
  [ -n "$JIRA" ] && [ -n "$WS" ] && [ -n "$REPO" ] && return 0
  [ -f "$file" ] || return 0
  while IFS=$'\t' read -r key val; do
    case "$key" in
      JIRA_HOST) [ -n "$JIRA" ] || JIRA="$val" ;;
      BITBUCKET_WORKSPACE) [ -n "$WS" ] || WS="$val" ;;
      BITBUCKET_REPO_SLUG) [ -n "$REPO" ] || REPO="$val" ;;
    esac
  done < <(read_routing_keys "$file")
}

fill_routing_from "$ROUTING_FILE"
fill_routing_from "$LEGACY_ENV_FILE"

MISSING=""
[ -n "$JIRA" ] || MISSING="$MISSING JIRA_HOST"
[ -n "$WS" ] || MISSING="$MISSING BITBUCKET_WORKSPACE"
[ -n "$REPO" ] || MISSING="$MISSING BITBUCKET_REPO_SLUG"
if [ -n "$MISSING" ]; then
  rc_missing_message ${MISSING# }
  exit 1
fi
JIRA="${JIRA%/}"
BB="https://bitbucket.org/$WS"

IN="${1:-}"
if [ -z "$IN" ]; then
  if ! IN="$(pbpaste)"; then
    echo "클립보드를 읽지 못했습니다(pbpaste 실패)"
    exit 1
  fi
fi
# 첫 비공백 줄만 쓴다.
IN="$(printf '%s\n' "$IN" | tr -d '\r' | awk 'NF { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, ""); print; exit }')"
if [ -z "$IN" ]; then
  echo "입력도 클립보드도 비어 있습니다"
  exit 1
fi

go() {
  local err
  if [ -n "${DRY_RUN:-}" ]; then
    echo "$1 => $2"
    exit 0
  fi
  if err="$(open -a "$1" "$2" 2>&1)"; then
    echo "$2"
    exit 0
  fi
  echo "열기 실패 ($1): $2${err:+ — $err}"
  exit 1
}

# 등록된 업무 서비스(공통 호스트 표)나 loopback이면 ego lite, 아니면 Chrome Beta.
browser_for_split_url() {
  if env_hosts_lookup; then
    printf '%s' "$DEV"
    return
  fi
  case "$EH_HOST" in
    localhost | 127.0.0.1 | "[::1]") printf '%s' "$DEV" ;;
    *) printf '%s' "$WORK" ;;
  esac
}

shopt -s nocasematch

re_url='^https?://'
re_bare_host='^(localhost|127\.0\.0\.1|([a-z0-9-]+\.)+[a-z]{2,})(:[0-9]+)?([/?#].*)?$'
re_key='(^|[^A-Za-z0-9])([A-Za-z][A-Za-z0-9_]{1,15})-([0-9]+)'
re_pr='^(pr|#)[[:space:]]*([0-9]+)$'
re_sha='^[0-9a-f]{7,40}$'
# GitHub 소유자 이름에는 점이 없다. 점이 있으면 owner/repo가 아니라 호스트다.
re_repo='^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$'

if [[ $IN =~ $re_url ]]; then
  if env_hosts_split_url "$IN"; then
    go "$(browser_for_split_url)" "$IN"
  fi
  go "$WORK" "$IN"
fi

# scheme 없는 host[:port]/path: 등록 호스트, localhost, www.* 만 URL로 본다.
if [[ $IN =~ $re_bare_host ]]; then
  CANDIDATE="https://$IN"
  case "$IN" in localhost* | 127.0.0.1*) CANDIDATE="http://$IN" ;; esac
  if env_hosts_split_url "$CANDIDATE"; then
    if env_hosts_lookup; then
      ORIGIN_SCHEME="$(env_hosts_origin_for "$EH_FAMILY" "$EH_ENV")" || ORIGIN_SCHEME=""
      case "$ORIGIN_SCHEME" in http://*) CANDIDATE="http://$IN" ;; esac
      go "$DEV" "$CANDIDATE"
    fi
    case "$EH_HOST" in
      localhost | 127.0.0.1) go "$DEV" "$CANDIDATE" ;;
      www.*) go "$WORK" "$CANDIDATE" ;;
    esac
  fi
fi

if [[ $IN =~ $re_key ]]; then
  KEY="$(printf '%s-%s' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" | tr '[:lower:]' '[:upper:]')"
  go "$WORK" "$JIRA/browse/$KEY"
fi

if [[ $IN =~ $re_pr ]]; then
  go "$WORK" "$BB/$REPO/pull-requests/${BASH_REMATCH[2]}"
fi

if [[ $IN =~ $re_sha ]]; then
  go "$WORK" "$BB/$REPO/commits/$IN"
fi

if [[ $IN =~ $re_repo ]]; then
  go "$WORK" "https://github.com/$IN"
fi

# JQL 문자열 이스케이프(tojson: " 와 \ 처리)를 먼저 하고, 그다음 URI 인코딩한다.
if ! Q="$(jq -rn --arg s "$IN" '"text ~ \($s | tojson) ORDER BY updated DESC" | @uri')"; then
  echo "Jira 검색어를 만들지 못했습니다(jq 실패)"
  exit 1
fi
go "$WORK" "$JIRA/issues/?jql=$Q"
