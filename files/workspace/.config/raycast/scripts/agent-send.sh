#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title 에이전트에게 클립보드 보내기
# @raycast.mode compact

# Optional parameters:
# @raycast.packageName Herdr
# @raycast.icon 📨
# @raycast.description 클립보드(에러 로그·QA 증거·링크)를 지시문과 함께 idle 상태의 Herdr 에이전트 터미널에 보낸다
# @raycast.needsConfirmation true
# @raycast.argument1 { "type": "text", "placeholder": "터미널 (t7 또는 이름)" }
# @raycast.argument2 { "type": "text", "placeholder": "지시문 (선택)", "optional": true }

export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/etc/profiles/per-user/$USER/bin:/usr/local/bin:/usr/bin:/bin"
set -uo pipefail

TARGET="$(printf '%s' "${1:-}" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
NOTE="${2:-}"

if [ -z "$TARGET" ]; then
  echo "보낼 터미널(t7 또는 이름)을 지정하세요"
  exit 1
fi
case "$TARGET" in
  -*)
    echo "터미널 이름은 '-'로 시작할 수 없습니다: $TARGET"
    exit 1
    ;;
esac

# pbpaste 실패와 빈(또는 텍스트 아닌) 클립보드를 구분한다.
if ! CLIP="$(pbpaste)"; then
  echo "클립보드를 읽지 못했습니다(pbpaste 실패)"
  exit 1
fi
if [ -z "${CLIP//[[:space:]]/}" ]; then
  CLIP=""
fi
if [ -z "${NOTE//[[:space:]]/}" ]; then
  NOTE=""
fi

if [ -z "$CLIP" ] && [ -z "$NOTE" ]; then
  echo "클립보드에 텍스트가 없고 지시문도 비어 있어 보낼 내용이 없습니다"
  exit 1
fi

MSG="$CLIP"
if [ -n "$NOTE" ] && [ -n "$CLIP" ]; then
  MSG="$NOTE

$CLIP"
elif [ -n "$NOTE" ]; then
  MSG="$NOTE"
fi

if [ -n "${DRY_RUN:-}" ]; then
  printf 'hc send --if idle -- %q <<%s chars>>\n' "$TARGET" "${#MSG}"
  exit 0
fi

if ! command -v hc >/dev/null 2>&1; then
  echo "hc를 찾지 못했습니다 (PATH: $PATH)"
  exit 1
fi

# --if idle: 작업 중인 에이전트에는 끼어들지 않는다.
# --: 클립보드 본문이 --help 같은 옵션으로 읽히지 않게 옵션을 끝낸다.
if ERR="$(hc send --if idle -- "$TARGET" "$MSG" 2>&1 >/dev/null)"; then
  echo "$TARGET 에 보냄 (${#MSG}자)"
  exit 0
else
  RC=$?
fi

REASON="$(printf '%s' "$ERR" | jq -r '.error.message // empty' 2>/dev/null)" || REASON=""
REASON="${REASON:-$(printf '%s' "$ERR" | head -n 1)}"
case "$RC" in
  3) echo "$TARGET 터미널이 없습니다: ${REASON:-not_found}" ;;
  9) echo "$TARGET 은 사람 확인을 기다리는 중(blocked)이라 보내지 않았습니다: $REASON" ;;
  10) echo "$TARGET 이 idle이 아니라 보내지 않았습니다: $REASON" ;;
  11) echo "$TARGET 은 이미 끝난 터미널입니다: $REASON" ;;
  *) echo "$TARGET 에 보내지 못했습니다 (hc exit $RC): ${REASON:-원인 미상}" ;;
esac
exit 1
