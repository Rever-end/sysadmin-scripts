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
nginx-hardening - аудит и аккуратная правка nginx.

  nginx-hardening                      карта доступа (то же, что --report)
  nginx-hardening --report             vhost'ы, TLS, basic auth, локации
  nginx-hardening --apply --server-name D [--hsts-max-age N] [--no-ocsp]
                                       добавить в vhost HSTS и OCSP stapling
  nginx-hardening --rollback[=TS]      откатить изменения
  --dry-run                            показать diff, ничего не менять

Правка идёт в маркерном блоке сразу после listen 443. Бэкап, nginx -t,
reload и сверка кода ответа до/после - с автоматическим откатом при расхождении.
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

# --- блок TLS в маркерных границах ------------------------------------------
ng_marker_block() {
  local hsts="$1" ocsp="$2"
  printf '    # >>> sysadmin:nginx-tls >>>\n'
  printf '    # управляется sysadmin-nginx, руками не править\n'
  if [ "$hsts" != "0" ]; then
    printf '    add_header Strict-Transport-Security "max-age=%s" always;\n' "$hsts"
  fi
  if [ "$ocsp" -eq 1 ]; then
    printf '    ssl_stapling on;\n'
    printf '    ssl_stapling_verify on;\n'
    printf '    resolver 1.1.1.1 8.8.8.8 valid=300s ipv6=off;\n'
    printf '    resolver_timeout 5s;\n'
  fi
  printf '    # <<< sysadmin:nginx-tls <<<\n'
}

ng_apply() {
  local name="$NG_NAME" hsts="$NG_HSTS" ocsp="$NG_OCSP" file real block before after tmp
  [ -n "$name" ] || sv_die "нужен --server-name (какой vhost правим)"
  sv_require_root
  sv_require_cmd nginx curl
  sv_init "$SCRIPT_NAME"

  local esc
  esc="$(printf '%s' "$name" | sed 's/[.[\*^$]/\\&/g')"
  local -a files=()
  mapfile -t files < <(grep -lE "^[[:space:]]*server_name[[:space:]]+[^;]*${esc}" /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf 2>/dev/null || true)
  if [ "${#files[@]}" -eq 0 ]; then
    sv_die "не нашёл vhost с server_name ${name}"
  fi
  file="${files[0]}"
  if [ "${#files[@]}" -gt 1 ]; then
    sv_warn "server_name ${name} в нескольких файлах: ${files[*]} - беру первый"
  fi
  real="$(readlink -f "$file")"
  sv_kv "vhost" "$name"
  sv_kv "файл" "$real"

  block="$(ng_marker_block "$hsts" "$ocsp")"$'\n'

  before="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "https://${name}/" 2>/dev/null || true)"
  sv_kv "код до" "${before:-нет ответа}"

  tmp="$(mktemp "${TMPDIR:-/tmp}/nginx-hard.XXXXXX")"
  NG_BLOCK="$block" awk '
    BEGIN { ins = 0 }
    /^[ \t]*# >>> sysadmin:nginx-tls >>>/ { skip = 1; next }
    skip && /^[ \t]*# <<< sysadmin:nginx-tls <<</ { skip = 0; next }
    skip { next }
    { print }
    !ins && /^[ \t]*listen[ \t]+443/ { printf "%s", ENVIRON["NG_BLOCK"]; ins = 1 }
  ' "$real" >"$tmp"

  if ! grep -q 'sysadmin:nginx-tls' "$tmp"; then
    rm -f "$tmp"
    sv_die "в ${real} не нашёл 'listen 443' - похоже, это не TLS-vhost"
  fi

  if cmp -s "$tmp" "$real"; then
    rm -f "$tmp"
    sv_ok "уже в нужном состоянии: hsts=${hsts}, ocsp=${ocsp} - правок нет"
    return 0
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    sv_head "что изменится в ${real}"
    diff -u "$real" "$tmp" | sed 's/^/  /' || true
    rm -f "$tmp"
    sv_log "  [dry-run] ничего не применено"
    return 0
  fi

  sv_backup_file "$real"
  cat "$tmp" >"$real"
  rm -f "$tmp"
  sv_note_change "TLS-блок в ${real} (hsts=${hsts}, ocsp=${ocsp})"

  if ! nginx -t >/dev/null 2>&1; then
    sv_err "nginx -t не прошёл - откатываю файл"
    cp -a "${BACKUP_DIR}/files$(printf '%s' "$real" | sed 's|^/|/|')" "$real" 2>/dev/null || true
    sv_die "откат выполнен по бэкапу, смотри ${BACKUP_DIR}"
  fi
  sv_systemctl reload nginx
  sleep 1

  after="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "https://${name}/" 2>/dev/null || true)"
  sv_kv "код после" "${after:-нет ответа}"
  if [ "$before" != "000" ] && [ -n "$before" ] && [ "$after" != "$before" ]; then
    sv_err "код ответа изменился (${before} → ${after}) - откатываю"
    cp -a "${BACKUP_DIR}/files$(printf '%s' "$real" | sed 's|^/|/|')" "$real" 2>/dev/null || true
    nginx -t >/dev/null 2>&1 && sv_systemctl reload nginx
    sv_die "правка отменена, конфиг возвращён"
  fi

  sv_ok "TLS-блок применён: hsts=${hsts}, ocsp=${ocsp}"
  sv_head "что добавлено"
  printf '%s\n' "$block" | sed 's/^/  /'
  sv_finish
}

# --- разбор флагов ----------------------------------------------------------
MODE="report"
NG_NAME=""
NG_HSTS="31536000"
NG_OCSP=1
while [ "$#" -gt 0 ]; do
  case "${1:-}" in
    --report) MODE="report"; shift ;;
    --apply) MODE="apply"; shift ;;
    --server-name) NG_NAME="${2:?нужно имя vhost}"; shift 2 ;;
    --hsts-max-age) NG_HSTS="${2:?нужно число}"; shift 2 ;;
    --no-ocsp) NG_OCSP=0; shift ;;
    --rollback=*) exec "${SELF_DIR}/../lib/rollback.sh" --script "$SCRIPT_NAME" --ts "${1#--rollback=}" --yes ;;
    --rollback) exec "${SELF_DIR}/../lib/rollback.sh" --script "$SCRIPT_NAME" --yes ;;
    -h | --help) usage; exit 0 ;;
    *)
      if ! sv_common_flag "$1"; then
        sv_die "неизвестный флаг: $1 (см. --help)"
      fi
      shift
      ;;
  esac
done

case "$MODE" in
  report) ng_report ;;
  apply) ng_apply ;;
  *) sv_die "режим ${MODE} не реализован" ;;
esac
