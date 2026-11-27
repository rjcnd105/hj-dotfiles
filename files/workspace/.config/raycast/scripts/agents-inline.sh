#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Herdr 에이전트 현황
# @raycast.mode inline
# @raycast.refreshTime 1m

# Optional parameters:
# @raycast.packageName Herdr
# @raycast.icon 🐑
# @raycast.description hc ls를 읽어 working / idle / done 에이전트 수와 blocked·error(있을 때)를 Raycast 목록에 한 줄로 띄운다

export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/etc/profiles/per-user/$USER/bin:/usr/local/bin:/usr/bin:/bin"
set -uo pipefail

if ! . "${BASH_SOURCE[0]%/*}/.lib/herdr.sh"; then
  echo "공통 Herdr 헬퍼(.lib/herdr.sh)를 읽지 못했습니다"
  exit 1
fi

# hc 미설치, Herdr 응답 없음, 출력 해석 실패를 각각 다른 문구로 알린다.
if ! herdr_ls_json; then
  echo "$HERDR_ERR"
  exit 1
fi

if ! LINE="$(printf '%s' "$HERDR_JSON" | jq -r '
  def n($k): map(select(. == $k)) | length;
  [.terminals[] | .status | select(. != null)] as $s
  | ($s | n("blocked")) as $b
  | ($s | n("error")) as $e
  | "▶ \($s | n("working")) working · ⏸ \($s | n("idle")) idle · ✓ \($s | n("done")) done"
    + (if $b > 0 then " · ✋ \($b) blocked" else "" end)
    + (if $e > 0 then " · ✗ \($e) error" else "" end)')"; then
  echo "에이전트 상태를 집계하지 못했습니다(jq 실패)"
  exit 1
fi
printf '%s\n' "$LINE"
