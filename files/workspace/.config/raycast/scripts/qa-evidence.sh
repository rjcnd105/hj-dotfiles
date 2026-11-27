#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title QA 증거 줄 복사
# @raycast.mode silent

# Optional parameters:
# @raycast.packageName QA
# @raycast.icon 🧾
# @raycast.description ego lite 현재 탭을 "제목·URL·환경·로케일·시각" 한 줄 Markdown으로 클립보드에 넣는다

export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/etc/profiles/per-user/$USER/bin:/usr/local/bin:/usr/bin:/bin"
set -uo pipefail

if ! . "${BASH_SOURCE[0]%/*}/.lib/env-hosts.sh"; then
  echo "공통 호스트 표(.lib/env-hosts.sh)를 읽지 못했습니다"
  exit 1
fi
env_hosts_load || exit 1

BROWSER="ego lite"
NL=$'\n'

# RAYCAST_TAB_URL / RAYCAST_TAB_TITLE을 주면 브라우저 대신 그 값을 쓴다(테스트용).
if [ -n "${RAYCAST_TAB_URL:-}" ]; then
  URL="$RAYCAST_TAB_URL"
  TITLE="${RAYCAST_TAB_TITLE:-}"
else
  # 꺼진 브라우저를 AppleScript로 깨우지 않는다.
  if [ -z "$(lsappinfo find name="$BROWSER" 2>/dev/null)" ]; then
    echo "$BROWSER 가 실행 중이 아닙니다"
    exit 1
  fi
  # 같은 탭 객체에서 URL과 제목을 한 번에 읽어 두 값이 서로 다른 탭에서 오지 않게 한다.
  if ! TAB="$(osascript -e "tell application \"$BROWSER\" to tell active tab of front window to return (URL as text) & linefeed & (title as text)" 2>&1)"; then
    echo "$BROWSER 현재 탭을 읽지 못했습니다: $TAB"
    exit 1
  fi
  URL="${TAB%%"$NL"*}"
  TITLE=""
  case "$TAB" in *"$NL"*) TITLE="${TAB#*"$NL"}" ;; esac
fi

if ! env_hosts_split_url "$URL"; then
  echo "$BROWSER 현재 탭이 http(s) URL이 아닙니다: $URL"
  exit 1
fi

ENV_NAME="$(env_hosts_env_name)"
LOC="-"
if env_hosts_strip_locale "$EH_REST"; then
  LOC="$EH_LOCALE"
fi

# 제목: 역슬래시·대괄호를 이스케이프하고 줄바꿈은 공백으로 바꾼다.
LABEL="${TITLE:-$EH_HOST}"
LABEL="$(printf '%s' "$LABEL" | tr '\r\n\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/\[/\\[/g' -e 's/\]/\\]/g')"
# URL: 링크 목적지를 끊는 괄호·공백·꺾쇠를 퍼센트 인코딩한다.
DEST="$(printf '%s' "$URL" | sed -e 's/ /%20/g' -e 's/(/%28/g' -e 's/)/%29/g' -e 's/</%3C/g' -e 's/>/%3E/g')"

LINE="- [$LABEL]($DEST) · env=$ENV_NAME · locale=$LOC · $(date '+%Y-%m-%d %H:%M')"

if [ -n "${DRY_RUN:-}" ]; then
  printf '%s\n' "$LINE"
  exit 0
fi

if ! printf '%s' "$LINE" | pbcopy; then
  echo "클립보드 복사 실패"
  exit 1
fi
echo "복사됨: env=$ENV_NAME locale=$LOC"
