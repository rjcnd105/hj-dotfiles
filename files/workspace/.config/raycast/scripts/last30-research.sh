#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title last30 리서치
# @raycast.mode fullOutput

# Optional parameters:
# @raycast.packageName Research
# @raycast.icon 📡
# @raycast.description HTTP/API 모드(--no-browser)로 최근 N일의 HN·GitHub·Reddit 등 커뮤니티 글을 모아 JSON으로 저장하고 경로를 클립보드에 넣는다
# @raycast.argument1 { "type": "text", "placeholder": "주제" }
# @raycast.argument2 { "type": "dropdown", "placeholder": "기간", "data": [{"title": "30일", "value": "30"}, {"title": "7일", "value": "7"}, {"title": "90일", "value": "90"}] }

export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/etc/profiles/per-user/$USER/bin:/usr/local/bin:/usr/bin:/bin"
set -uo pipefail

Q="$(printf '%s' "${1:-}" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
DAYS="${2:-}"
DAYS="${DAYS:-30}"
OUT_DIR="${LAST30_OUT_DIR:-$HOME/Downloads}"

if [ -z "$Q" ]; then
  echo "주제를 입력하세요"
  exit 1
fi
if [[ ! $DAYS =~ ^[0-9]+$ ]]; then
  echo "기간은 숫자(일)여야 합니다: $DAYS"
  exit 1
fi

# 파일 이름: 영문 슬러그(한글만 있으면 query) + 전체 질의 해시 + 초 단위 시각.
# 해시로 한글 질의·같은 40자 접두 질의를 가르고, 같은 질의의 동시 실행은 아래 게시 단계에서 가른다.
SLUG="$(printf '%s' "$Q" | LC_ALL=C tr -cs 'A-Za-z0-9' '-' | sed -E 's/^-+//; s/-+$//' | cut -c1-40 | sed -E 's/-+$//')"
HASH="$(printf '%s' "$Q" | shasum -a 256 | cut -c1-8)"
BASE="last30-${SLUG:-query}-${HASH}-$(date '+%Y%m%d-%H%M%S')"

run_last30() {
  last30 search --days "$DAYS" --no-browser --format json --per-source 50 --max-per-source 50 --max-items 300 -o "$1" -- "$Q"
}

if [ -n "${DRY_RUN:-}" ]; then
  printf '%q ' last30 search --days "$DAYS" --no-browser --format json --per-source 50 --max-per-source 50 --max-items 300 -o "$OUT_DIR/.$BASE.XXXXXX" -- "$Q"
  echo
  echo "게시 예정: $OUT_DIR/$BASE.json (이미 있으면 -2, -3 …)"
  exit 0
fi

if ! command -v last30 >/dev/null 2>&1; then
  echo "last30 명령을 찾지 못했습니다 (PATH: $PATH)"
  exit 1
fi
if ! mkdir -p "$OUT_DIR"; then
  echo "저장 폴더를 만들지 못했습니다: $OUT_DIR"
  exit 1
fi
if ! TMP="$(mktemp "$OUT_DIR/.$BASE.XXXXXX")"; then
  echo "임시 파일을 만들지 못했습니다: $OUT_DIR"
  exit 1
fi
# 게시 전 실패나 중단이면 임시 파일을 지운다. 게시 뒤에는 최종 파일만 남는다.
trap 'rm -f "$TMP"' EXIT

echo "모드: HTTP/API (--no-browser, 브라우저 수집 제외) · 최근 ${DAYS}일 · $Q"
if ! run_last30 "$TMP"; then
  echo "last30 실행 실패: 결과를 저장하지 않았습니다"
  exit 1
fi
if ! jq -e 'type == "object" and (.sources | type == "array") and (.items | type == "array")' "$TMP" >/dev/null 2>&1; then
  echo "last30 결과가 올바른 JSON이 아닙니다(jq 검증 실패): 결과를 저장하지 않았습니다"
  exit 1
fi
chmod 644 "$TMP" 2>/dev/null || true

# ln은 대상이 있으면 실패하므로 기존 파일을 덮어쓰지 않고 이름을 원자적으로 예약한다.
FINAL="$OUT_DIR/$BASE.json"
n=1
while ! ln "$TMP" "$FINAL" 2>/dev/null; do
  if [ ! -e "$FINAL" ] || [ "$n" -ge 100 ]; then
    echo "저장 실패: $FINAL 에 게시하지 못했습니다"
    exit 1
  fi
  n=$((n + 1))
  FINAL="$OUT_DIR/$BASE-$n.json"
done
rm -f "$TMP"

if ! SUMMARY="$(jq -r '
  (.sources[] | "\(.status)\t\(.source)\tkept=\(.kept)\t\(.note // "")"),
  "",
  "항목 \(.items | length)건 · ok 아닌 소스 \([.sources[] | select(.status != "ok")] | length)개 / 전체 \(.sources | length)개"' "$FINAL")"; then
  echo "저장: $FINAL"
  echo "결과 요약을 읽지 못했습니다(jq 실패)"
  exit 1
fi
printf '%s\n' "$SUMMARY"
ITEMS="$(jq '.items | length' "$FINAL")"
if [ "$ITEMS" = "0" ]; then
  echo "수집 결과 0건: 파일은 저장했지만 비어 있습니다(소스 상태를 확인하세요)"
fi

echo
if ! printf '%s' "$FINAL" | pbcopy; then
  echo "저장: $FINAL"
  echo "경로를 클립보드에 넣지 못했습니다(pbcopy 실패)"
  exit 1
fi
echo "저장: $FINAL (경로를 클립보드에 넣었습니다)"
