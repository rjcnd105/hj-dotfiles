# shellcheck shell=bash
# Raycast Script Command가 아니다: 메타데이터와 실행 비트가 없고 숨김 폴더에 있다.
# agents-inline.sh, agents-list.sh가 source해서 hc ls 실패를 같은 방식으로 구분한다.

# 성공하면 HERDR_JSON에 hc ls --json 결과를 넣는다.
# 실패하면 HERDR_ERR에 원인 한 줄을 넣고 hc 미설치는 2, 그 밖의 실패는 1을 돌려준다.
herdr_ls_json() {
  local errf rc msg
  HERDR_JSON="" HERDR_ERR=""
  if ! command -v hc >/dev/null 2>&1; then
    HERDR_ERR="hc 없음 (PATH 확인)"
    return 2
  fi
  if ! errf="$(mktemp "${TMPDIR:-/tmp}/raycast-hc.XXXXXX")"; then
    HERDR_ERR="임시 파일을 만들지 못했습니다"
    return 1
  fi
  HERDR_JSON="$(hc ls --json 2>"$errf")"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    msg="$(jq -r '.error.message // empty' "$errf" 2>/dev/null)" || msg=""
    [ -n "$msg" ] || msg="$(head -n 1 "$errf")"
    rm -f "$errf"
    HERDR_ERR="Herdr 응답 없음 (hc ls exit $rc${msg:+: $msg})"
    return 1
  fi
  rm -f "$errf"
  if ! printf '%s' "$HERDR_JSON" | jq -e '.terminals | type == "array"' >/dev/null 2>&1; then
    HERDR_ERR="hc ls 출력을 해석하지 못했습니다"
    return 1
  fi
  return 0
}
