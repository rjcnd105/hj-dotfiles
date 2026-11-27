# shellcheck shell=bash
# Raycast Script Command가 아니다: 메타데이터와 실행 비트가 없고 숨김 폴더에 있다.
# pr-find.sh, simple-pr-preview.sh가 source해서 --from 값을 같은 규칙으로 고른다.

# 입력(인자 또는 클립보드)에서 simple-pr --from 값을 골라 PR_FROM 배열에 넣는다.
# - 비공백 줄이 하나이고 공백 없는 한 토큰이면 그대로 쓴다. 정확한 브랜치명을 보존하고,
#   Jira 키 하나(abc-123)만 대문자로 맞춘다.
# - 문장, 키 목록, 여러 줄이면 Jira 키를 중복 없이 모두 뽑는다.
# - 키가 없으면 첫 비공백 줄을 앞뒤 공백 없이 쓴다.
# 쓸 값이 없으면 1을 돌려준다.
pr_from_input() {
  local clean first count key
  PR_FROM=()
  clean="$(printf '%s' "$1" | tr -d '\r')"
  first="$(printf '%s\n' "$clean" | awk 'NF { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, ""); print; exit }')"
  [ -n "$first" ] || return 1
  count="$(printf '%s\n' "$clean" | awk 'NF { n++ } END { print n + 0 }')"

  if [ "$count" = "1" ] && [[ $first != *[[:space:]]* ]]; then
    if [[ $first =~ ^[A-Za-z][A-Za-z0-9_]+-[0-9]+$ ]]; then
      PR_FROM=("$(printf '%s' "$first" | tr '[:lower:]' '[:upper:]')")
    else
      PR_FROM=("$first")
    fi
    return 0
  fi

  while IFS= read -r key; do
    [ -n "$key" ] && PR_FROM+=("$key")
  done < <(printf '%s\n' "$clean" | grep -oiE '[A-Z][A-Z0-9_]+-[0-9]+' | tr '[:lower:]' '[:upper:]' | awk '!seen[$0]++')

  if [ "${#PR_FROM[@]}" -eq 0 ]; then
    PR_FROM=("$first")
  fi
  return 0
}
