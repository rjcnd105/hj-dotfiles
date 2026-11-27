#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title 환경·로케일 스위처 (local/dev/stg/prod)
# @raycast.mode silent

# Optional parameters:
# @raycast.packageName Dev Switcher
# @raycast.icon 🌐
# @raycast.description 현재 활성 브라우저(ego lite·Chrome Beta 등) 탭의 경로·쿼리를 유지한 채 local/dev/stg/prod 환경과 로케일만 바꿔 새 탭으로 연다
# @raycast.argument1 { "type": "dropdown", "placeholder": "환경", "data": [{"title": "환경 그대로", "value": "keep"}, {"title": "local", "value": "local"}, {"title": "dev", "value": "dev"}, {"title": "stg", "value": "stg"}, {"title": "prod", "value": "prod"}] }
# @raycast.argument2 { "type": "dropdown", "placeholder": "로케일 (로케일 서비스군 전용)", "data": [{"title": "로케일 그대로", "value": "keep"}, {"title": "kr/ko", "value": "kr/ko"}, {"title": "us/en", "value": "us/en"}, {"title": "jp/ja", "value": "jp/ja"}, {"title": "cn/zh-CN", "value": "cn/zh-CN"}, {"title": "int/en", "value": "int/en"}, {"title": "등록 로케일 전부", "value": "all"}], "optional": true }

export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/etc/profiles/per-user/$USER/bin:/usr/local/bin:/usr/bin:/bin"
set -uo pipefail

if ! . "${BASH_SOURCE[0]%/*}/.lib/env-hosts.sh"; then
  echo "공통 호스트 표(.lib/env-hosts.sh)를 읽지 못했습니다"
  exit 1
fi
env_hosts_load || exit 1

ENV_TO="${1:-}"
ENV_TO="${ENV_TO:-keep}"
LOC_TO="${2:-}"
LOC_TO="${LOC_TO:-keep}"

SUPPORTED_BROWSERS=("ego lite" "Google Chrome Beta" "Google Chrome Canary" "Google Chrome" "Safari" "Safari Technology Preview")

is_supported_browser() {
  local b
  for b in "${SUPPORTED_BROWSERS[@]}"; do
    [ "$b" = "$1" ] && return 0
  done
  return 1
}

# lsappinfo는 앱을 실행하거나 Automation 권한을 묻지 않는다.
is_running() {
  [ -n "$(lsappinfo find name="$1" 2>/dev/null)" ]
}

# 실행 중인 브라우저에만 묻는다. 성공하면 TAB_URL, 실패하면 TAB_ERR를 채운다.
get_tab_url() {
  local app="$1" tab="active tab" out
  TAB_URL=""
  TAB_ERR=""
  if [ "$app" = "Safari" ] || [ "$app" = "Safari Technology Preview" ]; then
    tab="current tab"
  fi
  if ! out="$(osascript -e "tell application \"$app\" to get URL of $tab of front window" 2>&1)"; then
    TAB_ERR="$out"
    return 1
  fi
  if [[ ! $out =~ ^[Hh][Tt][Tt][Pp][Ss]?:// ]]; then
    TAB_ERR="http(s) 탭이 아님: $out"
    return 1
  fi
  TAB_URL="$out"
}

# 브라우저 감지: RAYCAST_TAB_URL(테스트) > RAYCAST_BROWSER 지정 > 현재 활성 브라우저 > ego lite > Chrome Beta > 나머지.
# 실행 중인 브라우저만 후보로 삼는다.
detect_browser_and_url() {
  if [ -n "${RAYCAST_TAB_URL:-}" ]; then
    BROWSER="${RAYCAST_BROWSER:-ego lite}"
    URL="$RAYCAST_TAB_URL"
    return 0
  fi

  if [ -n "${RAYCAST_BROWSER:-}" ]; then
    if ! is_supported_browser "$RAYCAST_BROWSER"; then
      DETECT_ERR="RAYCAST_BROWSER=$RAYCAST_BROWSER 는 지원 브라우저가 아닙니다 (${SUPPORTED_BROWSERS[*]})"
      return 1
    fi
    if ! is_running "$RAYCAST_BROWSER"; then
      DETECT_ERR="RAYCAST_BROWSER=$RAYCAST_BROWSER 가 실행 중이 아닙니다"
      return 1
    fi
    if ! get_tab_url "$RAYCAST_BROWSER"; then
      DETECT_ERR="RAYCAST_BROWSER=$RAYCAST_BROWSER 현재 탭 URL을 읽지 못했습니다: $TAB_ERR"
      return 1
    fi
    BROWSER="$RAYCAST_BROWSER"
    URL="$TAB_URL"
    return 0
  fi

  local front candidates=() seen="" b last_err=""
  front="$(osascript -e 'tell application "System Events" to get name of first application process whose frontmost is true' 2>/dev/null)" || front=""
  if is_supported_browser "$front"; then
    candidates+=("$front")
  fi
  candidates+=("${SUPPORTED_BROWSERS[@]}")

  for b in "${candidates[@]}"; do
    case "|$seen|" in *"|$b|"*) continue ;; esac
    seen="$seen|$b"
    is_running "$b" || continue
    if get_tab_url "$b"; then
      BROWSER="$b"
      URL="$TAB_URL"
      return 0
    fi
    last_err="$b: $TAB_ERR"
  done
  DETECT_ERR="실행 중인 브라우저(ego lite / Chrome Beta 등)의 현재 탭 URL을 읽지 못했습니다${last_err:+ ($last_err)}"
  return 1
}

BROWSER=""
URL=""
DETECT_ERR=""
if ! detect_browser_and_url; then
  echo "$DETECT_ERR"
  exit 1
fi

if ! env_hosts_split_url "$URL"; then
  echo "유효한 HTTP URL이 아닙니다: $URL"
  exit 1
fi
ORIGIN="$EH_SCHEME://$EH_AUTHORITY"
HOST_LABEL="$EH_HOST${EH_PORT:+:$EH_PORT}"
REST="$EH_REST"

# 등록된 origin/별칭만 서비스군으로 인정한다(같은 도메인이라도 미등록 하위 호스트는 제외).
# origin을 공유하는 서비스군은 RAYCAST_PATH_ROUTES의 경로 세그먼트 규칙으로 가른다.
FAMILY=""
if env_hosts_lookup; then
  FAMILY="$(env_hosts_route_family "$EH_FAMILY" "$REST")"
fi

LOC_NOTE=""
if ! env_hosts_has_locale "$FAMILY" && [ "$LOC_TO" != "keep" ]; then
  LOC_NOTE=" (로케일 전환 서비스군이 아니라 로케일은 무시)"
  LOC_TO="keep"
fi

LOC=""
TAIL="$REST"
if env_hosts_has_locale "$FAMILY" && env_hosts_strip_locale "$REST"; then
  LOC="$EH_LOCALE"
  TAIL="$EH_TAIL"
fi

if [ "$ENV_TO" != "keep" ]; then
  if [ -z "$FAMILY" ]; then
    echo "$HOST_LABEL 는 등록된 환경 전환 서비스가 아닙니다"
    exit 1
  fi
  if ! ORIGIN="$(env_hosts_origin_for "$FAMILY" "$ENV_TO")"; then
    echo "$FAMILY ($HOST_LABEL) 에는 $ENV_TO 환경 규칙이 없습니다"
    exit 1
  fi
fi

case "$LOC_TO" in
  keep) TARGETS="$LOC" ;;
  all)
    TARGETS="$ENV_HOSTS_LOCALES"
    if [ -z "${TARGETS// /}" ]; then
      echo "등록된 로케일이 없습니다 (RAYCAST_LOCALES)"
      exit 1
    fi
    ;;
  *)
    TARGETS=""
    for l in $ENV_HOSTS_LOCALES; do
      [ "$l" = "$LOC_TO" ] && TARGETS="$l"
    done
    if [ -z "$TARGETS" ]; then
      echo "등록되지 않은 로케일입니다: $LOC_TO (${ENV_HOSTS_LOCALES:-RAYCAST_LOCALES 비어 있음})"
      exit 1
    fi
    ;;
esac

OPENED=0
FAILED=0
# local/dev/stg/prod 모두 감지한 브라우저에서 새 탭으로 연다.
open_one() {
  local u="$ORIGIN${1:+/$1}$TAIL" err
  if [ -n "${DRY_RUN:-}" ]; then
    echo "[$BROWSER] $u"
    OPENED=$((OPENED + 1))
    return 0
  fi
  if err="$(open -a "$BROWSER" "$u" 2>&1)"; then
    OPENED=$((OPENED + 1))
  else
    FAILED=$((FAILED + 1))
    echo "열기 실패: $u ${err:+($err)}"
  fi
}

if [ -z "$TARGETS" ]; then
  open_one ""
else
  for l in $TARGETS; do
    open_one "$l"
  done
fi

TOTAL=$((OPENED + FAILED))
if [ "$FAILED" -gt 0 ]; then
  if [ "$OPENED" -gt 0 ]; then
    echo "부분 실패: ${TOTAL}개 중 ${FAILED}개 탭을 열지 못했습니다 ($BROWSER)"
  else
    echo "실패: 탭을 열지 못했습니다 ($BROWSER)"
  fi
  exit 1
fi

echo "[${FAMILY:-미등록}] → env=$ENV_TO locale=$LOC_TO ($BROWSER, ${TOTAL}탭)$LOC_NOTE"
