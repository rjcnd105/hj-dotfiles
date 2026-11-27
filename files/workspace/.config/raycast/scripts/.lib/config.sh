# shellcheck shell=bash
# Raycast Script Command가 아니다: 메타데이터와 실행 비트가 없고 숨김 폴더에 있다.
# 사내 호스트·워크스페이스·레포명은 gitignored .mise.toml의 [env]에만 둔다.
# Raycast는 mise 셸 훅 없이 스크립트를 실행하므로 [env] 표를 여기서 직접 읽는다. eval을 쓰지 않는다.
# 값 우선순위: 비어 있지 않은 환경변수 > .mise.toml [env].

case "${BASH_SOURCE[0]}" in
  */*) RC_LIB_DIR="${BASH_SOURCE[0]%/*}" ;;
  *) RC_LIB_DIR=. ;;
esac
# scripts 폴더가 심링크여도 물리 경로로 따라가 repo의 raycast 폴더를 가리킨다.
RC_LIB_DIR="$(cd -P "$RC_LIB_DIR" 2>/dev/null && pwd)" || return 1
RC_RAYCAST_DIR="$(cd -P "$RC_LIB_DIR/../.." 2>/dev/null && pwd)" || return 1
RC_FILE=""
RC_ERR=""
RC_LOADED=""

# 설정 파일: RAYCAST_ENV_FILE > $XDG_CONFIG_HOME/raycast/.mise.toml > repo의 raycast/.mise.toml.
rc_config_path() {
  local home_file="${XDG_CONFIG_HOME:-$HOME/.config}/raycast/.mise.toml"
  if [ -n "${RAYCAST_ENV_FILE:-}" ]; then
    printf '%s' "$RAYCAST_ENV_FILE"
  elif [ -f "$home_file" ]; then
    printf '%s' "$home_file"
  else
    printf '%s' "$RC_RAYCAST_DIR/.mise.toml"
  fi
}

# TOML의 [env] 표에서 "KEY = 값" 줄만 "KEY<US>값"으로 출력한다.
# 지원: 기본 문자열("..."; \" \\ \t), 리터럴 문자열('...'), 따옴표 없는 값, 줄 끝 주석.
# 여러 줄 문자열·배열·인라인 표·점 있는 키는 경고하고 건너뛴다. 같은 키는 처음 값을 쓴다.
_rc_parse_env_table() {
  LC_ALL=C awk '
    function warn(msg) { printf "config.sh: %s:%d: %s\n", FILENAME, FNR, msg > "/dev/stderr" }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^[ \t]*(#.*)?$/) next
      if (line ~ /^[ \t]*\[/) {
        h = line
        sub(/[ \t]*#.*$/, "", h)
        gsub(/[ \t]/, "", h)
        in_env = (h == "[env]")
        next
      }
      if (!in_env) next
      eq = index(line, "=")
      if (eq == 0) { warn("= 없는 줄은 건너뜀"); next }
      key = substr(line, 1, eq - 1)
      sub(/^[ \t]+/, "", key)
      sub(/[ \t]+$/, "", key)
      if (key !~ /^[A-Za-z_][A-Za-z0-9_]*$/) { warn("지원하지 않는 키: " key); next }
      v = substr(line, eq + 1)
      sub(/^[ \t]+/, "", v)
      c = substr(v, 1, 1)
      val = ""
      rest = ""
      if (c == "\"") {
        if (substr(v, 1, 3) == "\"\"\"") { warn(key ": 여러 줄 문자열은 지원하지 않음"); next }
        n = length(v)
        i = 2
        closed = 0
        bad = 0
        while (i <= n) {
          ch = substr(v, i, 1)
          if (ch == "\\") {
            nx = substr(v, i + 1, 1)
            if (nx == "\"" || nx == "\\") { val = val nx; i += 2; continue }
            if (nx == "t") { val = val "\t"; i += 2; continue }
            bad = 1
            break
          }
          if (ch == "\"") { closed = 1; i++; break }
          val = val ch
          i++
        }
        if (bad) { warn(key ": 지원하지 않는 이스케이프"); next }
        if (!closed) { warn(key ": 닫는 따옴표 없음"); next }
        rest = substr(v, i)
      } else if (c == "\047") {
        if (substr(v, 1, 3) == "\047\047\047") { warn(key ": 여러 줄 문자열은 지원하지 않음"); next }
        r = substr(v, 2)
        e = index(r, "\047")
        if (e == 0) { warn(key ": 닫는 따옴표 없음"); next }
        val = substr(r, 1, e - 1)
        rest = substr(r, e + 1)
      } else if (c == "[" || c == "{") {
        warn(key ": 배열과 인라인 표는 지원하지 않음")
        next
      } else {
        val = v
        sub(/[ \t]*#.*$/, "", val)
        sub(/[ \t]+$/, "", val)
      }
      if (rest !~ /^[ \t]*(#.*)?$/) { warn(key ": 값 뒤에 알 수 없는 내용"); next }
      if (key in seen) { warn(key ": 중복 키, 처음 값을 씀"); next }
      seen[key] = 1
      printf "%s\037%s\n", key, val
    }
  ' "$1"
}

# 설정 파일을 한 번만 읽는다. 파일이 없으면 환경변수만 쓴다(필수 값 검사는 rc_require가 한다).
# RAYCAST_ENV_FILE을 지정했는데 파일이 없으면 RC_ERR를 채우고 1을 돌려준다.
rc_load() {
  local key val
  [ -n "$RC_LOADED" ] && return 0
  RC_LOADED=1
  RC_FILE="$(rc_config_path)"
  if [ -n "${RAYCAST_ENV_FILE:-}" ] && [ ! -f "$RAYCAST_ENV_FILE" ]; then
    RC_ERR="RAYCAST_ENV_FILE=$RAYCAST_ENV_FILE 파일이 없습니다"
    return 1
  fi
  [ -f "$RC_FILE" ] || return 0
  while IFS=$'\037' read -r key val; do
    printf -v "RCV_$key" '%s' "$val"
  done < <(_rc_parse_env_table "$RC_FILE")
  return 0
}

# 값 하나를 출력한다. 이름은 호출하는 쪽의 상수이거나 검증한 이름이어야 한다.
rc_get() {
  local cfg="RCV_$1"
  if [ -n "${!1:-}" ]; then
    printf '%s' "${!1}"
  else
    printf '%s' "${!cfg:-}"
  fi
}

# 필수 값이 비었을 때의 한 줄 안내. Raycast silent 모드는 마지막 줄만 보여 준다.
rc_missing_message() {
  local where="$RC_FILE 없음"
  [ -f "$RC_FILE" ] && where="읽은 파일: $RC_FILE"
  printf '설정 필요: %s — %s/.mise.template.toml을 .mise.toml로 복사해 값을 채우세요 (%s)\n' "$*" "$RC_RAYCAST_DIR" "$where"
}

# 이름들 중 빈 값이 있으면 안내를 출력하고 1을 돌려준다.
rc_require() {
  local name missing=""
  for name in "$@"; do
    [ -n "$(rc_get "$name")" ] || missing="$missing $name"
  done
  [ -z "$missing" ] && return 0
  rc_missing_message ${missing# }
  return 1
}
