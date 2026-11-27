#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title Herdr 에이전트 목록
# @raycast.mode fullOutput

# Optional parameters:
# @raycast.packageName Herdr
# @raycast.icon 🐑
# @raycast.description idle·blocked·error·working 에이전트의 상태, 전송 가능 여부(idle만), 주소, 위치, 시작 경로를 표로 본다 (주소는 "에이전트에게 클립보드 보내기"에 쓴다)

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

# 전송 열: "에이전트에게 클립보드 보내기"는 hc send --if idle이라 idle만 받는다.
# 시작 경로: hc ls의 .cwd는 터미널을 연 폴더다. 이후 이동한 현재 폴더는 보장하지 않는다.
if ! ROWS="$(printf '%s' "$HERDR_JSON" | jq -r '
  def rank: {"idle": 0, "blocked": 1, "error": 2, "working": 3}[.] // 9;
  [.terminals[] | select(.status == "idle" or .status == "blocked" or .status == "error" or .status == "working")]
  | sort_by((.status | rank), .address)
  | .[]
  | [.status,
     (if .status == "idle" then "가능" else "-" end),
     .address,
     (.agent // "-"),
     (.where // "-"),
     ((.cwd // "-") | sub("^/Users/[^/]+"; "~"))]
  | @tsv')"; then
  echo "에이전트 목록을 만들지 못했습니다(jq 실패)"
  exit 1
fi
DONE_COUNT="$(printf '%s' "$HERDR_JSON" | jq '[.terminals[] | select(.status == "done")] | length')" || DONE_COUNT="?"

if [ -z "$ROWS" ]; then
  echo "idle·blocked·error·working 상태의 에이전트가 없습니다 (done ${DONE_COUNT}개)"
  exit 0
fi

TAB="$(printf '\t')"
if ! { printf '상태\t전송\t주소\t에이전트\t위치\t시작 경로\n'; printf '%s\n' "$ROWS"; } | column -t -s "$TAB"; then
  echo "표를 출력하지 못했습니다(column 실패)"
  exit 1
fi
echo
echo "전송 가능: idle만. done ${DONE_COUNT}개는 목록에서 뺐습니다. 시작 경로는 터미널을 연 폴더입니다."
