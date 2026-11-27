# shellcheck shell=bash
# Raycast Script Command가 아니다: 메타데이터와 실행 비트 없이 bash로 부른다.
#   bash scripts/.lib/render-json.sh [출력 폴더]   (raycast 폴더에서. 또는 mise run render)
# raycast/*.template.json의 ${NAME}을 .mise.toml [env] 값(환경변수가 있으면 그 값)으로 바꿔
# 같은 이름의 gitignored *.json(quicklinks.json, snippets.json)을 만든다. 값은 JSON 문자열로 이스케이프한다.
# 빈 값이나 정의되지 않은 이름이 하나라도 있으면 아무 파일도 쓰지 않는다.

export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:/etc/profiles/per-user/${USER:-$(id -un)}/bin:/usr/local/bin:/usr/bin:/bin"
set -uo pipefail

if ! . "${BASH_SOURCE[0]%/*}/config.sh"; then
  echo "설정 로더(.lib/config.sh)를 읽지 못했습니다"
  exit 1
fi
if ! rc_load; then
  printf '%s\n' "$RC_ERR"
  exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "jq를 찾지 못했습니다(렌더링 결과 JSON 검증에 필요)"
  exit 1
fi

OUT_DIR="${1:-$RC_RAYCAST_DIR}"
if [ ! -d "$OUT_DIR" ]; then
  echo "출력 폴더가 없습니다: $OUT_DIR"
  exit 1
fi

TEMPLATES=()
for tpl in "$RC_RAYCAST_DIR"/*.template.json; do
  [ -f "$tpl" ] && TEMPLATES+=("$tpl")
done
if [ "${#TEMPLATES[@]}" -eq 0 ]; then
  echo "템플릿이 없습니다: $RC_RAYCAST_DIR/*.template.json"
  exit 1
fi

# 모든 템플릿의 이름을 먼저 모아 빈 값을 한 번에 알린다.
NAMES="$(grep -ohE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "${TEMPLATES[@]}" | sed -e 's/^\${//' -e 's/}$//' | sort -u | tr '\n' ' ')"
ENV_ARGS=()
MISSING=""
for name in $NAMES; do
  value="$(rc_get "$name")"
  if [ -z "$value" ]; then
    MISSING="$MISSING $name"
  else
    ENV_ARGS+=("RCR_$name=$value")
  fi
done
if [ -n "$MISSING" ]; then
  rc_missing_message ${MISSING# }
  exit 1
fi

TMPS=()
cleanup() {
  [ "${#TMPS[@]}" -gt 0 ] && rm -f "${TMPS[@]}"
}
trap cleanup EXIT

# 1단계: 모든 템플릿을 임시 파일로 렌더링하고 검증한다. 하나라도 실패하면 아무것도 바꾸지 않는다.
OUTS=()
for tpl in "${TEMPLATES[@]}"; do
  base="${tpl##*/}"
  out="$OUT_DIR/${base%.template.json}.json"
  if ! tmp="$(mktemp "$OUT_DIR/.${base%.template.json}.json.XXXXXX")"; then
    echo "임시 파일을 만들지 못했습니다: $OUT_DIR"
    exit 1
  fi
  TMPS+=("$tmp")
  if ! env ${ENV_ARGS[@]+"${ENV_ARGS[@]}"} LC_ALL=C awk -v names="$NAMES" '
    function jesc(s,   out, i, c) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\") out = out "\\\\"
        else if (c == "\"") out = out "\\\""
        else if (c == "\t") out = out "\\t"
        else out = out c
      }
      return out
    }
    BEGIN {
      n = split(names, list, " ")
      for (i = 1; i <= n; i++) map[list[i]] = jesc(ENVIRON["RCR_" list[i]])
    }
    {
      line = $0
      res = ""
      while ((p = index(line, "${")) > 0) {
        rest = substr(line, p + 2)
        e = index(rest, "}")
        name = (e > 0) ? substr(rest, 1, e - 1) : ""
        if (e == 0 || !(name in map)) {
          printf "%s:%d: 바꿀 수 없는 자리표시자: ${%s\n", FILENAME, FNR, substr(rest, 1, 40) > "/dev/stderr"
          bad = 1
          res = res substr(line, 1, p + 1)
          line = rest
          continue
        }
        res = res substr(line, 1, p - 1) map[name]
        line = substr(rest, e + 1)
      }
      print res line
    }
    END { if (bad) exit 3 }
  ' "$tpl" >"$tmp"; then
    echo "렌더링 실패: $tpl"
    exit 1
  fi
  if ! jq empty "$tmp" 2>/dev/null; then
    echo "렌더링 결과가 올바른 JSON이 아닙니다: $tpl"
    exit 1
  fi
  chmod 644 "$tmp"
  OUTS+=("$out")
done

# 2단계: 바뀐 파일만 교체한다.
for i in "${!OUTS[@]}"; do
  if cmp -s "${TMPS[$i]}" "${OUTS[$i]}"; then
    echo "변경 없음: ${OUTS[$i]}"
  elif mv -f "${TMPS[$i]}" "${OUTS[$i]}"; then
    echo "렌더링: ${OUTS[$i]}"
  else
    echo "쓰기 실패: ${OUTS[$i]}"
    exit 1
  fi
done
