#!/bin/bash

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title simple-pr PR 찾기
# @raycast.mode fullOutput

# Optional parameters:
# @raycast.packageName simple-pr
# @raycast.icon 🔎
# @raycast.description Jira 키 또는 브랜치 키워드로 Bitbucket PR과 연결된 Jira 이슈를 찾는다(simple-pr bitbucket find, 읽기 전용). 비우면 클립보드를, repo를 비우면 simple-pr 기본 repo를 쓴다
# @raycast.argument1 { "type": "text", "placeholder": "ABC-123 · 브랜치 키워드 (비우면 클립보드)", "optional": true }
# @raycast.argument2 { "type": "text", "placeholder": "repo (비우면 기본값)", "optional": true }
# @raycast.argument3 { "type": "text", "placeholder": "도착 브랜치 필터 (예: dev, main)", "optional": true }

export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/etc/profiles/per-user/$USER/bin:/usr/local/bin:/usr/bin:/bin"
set -uo pipefail

if ! . "${BASH_SOURCE[0]%/*}/.lib/pr-input.sh"; then
  echo "공통 입력 규칙(.lib/pr-input.sh)을 읽지 못했습니다"
  exit 1
fi

SRC="${1:-}"
REPO="${2:-}"
TO="${3:-}"

if [ -z "$SRC" ]; then
  if ! SRC="$(pbpaste)"; then
    echo "클립보드를 읽지 못했습니다(pbpaste 실패)"
    exit 1
  fi
fi

# 정확한 브랜치명 한 개는 원문 그대로, 문장·키 목록이면 Jira 키를 모두 넘긴다.
if ! pr_from_input "$SRC"; then
  echo "입력도 클립보드도 비어 있습니다"
  exit 1
fi

CMD=(simple-pr bitbucket find --from "${PR_FROM[@]}" --all)
if [ -n "$TO" ]; then
  CMD+=(--to "$TO")
fi

if [ -n "${DRY_RUN:-}" ]; then
  if [ -n "$REPO" ]; then
    printf 'BITBUCKET_REPO_SLUG=%q ' "$REPO"
  fi
  printf '%q ' "${CMD[@]}"
  echo
  exit 0
fi

if [ -n "$REPO" ]; then
  BITBUCKET_REPO_SLUG="$REPO" "${CMD[@]}"
else
  "${CMD[@]}"
fi
