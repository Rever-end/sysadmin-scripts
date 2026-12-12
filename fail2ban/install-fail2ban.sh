#!/usr/bin/env bash
# =============================================================================
# fail2ban/install-fail2ban.sh - fail2ban с живым recidive
#
# Ставит fail2ban, настраивает sshd jail + recidive (backend=polling),
# ротацию лога по size 500M, опционально jail для nginx (basic auth).
#
# Примеры:
#   ./install-fail2ban.sh
#   ./install-fail2ban.sh --bantime-hours 24 --recidive-maxretry 3 \
#       --ignoreip "203.0.113.10" --nginx-access-log /var/log/nginx/app.access.log
#   ./install-fail2ban.sh --dry-run
#   ./install-fail2ban.sh -y --bantime-hours 1 --recidive-maxretry 3
#   ./install-fail2ban.sh --rollback=20260214-120045
# =============================================================================
set -euo pipefail

SCRIPT_NAME="install-fail2ban"
SELF_PATH="$(readlink -f "$0")"
LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "${LIB_DIR}/../lib/common.sh" ]; then
  # shellcheck source=lib/common.sh
  . "${LIB_DIR}/../lib/common.sh"
elif [ -f /usr/local/lib/sysadmin/common.sh ]; then
  # shellcheck source=/dev/null
  . /usr/local/lib/sysadmin/common.sh
else
  echo "не найден lib/common.sh (искал ${LIB_DIR}/../lib и /usr/local/lib/sysadmin)" >&2
  exit 1
fi

# --- действия ---------------------------------------------------------------
FB_PERM_JAIL="sysadmin-perm"
FB_DROPIN="/etc/fail2ban/jail.d/99-sysadmin.local"

fb_jails() {
  fail2ban-client status 2>/dev/null | awk -F'\t' '/Jail list/ { gsub(/,/, " "); print $2 }'
}

fb_require_client() {
  command -v fail2ban-client >/dev/null 2>&1 || sv_die "fail2ban не установлен: sysadmin-fail2ban install"
  systemctl is-active --quiet fail2ban 2>/dev/null || sv_die "fail2ban не запущен: systemctl start fail2ban"
}

fb_unban() {
  local ip="$1" jail="${2:-}" j found=0
  [ -n "$ip" ] || sv_die "нужен IP: sysadmin-fail2ban unban 1.2.3.4"
  fb_require_client
  if [ -n "$jail" ]; then
    fail2ban-client set "$jail" unbanip "$ip" >/dev/null 2>&1 || sv_die "не удалось разбанить ${ip} в ${jail}"
    sv_ok "${ip} разбанен в ${jail}"
    return 0
  fi
  for j in $(fb_jails); do
    if fail2ban-client status "$j" 2>/dev/null | grep -q "$ip"; then
      fail2ban-client set "$j" unbanip "$ip" >/dev/null 2>&1 && sv_ok "${ip} разбанен в ${j}" && found=1
    fi
  done
  if [ "$found" -eq 0 ]; then
    sv_warn "${ip} нигде не забанен"
  fi
}

fb_ensure_perm_jail() {
  if grep -q "^\[${FB_PERM_JAIL}\]" "$FB_DROPIN" 2>/dev/null; then
    return 0
  fi
  if ! grep -q 'sysadmin:fail2ban' "$FB_DROPIN" 2>/dev/null; then
    sv_die "нашего дроп-ина нет - сначала: sysadmin-fail2ban install"
  fi
  sv_warn "добавляю в ${FB_DROPIN} джейл ${FB_PERM_JAIL} (ручные вечные баны)"
  sv_backup_file "$FB_DROPIN"
  {
    printf '\n; ручные вечные баны: сюда банят только командой, по логам фильтр не срабатывает\n'
    printf '[%s]\n' "$FB_PERM_JAIL"
    printf 'enabled   = true\n'
    printf 'filter    = sysadmin-noop\n'
    printf 'logpath   = /var/log/fail2ban.log\n'
    printf 'backend   = polling\n'
    printf 'bantime   = -1\n'
    printf 'findtime  = 1d\n'
    printf 'maxretry  = 1\n'
  } >>"$FB_DROPIN"
  sv_note_change "добавлен джейл ${FB_PERM_JAIL}"

  if [ ! -f /etc/fail2ban/filter.d/sysadmin-noop.conf ]; then
    printf '# пустой фильтр: нужен только для ручных банов\n[Definition]\nfailregex = ^SYSADMIN_NEVER_MATCH_THIS$\nignoreregex =\n' >/tmp/noop.conf
    sv_write_file /etc/fail2ban/filter.d/sysadmin-noop.conf /tmp/noop.conf 0644
    rm -f /tmp/noop.conf
  fi
  fail2ban-client -t >/dev/null 2>&1 || sv_die "конфиг не проходит проверку, см. journalctl -u fail2ban"
  fail2ban-client reload >/dev/null 2>&1 || true
  sleep 1
}

fb_ban() {
  local ip="$1" jail="${2:-sshd}" perm="${3:-0}"
  [ -n "$ip" ] || sv_die "нужен IP: sysadmin-fail2ban ban 1.2.3.4 [--permanent] [--jail sshd]"
  fb_require_client
  if [ "$perm" -eq 1 ]; then
    fb_ensure_perm_jail
    jail="$FB_PERM_JAIL"
  fi
  fail2ban-client set "$jail" banip "$ip" >/dev/null 2>&1 || sv_die "не удалось забанить ${ip} в ${jail}"
  if [ "$jail" = "$FB_PERM_JAIL" ]; then
    sv_ok "${ip} забанен НАВСЕГДА (${jail})"
  else
    sv_ok "${ip} забанен в ${jail}"
  fi
}

fb_white() {
  local action="$1" ip="$2" line
  [ -n "$action" ] && [ -n "$ip" ] || sv_die "нужно: sysadmin-fail2ban white add|del 1.2.3.4"
  if ! grep -q 'sysadmin:fail2ban' "$FB_DROPIN" 2>/dev/null; then
    sv_warn "нашего дроп-ина нет - сначала sysadmin-fail2ban install (он перезапишет конфиг под наш)"
    exit 1
  fi
  line="$(grep -m1 '^ignoreip' "$FB_DROPIN" 2>/dev/null || true)"
  [ -n "$line" ] || sv_die "в дроп-ине нет строки ignoreip"
  sv_backup_file "$FB_DROPIN"
  case "$action" in
    add)
      if printf ' %s ' "$line" | grep -q " $ip "; then
        sv_ok "${ip} уже в белом списке"
        return 0
      fi
      sed -i "s@^ignoreip = .*@${line} ${ip}@" "$FB_DROPIN"
      sv_note_change "ignoreip += ${ip}"
      sv_ok "${ip} добавлен в белый список"
      ;;
    del)
      sed -i "s@^\(ignoreip = .*\) ${ip}\([[:space:]]\|\$\)@\1\2@" "$FB_DROPIN"
      sv_note_change "ignoreip -= ${ip}"
      sv_ok "${ip} убран из белого списка"
      ;;
    *) sv_die "white: только add или del" ;;
  esac
  fail2ban-client -t >/dev/null 2>&1 || sv_die "конфиг не прошёл проверку"
  fail2ban-client reload >/dev/null 2>&1 || true
}

fb_menu() {
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    sv_warn "fail2ban не установлен"
    if sv_confirm "Поставить и настроить сейчас?"; then
      "$SELF_PATH" install
    fi
    return 0
  fi
  local ch ip jail
  while :; do
    sv_head "fail2ban"
    printf '  1) статус\n'
    printf '  2) установить/настроить заново\n'
    printf '  3) разбанить IP\n'
    printf '  4) забанить IP (на время / навсегда)\n'
    printf '  5) белый список (add / del)\n'
    printf '  0) выход\n'
    printf 'выбор [0]: '
    if ! read -r ch; then
      return 0
    fi
    case "${ch:-0}" in
      1) fb_status ;;
      2)
        "$SELF_PATH" install
        ;;
      3)
        printf 'IP для разбана: '
        if read -r ip && [ -n "$ip" ]; then
          fb_unban "$ip"
        fi
        ;;
      4)
        printf 'IP для бана: '
        if read -r ip && [ -n "$ip" ]; then
          printf 'навсегда? (y/n) [n]: '
          if read -r ch2 && [ "${ch2:-n}" = "y" ]; then
            fb_ban "$ip" sshd 1
          else
            fb_ban "$ip" sshd 0
          fi
        fi
        ;;
      5)
        printf 'add или del: '
        if read -r ch2 && [ -n "$ch2" ]; then
          printf 'IP: '
          if read -r ip && [ -n "$ip" ]; then
            fb_white "$ch2" "$ip"
          fi
        fi
        ;;
      0 | q | Q) return 0 ;;
      *) sv_warn "нет такого пункта" ;;
    esac
  done
}

# --- статус (read-only) -----------------------------------------------------
fb_dur() {
  local s="$1"
  case "$s" in
    '' | *[!0-9-]*) printf '%s' "$s"; return 0 ;;
    -1) printf 'навсегда'; return 0 ;;
  esac
  local d h m
  d=$((s / 86400))
  h=$(((s % 86400) / 3600))
  m=$(((s % 3600) / 60))
  if [ "$d" -gt 0 ]; then
    printf '%sд %sч' "$d" "$h"
  elif [ "$h" -gt 0 ]; then
    printf '%sч %sм' "$h" "$m"
  else
    printf '%sм' "$m"
  fi
}

fb_status() {
  sv_init "$SCRIPT_NAME"
  sv_head "fail2ban"
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    sv_kv "установлен" "нет"
    sv_log "поставить и настроить: sysadmin-fail2ban install"
    return 0
  fi
  sv_kv "установлен" "да ($(fail2ban-client --version 2>/dev/null | head -1))"
  sv_kv "сервис" "$(systemctl is-active fail2ban 2>/dev/null || echo '?')"

  local jails
  jails="$(fail2ban-client status 2>/dev/null | awk -F'\t' '/Jail list/ { gsub(/,/, " "); print $2 }')"
  if [ -z "$jails" ]; then
    sv_warn "fail2ban не отвечает или джейлов нет"
    return 1
  fi

  local j bt ft mr counts ig
  for j in $jails; do
    bt="$(fail2ban-client get "$j" bantime 2>/dev/null || echo '?')"
    ft="$(fail2ban-client get "$j" findtime 2>/dev/null || echo '?')"
    mr="$(fail2ban-client get "$j" maxretry 2>/dev/null || echo '?')"
    counts="$(fail2ban-client status "$j" 2>/dev/null | awk -F'\t' '/Currently banned/ {print $2}' | tr -d ' ')"
    sv_head "jail ${j}"
    sv_kv "bantime" "$(fb_dur "$bt")"
    sv_kv "findtime" "$(fb_dur "$ft")"
    sv_kv "maxretry" "$mr"
    sv_kv "забанено" "${counts:-0}"
    ig="$(fail2ban-client get "$j" ignoreip 2>/dev/null || true)"
    if printf '%s' "$ig" | grep -q 'No IP address/network is ignored'; then
      ig=""
    else
      ig="$(printf '%s\n' "$ig" | grep -v 'These IP addresses' | sed 's/^[|`[:space:]]*-*[[:space:]]*//' | tr '\n' ' ' | sed 's/ *$//')"
    fi
    if [ -z "$ig" ]; then
      ig="$(grep -h '^[[:space:]]*ignoreip' /etc/fail2ban/jail.local /etc/fail2ban/jail.d/*.local /etc/fail2ban/jail.d/*.conf 2>/dev/null | tail -1 | sed 's/^[[:space:]]*ignoreip[[:space:]]*=[[:space:]]*//')"
    fi
    sv_kv "игнор" "${ig:-не задан}"
  done

  sv_head "источник настроек"
  if grep -q 'sysadmin:fail2ban' /etc/fail2ban/jail.d/99-sysadmin.local 2>/dev/null; then
    sv_kv "дроп-ин" "/etc/fail2ban/jail.d/99-sysadmin.local (наш)"
  else
    sv_kv "дроп-ин" "нашего нет"
  fi
  if [ -f /etc/fail2ban/jail.local ]; then
    sv_kv "jail.local" "есть (наши значения из дроп-ина имеют приоритет)"
  else
    sv_kv "jail.local" "нет"
  fi
  printf '\n'
}

# Разбор первого аргумента: без аргументов - только статус.
case "${1:-}" in
  '')
    sv_require_root
    if [ -t 0 ]; then
      fb_status
      fb_menu
    else
      fb_status
    fi
    exit 0
    ;;
  status | show)
    sv_require_root
    fb_status
    exit 0
    ;;
  unban)
    shift
    sv_require_root
    sv_init "$SCRIPT_NAME"
    fb_unban "${1:-}" "${2:-}"
    sv_finish
    exit 0
    ;;
  ban)
    shift
    sv_require_root
    sv_init "$SCRIPT_NAME"
    FB_PERM=0
    FB_JAIL="sshd"
    FB_IP=""
    while [ "$#" -gt 0 ]; do
      case "${1:-}" in
        --permanent) FB_PERM=1; shift ;;
        --jail) FB_JAIL="${2:?нужно имя джейла}"; shift 2 ;;
        *) FB_IP="$1"; shift ;;
      esac
    done
    fb_ban "$FB_IP" "$FB_JAIL" "$FB_PERM"
    sv_finish
    exit 0
    ;;
  white)
    shift
    sv_require_root
    sv_init "$SCRIPT_NAME"
    fb_white "${1:-}" "${2:-}"
    sv_finish
    exit 0
    ;;
  install | setup)
    shift
    ;;
  *) : ;;
esac

# --- параметры по умолчанию -------------------------------------------------
BAN_HOURS="1"
FIND_TIME="10m"
MAX_RETRY="5"
RECIDIVE_MAXRETRY="3"
RECIDIVE_FINDTIME="1d"
IGNORE_IP_EXTRA=""
NGINX_LOG=""
NGINX_MAXRETRY="10"
SSHD_PORT=""
SSHD_BACKEND=""
NO_INSTALL=0
ROLLBACK_TS=""

usage() {
  cat <<'EOF'
fail2ban: sshd + recidive, ротация лога 500M.

  --bantime-hours N        на сколько часов банить (по умолчанию 1)
  --findtime TIME          окно подсчёта (по умолчанию 10m)
  --maxretry N             попыток до бана (по умолчанию 5)
  --recidive-maxretry N    сколько банов до перманентного (по умолчанию 3)
  --recidive-findtime T    окно для recidive (по умолчанию 1d)
  --ignoreip "IP CIDR..."  добавить в ignoreip (через пробел)
  --sshd-port N            порт SSH (по умолчанию автоопределение sshd -T)
  --nginx-access-log PATH  включить jail для nginx basic auth по этому логу
  --nginx-maxretry N       порог для nginx jail (по умолчанию 10)
  --no-install             не ставить пакет, только конфиг
  status                   показать джейлы и действующие значения (по умолчанию)
  install                  установить и настроить заново
  unban IP [JAIL]          разбанить адрес (без JAIL - по всем джейлам)
  ban IP [--permanent] [--jail J]   забанить; --permanent = навсегда
  white add|del IP         добавить/убрать адрес в белом списке
  --rollback[=TS]          откатить изменения этого скрипта
EOF
  sv_common_help
}

while [ $# -gt 0 ]; do
  case "${1:-}" in
    --bantime-hours) BAN_HOURS="${2:?нужно число часов}"; shift 2 ;;
    --findtime) FIND_TIME="${2:?нужно значение}"; shift 2 ;;
    --maxretry) MAX_RETRY="${2:?нужно число}"; shift 2 ;;
    --recidive-maxretry) RECIDIVE_MAXRETRY="${2:?нужно число}"; shift 2 ;;
    --recidive-findtime) RECIDIVE_FINDTIME="${2:?нужно значение}"; shift 2 ;;
    --ignoreip) IGNORE_IP_EXTRA="${2:-}"; shift 2 ;;
    --sshd-port) SSHD_PORT="${2:?нужен порт}"; shift 2 ;;
    --nginx-access-log) NGINX_LOG="${2:-}"; shift 2 ;;
    --nginx-maxretry) NGINX_MAXRETRY="${2:?нужно число}"; shift 2 ;;
    --no-install) NO_INSTALL=1; shift ;;
    --rollback=*) ROLLBACK_TS="${1#--rollback=}"; shift ;;
    --rollback) ROLLBACK_TS="__LAST__"; shift ;;
    -h | --help) usage; exit 0 ;;
    *)
      if sv_common_flag "$1"; then
        shift
      else
        sv_die "неизвестный флаг: $1 (см. --help)"
      fi
      ;;
  esac
done

sv_require_root
sv_detect_os
sv_init "$SCRIPT_NAME"

if [ -n "$ROLLBACK_TS" ]; then
  if [ "$ROLLBACK_TS" = "__LAST__" ]; then
    exec "${LIB_DIR}/rollback.sh" --script "$SCRIPT_NAME" --yes
  fi
  exec "${LIB_DIR}/rollback.sh" --script "$SCRIPT_NAME" --ts "$ROLLBACK_TS" --yes
fi

sv_require_cmd dpkg apt-get

detect_sshd_port() {
  local p=""
  if command -v sshd >/dev/null 2>&1; then
    p="$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2; exit }')" || p=""
  fi
  [ -n "$p" ] || p="22"
  printf '%s' "$p"
}

detect_sshd_backend() {
  if [ -f /var/log/auth.log ]; then
    printf 'auto'
  else
    printf 'systemd'
  fi
}

[ -n "$SSHD_PORT" ] || SSHD_PORT="$(detect_sshd_port)"
[ -n "$SSHD_BACKEND" ] || SSHD_BACKEND="$(detect_sshd_backend)"

if sv_is_interactive; then
  sv_ask BAN_HOURS "Сколько часов банить" "$BAN_HOURS"
  sv_ask RECIDIVE_MAXRETRY "Сколько банов до вечного бана" "$RECIDIVE_MAXRETRY"
  sv_ask SSHD_PORT "Порт SSH" "$SSHD_PORT"
  sv_ask IGNORE_IP_EXTRA "Доп. IP/подсети в ignoreip (пробел, пусто = нет)" "$IGNORE_IP_EXTRA"
  if [ -z "$NGINX_LOG" ]; then
    sv_ask NGINX_LOG "Access-лог для nginx-jail (пусто = не включать)" ""
  fi
fi

case "$BAN_HOURS" in
  '' | *[!0-9]*) sv_die "--bantime-hours должен быть целым числом, а не '$BAN_HOURS'" ;;
esac
case "$RECIDIVE_MAXRETRY" in
  '' | *[!0-9]*) sv_die "--recidive-maxretry должен быть целым числом" ;;
esac
case "$MAX_RETRY" in
  '' | *[!0-9]*) sv_die "--maxretry должен быть целым числом" ;;
esac

# ignoreip: разделители -> пробелы, проверка что каждый токен это IP/CIDR
IGNORE_IP_EXTRA="$(printf '%s' "$IGNORE_IP_EXTRA" | tr ',;' '  ' | tr -s ' \t' ' ' | sed 's/^ *//; s/ *$//')"
if [ -n "$IGNORE_IP_EXTRA" ]; then
  for _tok in $IGNORE_IP_EXTRA; do
    case "$_tok" in
      *[!0-9a-fA-F:./]*) sv_die "ignoreip: '$_tok' не похоже на IP или CIDR (ожидаю 203.0.113.7 или 10.0.0.0/8)" ;;
    esac
  done
fi
sv_plan \
  "ОС:         $OS_PRETTY" \
  "sshd:       порт ${SSHD_PORT}, backend ${SSHD_BACKEND}" \
  "bantime:    ${BAN_HOURS}h (findtime ${FIND_TIME}, maxretry ${MAX_RETRY})" \
  "recidive:   backend=polling, findtime ${RECIDIVE_FINDTIME}, maxretry ${RECIDIVE_MAXRETRY}, bantime=-1 (навсегда)" \
  "ignoreip:   127.0.0.1/8 ::1 + RFC1918 ${IGNORE_IP_EXTRA:+(и ${IGNORE_IP_EXTRA})}" \
  "nginx jail: ${NGINX_LOG:-не включать}" \
  "logrotate:  /var/log/fail2ban.log size 500M, rotate 3, compress"

# --- установка пакетов ------------------------------------------------------
PKGS=(fail2ban)
if [ "$SSHD_BACKEND" = "systemd" ]; then
  PKGS+=(python3-systemd)
fi

if [ "$NO_INSTALL" -eq 1 ]; then
  sv_log "пакеты не ставлю (--no-install)"
else
  NEED=()
  for p in "${PKGS[@]}"; do
    dpkg -s "$p" >/dev/null 2>&1 || NEED+=("$p")
  done
  if [ "${#NEED[@]}" -gt 0 ]; then
    sv_log "ставлю пакеты: ${NEED[*]}"
    sv_run env DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sv_run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${NEED[@]}"
    if [ "$DRY_RUN" -eq 0 ]; then sv_note_change "установлены пакеты: ${NEED[*]}"; fi
  else
    sv_ok "пакеты уже установлены: ${PKGS[*]}"
  fi
fi
if [ "$DRY_RUN" -eq 0 ]; then sv_require_cmd fail2ban-client; fi

# --- конфиги ----------------------------------------------------------------
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/f2b.XXXXXX")"
CHANGES_BEFORE=${#CHANGED[@]}

IGNORE_FULL="127.0.0.1/8 ::1 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
if [ -n "$IGNORE_IP_EXTRA" ]; then
  IGNORE_FULL="${IGNORE_FULL} ${IGNORE_IP_EXTRA}"
fi

# fail2ban.local - без него recidive нечего читать (backend=polling читает файл).
F2B_LOCAL="${TMPD}/fail2ban.local"
cat >"$F2B_LOCAL" <<EOF
# Управляется sysadmin-scripts: fail2ban/install-fail2ban.sh
[Definition]
loglevel = INFO
allowipv6 = auto
logtarget = /var/log/fail2ban.log
EOF
sv_write_file /etc/fail2ban/fail2ban.local "$F2B_LOCAL" 0644

# Дроп-ин со всеми джейлами. Собираем через echo, чтобы не ловить подстановки.
JAIL_LOCAL="${TMPD}/99-sysadmin.local"
{
  echo "# Управляется sysadmin-scripts: fail2ban/install-fail2ban.sh"
  echo "[DEFAULT]"
  echo "bantime  = ${BAN_HOURS}h"
  echo "findtime = ${FIND_TIME}"
  echo "maxretry = ${MAX_RETRY}"
  echo "ignoreip = ${IGNORE_FULL}"
  echo ""
  echo "[sshd]"
  echo "enabled = true"
  echo "port    = ${SSHD_PORT}"
  echo "backend = ${SSHD_BACKEND}"
  echo ""
  echo "; recidive: backend=polling обязателен, иначе джейл не видит банов"
  echo "[recidive]"
  echo "enabled   = true"
  echo "backend   = polling"
  echo "logpath   = /var/log/fail2ban.log"
  echo "findtime  = ${RECIDIVE_FINDTIME}"
  echo "bantime   = -1"
  echo "maxretry  = ${RECIDIVE_MAXRETRY}"
  echo "banaction = %(banaction_allports)s"
  if [ -n "$NGINX_LOG" ]; then
    echo ""
    echo "; logpath ниже должен быть в формате combined, иначе failregex не сработает"
    echo "[nginx-chat]"
    echo "enabled  = true"
    echo "port     = http,https"
    echo "filter   = nginx-chat"
    echo "logpath  = ${NGINX_LOG}"
    echo "backend  = auto"
    echo "findtime = ${FIND_TIME}"
    echo "maxretry = ${NGINX_MAXRETRY}"
    echo "bantime  = ${BAN_HOURS}h"
  fi
} >"$JAIL_LOCAL"
sv_write_file /etc/fail2ban/jail.d/99-sysadmin.local "$JAIL_LOCAL" 0644

if [ -n "$NGINX_LOG" ]; then
  NGINX_FILTER="${TMPD}/nginx-chat.conf"
  cat >"$NGINX_FILTER" <<'EOF'
# Управляется sysadmin-scripts: fail2ban/install-fail2ban.sh
# Ловит 401/403 на путях с basic auth. Рассчитан на формат combined.
[Definition]
failregex = ^<HOST> - \S+ \[[^\]]+\] "(?:GET|POST|PUT|DELETE|HEAD|PATCH|OPTIONS) [^"]*" (?:401|403) \d+
ignoreregex =
EOF
  sv_write_file /etc/fail2ban/filter.d/nginx-chat.conf "$NGINX_FILTER" 0644
  if [ ! -f "$NGINX_LOG" ]; then
    sv_warn "лог ${NGINX_LOG} не существует - jail nginx-chat может не стартовать"
  fi
fi

# logrotate: свой файл целиком, иначе два конфига на один лог = duplicate log entry
LOGROTATE="${TMPD}/fail2ban.logrotate"
cat >"$LOGROTATE" <<'EOF'
# Управляется sysadmin-scripts: fail2ban/install-fail2ban.sh
/var/log/fail2ban.log {
    size 500M
    rotate 3
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    su root adm
    create 0640 root adm
}
EOF
sv_write_file /etc/logrotate.d/fail2ban "$LOGROTATE" 0644

# --- проверка и запуск ------------------------------------------------------
if [ "${#CHANGED[@]}" -eq "$CHANGES_BEFORE" ]; then
  sv_ok "конфиги уже в нужном состоянии, перезапуск не нужен"
else
  sv_service_depends fail2ban
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "[dry-run] пропускаю fail2ban-client -t и перезапуск"
  else
    sv_log "проверяю конфиг: fail2ban-client -t"
    if ! fail2ban-client -t; then
      sv_die "конфиг не проходит проверку. Бэкап: ${BACKUP_DIR}, лог: ${LOG_FILE}"
    fi
    sv_systemctl enable fail2ban
    sv_systemctl restart fail2ban
    _w=0; while [ $_w -lt 20 ]; do fail2ban-client ping >/dev/null 2>&1 && break; sleep 0.5; _w=$((_w + 1)); done
    if systemctl is-active --quiet fail2ban; then
      sv_ok "fail2ban активен"
      fail2ban-client status 2>&1 | tail -5 || true
      fail2ban-client status sshd 2>&1 | tail -8 || true
      if [ -n "$NGINX_LOG" ]; then
        fail2ban-client status nginx-chat 2>&1 | tail -8 || true
      fi
    else
      sv_warn "fail2ban не активен. Смотри: journalctl -u fail2ban -n 50 --no-pager"
    fi
  fi
fi

rm -rf "$TMPD"
sv_finish
