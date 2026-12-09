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

# --- маркерные блоки --------------------------------------------------------
NG_HTDIR="/etc/nginx/sysadmin"
NG_HTPASSWD="${NG_HTDIR}/htpasswd"

ng_tls_block() {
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

ng_auth_block() {
  printf '    # >>> sysadmin:nginx-auth >>>\n'
  printf '    auth_basic "restricted";\n'
  printf '    auth_basic_user_file %s;\n' "$NG_HTPASSWD"
  printf '    # <<< sysadmin:nginx-auth <<<\n'
}

# Пользователь добавляется один раз; существующий хэш не перегенерируется,
# иначе пароль менялся бы при каждом запуске.
ng_htpasswd_set() {
  local user="$1" pass="${2:-}" hash tmp
  mkdir -p "$NG_HTDIR"
  chmod 700 "$NG_HTDIR"
  if [ -f "$NG_HTPASSWD" ] && grep -q "^${user}:" "$NG_HTPASSWD" && [ -z "$pass" ]; then
    sv_ok "пользователь ${user} уже есть в htpasswd, пароль не меняю"
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] htpasswd: добавил бы пользователя ${user}"
    return 0
  fi
    return 0
  fi
  if [ -z "$pass" ]; then
    pass="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-16)"
    sv_warn "пароль для ${user}: ${pass}"
    sv_warn "сохрани его сейчас - второй раз не покажу"
  fi
  hash="$(openssl passwd -apr1 "$pass")"
  tmp="$(mktemp "${TMPDIR:-/tmp}/htpasswd.XXXXXX")"
  if [ -f "$NG_HTPASSWD" ]; then
    grep -v "^${user}:" "$NG_HTPASSWD" >"$tmp" || true
  fi
  printf '%s:%s\n' "$user" "$hash" >>"$tmp"
  sv_backup_file "$NG_HTPASSWD"
  install -m 640 "$tmp" "$NG_HTPASSWD"
  rm -f "$tmp"
  sv_note_change "htpasswd: пользователь ${user}"
  sv_ok "htpasswd: ${user} добавлен"
}

# Вставляет auth_basic off внутрь указанных location-блоков.
ng_auth_off() {
  local real="$1" paths="$2" tmp p added=0 missing=""
  [ -n "$paths" ] || return 0
  tmp="$(mktemp "${TMPDIR:-/tmp}/nginx-authoff.XXXXXX")"
  NG_PATHS="$paths" awk '
    function wanted(loc,   i, n, arr) {
      n = split(ENVIRON["NG_PATHS"], arr, ",")
      for (i = 1; i <= n; i++) {
        gsub(/^[ \t]+|[ \t]+$/, "", arr[i])
        if (arr[i] == loc) return 1
      }
      return 0
    }
    /^[ \t]*# >>> sysadmin:nginx-auth-off >>>/ { skip = 1; next }
    skip && /^[ \t]*# <<< sysadmin:nginx-auth-off <<</ { skip = 0; next }
    skip { next }
    {
      print
      if ($0 ~ /^[ \t]*location[ \t]/) {
        loc = $0
        sub(/[ \t]*\{.*$/, "", loc)
        sub(/^[ \t]*location[ \t]+/, "", loc)
        loc = loc "\x27"
        gsub(/\x27/, "", loc)
        if (wanted(loc)) {
          print "        # >>> sysadmin:nginx-auth-off >>>"
          print "        auth_basic off;"
          print "        # <<< sysadmin:nginx-auth-off <<<"
          print "        proxy_set_header Authorization $http_authorization;"
          found[loc] = 1
        }
      }
    }
    END {
      n = split(ENVIRON["NG_PATHS"], arr, ",")
      for (i = 1; i <= n; i++) {
        gsub(/^[ \t]+|[ \t]+$/, "", arr[i])
        if (arr[i] != "" && !found[arr[i]]) print "MISSING " arr[i] > "/dev/stderr"
      }
    }
  ' "$real" >"$tmp" 2>/dev/null
  if ! grep -q 'sysadmin:nginx-auth-off' "$tmp"; then
    sv_warn "ни одна локация из '${paths}' не найдена - auth_off не добавлен"
    rm -f "$tmp"
    return 1
  fi
  cat "$tmp" >"$real"
  rm -f "$tmp"
  return 0
}

ng_apply() {
  local name="$NG_NAME" hsts="$NG_HSTS" ocsp="$NG_OCSP" file real tls auth before after tmp expect
  [ -n "$name" ] || sv_die "нужен --server-name (какой vhost правим)"
  sv_require_root
  sv_require_cmd nginx curl openssl
  sv_init "$SCRIPT_NAME"

  if [ "$NG_DO_TLS" -eq 0 ] && [ "$NG_AUTH" -eq 0 ]; then
    sv_die "нечего делать: нужно --basic-auth (и/или не отключать --no-tls)"
  fi

  local esc
  esc="$(printf '%s' "$name" | sed 's/[.[\*^$]/\\&/g')"
  local -a files=()
  mapfile -t files < <(grep -lE "^[[:space:]]*server_name[[:space:]]+[^;]*${esc}" /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf 2>/dev/null || true)
  [ "${#files[@]}" -gt 0 ] || sv_die "не нашёл vhost с server_name ${name}"
  file="${files[0]}"
  if [ "${#files[@]}" -gt 1 ]; then
    sv_warn "server_name ${name} в нескольких файлах - беру ${file}"
  fi
  real="$(readlink -f "$file")"
  sv_kv "vhost" "$name"
  sv_kv "файл" "$real"

  if [ "$NG_AUTH" -eq 1 ]; then
    [ -n "$NG_USER" ] || sv_ask NG_USER "логин для basic auth" "admin"
    ng_htpasswd_set "$NG_USER" "$NG_PASS"
    sv_kv "htpasswd" "${NG_HTPASSWD} (${NG_USER})"
  fi

  tls=""
  if [ "$NG_DO_TLS" -eq 1 ]; then
    tls="$(ng_tls_block "$hsts" "$ocsp")"$'\n'
  fi
  auth=""
  if [ "$NG_AUTH" -eq 1 ]; then
    auth="$(ng_auth_block)"$'\n'
  fi

  before="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "https://${name}/" 2>/dev/null || true)"
  sv_kv "код до" "${before:-нет ответа}"

  tmp="$(mktemp "${TMPDIR:-/tmp}/nginx-hard.XXXXXX")"
  NG_TLS="$tls" NG_AUTH="$auth" NG_DO_TLS="$NG_DO_TLS" NG_DO_AUTH="$NG_AUTH" awk '
    BEGIN { do_tls = ENVIRON["NG_DO_TLS"] + 0; do_auth = ENVIRON["NG_DO_AUTH"] + 0 }
    do_tls && /^[ \t]*# >>> sysadmin:nginx-tls >>>/ { skiptls = 1; next }
    skiptls && /^[ \t]*# <<< sysadmin:nginx-tls <<</ { skiptls = 0; next }
    do_auth && /^[ \t]*# >>> sysadmin:nginx-auth >>>/ { skipauth = 1; next }
    skipauth && /^[ \t]*# <<< sysadmin:nginx-auth <<</ { skipauth = 0; next }
    skiptls || skipauth { next }
    { print }
    !ins && /^[ \t]*listen[ \t]+443/ { printf "%s", ENVIRON["NG_TLS"]; printf "%s", ENVIRON["NG_AUTH"]; ins = 1 }
  ' "$real" >"$tmp"

  if ! grep -q 'listen[[:space:]]\+443' "$real"; then
    rm -f "$tmp"
    sv_die "в ${real} нет 'listen 443' - это не TLS-vhost"
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    sv_head "что изменится в ${real}"
    diff -u "$real" "$tmp" | sed 's/^/  /' || true
    rm -f "$tmp"
    sv_log "  [dry-run] ничего не применено"
    return 0
  fi

  if cmp -s "$tmp" "$real"; then
    rm -f "$tmp"
    sv_ok "серверный блок уже в нужном состоянии - правок нет"
  else
    sv_backup_file "$real"
    cat "$tmp" >"$real"
    rm -f "$tmp"
    sv_note_change "server-блок в ${real} (tls=${NG_DO_TLS}, auth=${NG_AUTH})"
  fi

  if [ -n "$NG_AUTH_OFF" ]; then
    sv_backup_file "$real"
    ng_auth_off "$real" "$NG_AUTH_OFF" || sv_warn "auth-off не применён"
    sv_note_change "auth_basic off для ${NG_AUTH_OFF} в ${real}"
  fi

  if ! nginx -t >/dev/null 2>&1; then
    sv_err "nginx -t не прошёл - откатываю"
    local bak
    bak="$(find "${SYSADMIN_BACKUP_ROOT}/${SCRIPT_NAME}" -mindepth 3 -maxdepth 3 -name "$(basename "$real")" 2>/dev/null | sort | tail -1)"
    if [ -n "$bak" ]; then
      cp -a "$bak" "$real"
      sv_warn "файл восстановлен из ${bak}"
    fi
    sv_die "правка отменена"
  fi

  sv_systemctl reload nginx
  sleep 1

  after="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "https://${name}/" 2>/dev/null || true)"
  sv_kv "код после" "${after:-нет ответа}"

  expect="$before"
  if [ "$NG_AUTH" -eq 1 ]; then
    expect="401"
  fi
  if [ -n "$before" ] && [ "$after" != "$expect" ]; then
    sv_err "ожидали ${expect}, получили ${after} - откатываю"
    local bak
    bak="$(find "${SYSADMIN_BACKUP_ROOT}/${SCRIPT_NAME}" -mindepth 3 -maxdepth 3 -name "$(basename "$real")" 2>/dev/null | sort | tail -1)"
    if [ -n "$bak" ]; then
      cp -a "$bak" "$real"
      nginx -t >/dev/null 2>&1 && sv_systemctl reload nginx
      sv_warn "откат выполнен из ${bak}"
    fi
    sv_die "правка отменена"
  fi

  sv_ok "применено: tls=${NG_DO_TLS}, auth=${NG_AUTH}, auth-off=${NG_AUTH_OFF:-нет}"
  if [ "$NG_AUTH" -eq 1 ]; then
    if [ -n "$NG_AUTH_OFF" ]; then
      local p
      for p in ${NG_AUTH_OFF//,/ }; do
        local code
        code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "https://${name}${p}" 2>/dev/null || true)"
        if [ "$code" = "401" ]; then
          sv_err "${p} отдаёт 401 - basic auth туда всё-таки пролез"
        else
          sv_ok "${p} без пароля → ${code} (не 401, значит открыт)"
        fi
      done
    fi
  fi
  sv_finish
}

# --- разбор флагов ----------------------------------------------------------
MODE="report"
NG_NAME=""
NG_HSTS="31536000"
NG_OCSP=1
NG_DO_TLS=1
NG_AUTH=0
NG_USER=""
NG_PASS=""
NG_AUTH_OFF=""
while [ "$#" -gt 0 ]; do
  case "${1:-}" in
    --report) MODE="report"; shift ;;
    --apply) MODE="apply"; shift ;;
    --server-name) NG_NAME="${2:?нужно имя vhost}"; shift 2 ;;
    --hsts-max-age) NG_HSTS="${2:?нужно число}"; shift 2 ;;
    --no-ocsp) NG_OCSP=0; shift ;;
    --no-tls) NG_DO_TLS=0; shift ;;
    --basic-auth) NG_AUTH=1; shift ;;
    --user) NG_USER="${2:?нужен логин}"; shift 2 ;;
    --password) NG_PASS="${2:?нужен пароль}"; shift 2 ;;
    --auth-off) NG_AUTH_OFF="${2:?нужны пути через запятую}"; shift 2 ;;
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
