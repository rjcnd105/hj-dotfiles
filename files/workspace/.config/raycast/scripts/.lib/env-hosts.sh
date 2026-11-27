# shellcheck shell=bash
# Raycast Script Command가 아니다: 메타데이터와 실행 비트가 없고 숨김 폴더에 있다.
# env-switch.sh, qa-evidence.sh, smart-jump.sh가 source해서 같은 등록 표를 쓴다.
# 등록 표는 .mise.toml [env]에서 읽는다(config.sh). 이 파일에는 호스트를 적지 않는다.
# /bin/bash 3.2 호환을 위해 연관 배열을 쓰지 않는다.

. "${BASH_SOURCE[0]%/*}/config.sh" || return 1

# "서비스군 환경 origin": 환경 판별 기준이자 환경 전환 목적지.
# origin에 포트가 있으면 포트까지 같아야 이 항목으로 판별한다.
ENV_HOSTS_ORIGINS=()
# "host[:port] 서비스군 환경": 판별 전용 별칭. 전환 목적지로는 쓰지 않는다.
ENV_HOSTS_ALIASES=()
# 경로 앞단에서 로케일로 보는 값, 로케일을 바꾸는 서비스군, 경로로 서비스군을 가르는 규칙.
ENV_HOSTS_LOCALES=""
ENV_HOSTS_LOCALE_FAMILIES=""
ENV_HOSTS_PATH_ROUTES=()

# .mise.toml [env]에서 등록 표를 만든다. 설정이 비었거나 형식이 틀리면 한 줄 안내를 출력하고 1을 돌려준다.
#   RAYCAST_ENV_FAMILIES        서비스군 이름 목록. 같은 origin을 여러 서비스군이 공유하면 앞의 것을 고른다.
#   RAYCAST_ENV_ORIGINS_<NAME>  "환경=origin" 목록. <NAME>은 서비스군 이름을 대문자로, -를 _로 바꾼 것.
#   RAYCAST_ENV_ALIASES         "host[:port]=서비스군/환경" 목록(판별 전용).
#   RAYCAST_LOCALES             경로 앞단 로케일 목록(예: kr/ko us/en).
#   RAYCAST_LOCALE_FAMILIES     로케일을 바꾸는 서비스군 목록.
#   RAYCAST_PATH_ROUTES         "서비스군:/세그먼트=서비스군" 목록. 첫 세그먼트가 정확히 같으면 서비스군을 바꾼다.
env_hosts_load() {
  local family var spec env origin item target
  local re_name='^[A-Za-z0-9_-]+$'
  local re_origin='^[Hh][Tt][Tt][Pp][Ss]?://[^/?#[:space:]]+$'
  local re_alias_target='^[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$'
  local re_route='^[A-Za-z0-9_-]+:/[^=[:space:]]+=[A-Za-z0-9_-]+$'
  local families=() specs=() aliases=() routes=()

  if ! rc_load; then
    printf '%s\n' "$RC_ERR"
    return 1
  fi
  rc_require RAYCAST_ENV_FAMILIES || return 1

  ENV_HOSTS_ORIGINS=()
  ENV_HOSTS_ALIASES=()
  read -r -a families <<<"$(rc_get RAYCAST_ENV_FAMILIES)"
  for family in ${families[@]+"${families[@]}"}; do
    if [[ ! $family =~ $re_name ]]; then
      printf 'RAYCAST_ENV_FAMILIES의 서비스군 이름이 잘못됐습니다: %s\n' "$family"
      return 1
    fi
    var="RAYCAST_ENV_ORIGINS_$(printf '%s' "$family" | tr 'abcdefghijklmnopqrstuvwxyz-' 'ABCDEFGHIJKLMNOPQRSTUVWXYZ_')"
    rc_require "$var" || return 1
    read -r -a specs <<<"$(rc_get "$var")"
    for spec in ${specs[@]+"${specs[@]}"}; do
      env="${spec%%=*}"
      origin="${spec#*=}"
      if [ "$env" = "$spec" ] || [[ ! $env =~ $re_name ]] || [[ ! $origin =~ $re_origin ]]; then
        printf '%s 항목 형식이 잘못됐습니다: %s (환경=https://host[:port])\n' "$var" "$spec"
        return 1
      fi
      ENV_HOSTS_ORIGINS+=("$family $env $(printf '%s' "$origin" | tr '[:upper:]' '[:lower:]')")
    done
  done

  read -r -a aliases <<<"$(rc_get RAYCAST_ENV_ALIASES)"
  for item in ${aliases[@]+"${aliases[@]}"}; do
    target="${item#*=}"
    if [ "$target" = "$item" ] || [ -z "${item%%=*}" ] || [[ ! $target =~ $re_alias_target ]]; then
      printf 'RAYCAST_ENV_ALIASES 항목 형식이 잘못됐습니다: %s (host[:port]=서비스군/환경)\n' "$item"
      return 1
    fi
    ENV_HOSTS_ALIASES+=("$(printf '%s' "${item%%=*}" | tr '[:upper:]' '[:lower:]') ${target%%/*} ${target#*/}")
  done

  read -r -a routes <<<"$(rc_get RAYCAST_PATH_ROUTES)"
  for item in ${routes[@]+"${routes[@]}"}; do
    if [[ ! $item =~ $re_route ]]; then
      printf 'RAYCAST_PATH_ROUTES 항목 형식이 잘못됐습니다: %s (서비스군:/세그먼트=서비스군)\n' "$item"
      return 1
    fi
  done
  ENV_HOSTS_PATH_ROUTES=(${routes[@]+"${routes[@]}"})
  ENV_HOSTS_LOCALES="$(rc_get RAYCAST_LOCALES)"
  ENV_HOSTS_LOCALE_FAMILIES="$(rc_get RAYCAST_LOCALE_FAMILIES)"
  return 0
}

# URL을 나눈다. 성공하면 EH_SCHEME, EH_AUTHORITY, EH_HOST(소문자, 포트 제외),
# EH_PORT(명시한 포트 또는 빈 값), EH_REST(경로·쿼리·해시)를 채운다.
env_hosts_split_url() {
  local re='^([Hh][Tt][Tt][Pp][Ss]?)://([^/?#]+)(.*)$' hostport
  EH_SCHEME="" EH_AUTHORITY="" EH_HOST="" EH_PORT="" EH_REST=""
  [[ $1 =~ $re ]] || return 1
  EH_SCHEME="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
  EH_AUTHORITY="${BASH_REMATCH[2]}"
  EH_REST="${BASH_REMATCH[3]}"
  hostport="${EH_AUTHORITY##*@}"
  if [[ $hostport =~ ^(\[[^]]*\])(:([0-9]+))?$ ]] || [[ $hostport =~ ^([^:]+)(:([0-9]*))?$ ]]; then
    EH_HOST="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
    EH_PORT="${BASH_REMATCH[3]}"
  else
    return 1
  fi
  [ -n "$EH_HOST" ]
}

# 표 항목 하나("host[:port]" 또는 origin)와 현재 EH_HOST/EH_PORT/EH_SCHEME을 비교한다.
_env_hosts_match() {
  local spec="${1#*://}" host port default_port=443
  host="${spec%%:*}"
  port=""
  case "$spec" in *:*) port="${spec##*:}" ;; esac
  [ "$host" = "$EH_HOST" ] || return 1
  # 포트 없는 항목은 호스트만 같으면 된다(:8443 같은 로컬 포트에서도 전환 가능).
  [ -z "$port" ] && return 0
  [ "$EH_SCHEME" = "http" ] && default_port=80
  [ "${EH_PORT:-$default_port}" = "$port" ]
}

# env_hosts_split_url 뒤에 부른다. 등록 호스트면 EH_FAMILY, EH_ENV를 채우고 0을 돌려준다.
# 같은 origin을 여러 서비스군이 공유하면 표에서 먼저 나온 서비스군을 고른다.
env_hosts_lookup() {
  local entry family env origin alias
  EH_FAMILY="" EH_ENV=""
  for entry in ${ENV_HOSTS_ORIGINS[@]+"${ENV_HOSTS_ORIGINS[@]}"}; do
    read -r family env origin <<<"$entry"
    if _env_hosts_match "$origin"; then
      EH_FAMILY="$family" EH_ENV="$env"
      return 0
    fi
  done
  for entry in ${ENV_HOSTS_ALIASES[@]+"${ENV_HOSTS_ALIASES[@]}"}; do
    read -r alias family env <<<"$entry"
    if _env_hosts_match "$alias"; then
      EH_FAMILY="$family" EH_ENV="$env"
      return 0
    fi
  done
  return 1
}

# 등록 표를 기준으로 환경 이름만 낸다: 등록 환경, 미등록 loopback은 local, 나머지는 unknown.
env_hosts_env_name() {
  if env_hosts_lookup; then
    printf '%s' "$EH_ENV"
  else
    case "$EH_HOST" in
      localhost | 127.0.0.1 | "[::1]") printf 'local' ;;
      *) printf 'unknown' ;;
    esac
  fi
}

# 서비스군과 환경으로 전환 목적지 origin을 출력한다. 규칙이 없으면 아무것도 출력하지 않는다.
env_hosts_origin_for() {
  local entry family env origin
  for entry in ${ENV_HOSTS_ORIGINS[@]+"${ENV_HOSTS_ORIGINS[@]}"}; do
    read -r family env origin <<<"$entry"
    if [ "$family" = "$1" ] && [ "$env" = "$2" ]; then
      printf '%s' "$origin"
      return 0
    fi
  done
  return 1
}

# 경로 규칙으로 서비스군을 고쳐 출력한다. 첫 세그먼트가 정확히 같을 때만 바꾼다(/lab과 /laboratory는 다르다).
env_hosts_route_family() {
  local family="$1" rest="$2" rule seg
  for rule in ${ENV_HOSTS_PATH_ROUTES[@]+"${ENV_HOSTS_PATH_ROUTES[@]}"}; do
    [ "${rule%%:*}" = "$family" ] || continue
    seg="${rule#*:}"
    seg="${seg%%=*}"
    case "$rest" in
      "$seg" | "$seg"/* | "$seg"\?* | "$seg"\#*)
        printf '%s' "${rule##*=}"
        return 0
        ;;
    esac
  done
  printf '%s' "$family"
}

# 로케일을 바꾸는 서비스군인지 본다.
env_hosts_has_locale() {
  case " $ENV_HOSTS_LOCALE_FAMILIES " in *" $1 "*) [ -n "$1" ] ;; *) return 1 ;; esac
}

# 경로 앞단이 등록 로케일(/kr/ko 등)이면 EH_LOCALE과 나머지 EH_TAIL을 채운다.
# 등록되지 않은 두 세그먼트(/new/in 등)는 로케일로 보지 않는다.
env_hosts_strip_locale() {
  local rest="$1" loc locales=()
  EH_LOCALE="" EH_TAIL="$rest"
  read -r -a locales <<<"$ENV_HOSTS_LOCALES"
  for loc in ${locales[@]+"${locales[@]}"}; do
    case "$rest" in
      "/$loc" | "/$loc"/* | "/$loc"\?* | "/$loc"\#*)
        EH_LOCALE="$loc"
        EH_TAIL="${rest#/"$loc"}"
        return 0
        ;;
    esac
  done
  return 1
}
