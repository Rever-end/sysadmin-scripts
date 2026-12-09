#!/usr/bin/env bash
# =============================================================================
# nginx/hardening.sh - аудит и (в дальнейшем) аккуратная правка nginx
#
# Сейчас умеет только --report: читает действующую конфигурацию (nginx -T)
# и печатает карту доступа. Ничего не меняет, ничего не перезагружает.
#
#   nginx-hardening                 то же, что --report
#   nginx-hardening --report        карта доступа по всем vhost'ам
#   nginx-hardening --help
# =============================================================================
set -euo pipefail

SCRIPT_NAME="nginx-hardening"
SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "${SELF_DIR}/../lib/common.sh" ]; then
  # shellcheck source=lib/common.sh
  . "${SELF_DIR}/../lib/common.sh"
elif [ -f /usr/local/lib/sysadmin/common.sh ]; then
  # shellcheck source=/dev/null
  . /usr/local/lib/sysadmin/common.sh
else
  echo "не найден lib/common.sh" >&2
  exit 1
fi

usage() {
  cat <<'EOF'
nginx-hardening - аудит и правка nginx.

  nginx-hardening [--report]   карта доступа: vhost'ы, TLS, basic auth, локации
  nginx-hardening --help       эта справка

Пока реализован только --report: ничего не меняет и не перезагружает.
Режимы правки (TLS-профиль, HSTS, basic auth, auth-off) появятся после
того, как посмотрим карту на живом узле.
EOF
  sv_common_help
}

# --- отчёт ------------------------------------------------------------------
ng_report() {
  sv_require_root
  sv_require_cmd nginx
  sv_init "$SCRIPT_NAME"
  ng_dump="$(mktemp "${TMPDIR:-/tmp}/nginx-dump.XXXXXX")"
  if ! nginx -T >"$ng_dump" 2>/dev/null; then
    rm -f "$ng_dump"
    sv_die "nginx -T не прошёл - конфигурация битая, сначала почини её"
  fi

  sv_head "nginx $(nginx -v 2>&1 | awk -F/ '{print $2}')"

  local tokens hsts stofl
  tokens="$(grep -c 'server_tokens off' "$ng_dump" || true)"
  hsts="$(grep -c 'Strict-Transport-Security' "$ng_dump" || true)"
  stofl="$(grep -c 'ssl_stapling on' "$ng_dump" || true)"
  sv_kv "server_tokens" "$([ "$tokens" -gt 0 ] && printf 'off' || printf 'on (светит версию)')"
  sv_kv "hsts" "$([ "$hsts" -gt 0 ] && printf 'настроен' || printf 'нет')"
  sv_kv "ocsp stapling" "$([ "$stofl" -gt 0 ] && printf 'включён' || printf 'нет')"

  awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }

    /^# configuration file / { file = $4; sub(/:$/, "", file); next }

    {
      line = $0
      sub(/#.*/, "", line)
      line = trim(line)
      if (line == "") next

      lb = (index(line, "{") > 0)
      rb = (index(line, "}") > 0)

      if (lb) {
        depth++
        if (line ~ /^server[ \t]*\{/) {
          in_server = 1
          sdepth = depth
          srv_file = file
          srv_name = ""; srv_listen = ""; srv_cert = ""; srv_auth = ""
          locs = ""
          loc = ""
          next
        }
        if (in_server && depth == sdepth + 1 && line ~ /^location /) {
          loc = line
          sub(/[ \t]*\{[ \t]*$/, "", loc)
          sub(/^location[ \t]+/, "", loc)
          loc_proxy = ""; loc_auth = ""
          next
        }
        next
      }

      if (rb) {
        if (in_server && loc != "" && depth == sdepth + 1) {
          locs = locs sprintf("    %-26s %-30s auth: %s\n", loc, (loc_proxy == "" ? "-" : loc_proxy), (loc_auth == "" ? "наследуется" : loc_auth))
          loc = ""
        }
        if (in_server && depth == sdepth) {
          printf "\nvhost %s  (%s)\n", (srv_name == "" ? "(без server_name)" : srv_name), trim(srv_listen)
          printf "  файл      %s\n", srv_file
          printf "  слушает   %s\n", trim(srv_listen)
          if (srv_cert != "") printf "  сертификат %s\n", srv_cert
          printf "  auth      %s\n", (srv_auth == "" ? "выключен" : srv_auth)
          printf "  locations\n"
          printf "%s", locs
          in_server = 0
        }
        depth--
        next
      }

      if (loc != "" && depth == sdepth + 1) {
        if (line ~ /^proxy_pass /) {
          v = line; sub(/;.*/, "", v); sub(/^proxy_pass[ \t]+/, "", v); loc_proxy = v
        } else if (line ~ /^auth_basic /) {
          v = line; sub(/;.*/, "", v); sub(/^auth_basic[ \t]+/, "", v); loc_auth = v
        } else if (line ~ /^root /) {
          v = line; sub(/;.*/, "", v); sub(/^root[ \t]+/, "", v); loc_proxy = "root " v
        } else if (line ~ /^return /) {
          v = line; sub(/;.*/, "", v); sub(/^return[ \t]+/, "", v); loc_proxy = "return " v
        }
        next
      }

      if (in_server && depth == sdepth) {
        if (line ~ /^server_name /) {
          v = line; sub(/;.*/, "", v); sub(/^server_name[ \t]+/, "", v)
          srv_name = (srv_name == "" ? v : srv_name ", " v)
        } else if (line ~ /^listen /) {
          v = line; sub(/;.*/, "", v); sub(/^listen[ \t]+/, "", v)
          srv_listen = srv_listen " " v
        } else if (line ~ /^ssl_certificate /) {
          v = line; sub(/;.*/, "", v); sub(/^ssl_certificate[ \t]+/, "", v); srv_cert = v
        } else if (line ~ /^auth_basic /) {
          v = line; sub(/;.*/, "", v); sub(/^auth_basic[ \t]+/, "", v); srv_auth = v
        }
        next
      }
    }
  ' "$ng_dump"

  rm -f "$ng_dump"
  printf '\n'
  sv_log "ничего не изменено - это только отчёт"
}

# --- разбор флагов ----------------------------------------------------------
MODE="report"
while [ "$#" -gt 0 ]; do
  case "${1:-}" in
    --report) MODE="report"; shift ;;
    -h | --help) usage; exit 0 ;;
    --dry-run | --no-dry-run | -y | --yes | --non-interactive | --batch | --interactive | --debug)
      shift
      ;;
    *)
      sv_die "неизвестный флаг: $1 (пока реализован только --report)"
      ;;
  esac
done

case "$MODE" in
  report) ng_report ;;
  *) sv_die "режим ${MODE} не реализован" ;;
esac
