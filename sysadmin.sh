#!/usr/bin/env bash
# =============================================================================
# sysadmin.sh - главное меню sysadmin-scripts
#
# Одна команда на новом узле: показывает что за машина и что на ней настроить.
# Инструменты остаются отдельными (sbox, sysadmin-fail2ban), здесь - оглавление.
# =============================================================================
set -euo pipefail

SCRIPT_NAME="sysadmin"
SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "${SELF_DIR}/lib/common.sh" ]; then
  # shellcheck source=lib/common.sh
  . "${SELF_DIR}/lib/common.sh"
elif [ -f /usr/local/lib/sysadmin/common.sh ]; then
  # shellcheck source=/dev/null
  . /usr/local/lib/sysadmin/common.sh
else
  echo "не найден lib/common.sh" >&2
  exit 1
fi

BIN_DIR="/usr/local/sbin"
SA_ARGS=()
NO_MENU=0

usage() {
  cat <<'EOF'
sysadmin - меню и состояние этого узла.

  sysadmin                информация о сервере + меню
  sysadmin info           только информация о сервере
  sysadmin --no-menu      без меню (для скриптов)
  sysadmin -y             передать -y дочерним скриптам
  sysadmin --dry-run      передать --dry-run дочерним скриптам

Пункты меню вызывают:
  fail2ban  ->  sysadmin-fail2ban
  sing-box  ->  sbox
EOF
  sv_common_help
}

sa_kv() {
  local key="$1" val="$2" pad
  pad=$((13 - ${#key}))
  if [ "$pad" -lt 1 ]; then pad=1; fi
  printf '  %s%*s%s\n' "$key" "$pad" "" "$val"
}

sa_uptime() {
  local up
  up="$(uptime -p 2>/dev/null || true)"
  printf '%s' "${up#up }"
}

sa_ip() {
  local ip
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')"
  printf '%s' "${ip:-?}"
}

sa_info() {
  local os kernel cpu ram disk
  os="$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}")"
  kernel="$(uname -r 2>/dev/null || echo '?')"
  cpu="$(nproc 2>/dev/null || echo '?') vCPU"
  ram="$(awk '/^MemTotal/ { t = $2 } /^MemAvailable/ { a = $2 } END { printf "%.1f GiB (свободно %.1f GiB)", t / 1048576, a / 1048576 }' /proc/meminfo)"
  disk="$(df -h / 2>/dev/null | awk 'NR == 2 { printf "%s занято из %s (%s)", $3, $2, $5 }')"

  printf '\n'
  sa_kv "узел" "$(hostname 2>/dev/null || echo '?') · ${os}"
  sa_kv "ядро" "$kernel"
  sa_kv "cpu" "$cpu"
  sa_kv "память" "$ram"
  sa_kv "диск" "$disk"
  sa_kv "адрес" "$(sa_ip)"
  sa_kv "uptime" "$(sa_uptime)"
  if [ -f /opt/sysadmin-scripts/.git/HEAD ]; then
    local ver
    ver="$(git -C /opt/sysadmin-scripts rev-parse --short HEAD 2>/dev/null || echo '?')"
    sa_kv "скрипты" "версия ${ver} (/opt/sysadmin-scripts)"
  fi
  printf '\n'
}

sa_fail2ban_state() {
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    printf 'не установлен'
    return 0
  fi
  if ! systemctl is-active --quiet fail2ban 2>/dev/null; then
    printf 'установлен, не запущен'
    return 0
  fi
  local jails
  jails="$(fail2ban-client status 2>/dev/null | awk -F'\t' '/Jail list/ { print $2 }' | tr ',' ' ' | wc -w | tr -d ' ')"
  printf 'active, джейлов: %s' "${jails:-?}"
}

sa_sbox_state() {
  if ! command -v sing-box >/dev/null 2>&1; then
    printf 'sing-box не установлен'
    return 0
  fi
  if [ ! -f /etc/sing-box/config.json ]; then
    printf 'установлен, не настроен'
    return 0
  fi
  local role transport
  if command -v jq >/dev/null 2>&1; then
    transport="$(jq -r '.inbounds[0].transport.type // "tcp"' /etc/sing-box/config.json 2>/dev/null || echo '?')"
    if [ "$transport" = "ws" ]; then
      transport="ws"
    else
      transport="reality"
    fi
    if jq -e '[.outbounds[]? | select(.type == "vless")] | length > 0' /etc/sing-box/config.json >/dev/null 2>&1; then
      role="relay"
    else
      role="exit"
    fi
    printf '%s/%s, %s' "$role" "$transport" "$(systemctl is-active sing-box 2>/dev/null || echo 'не запущен')"
  else
    printf 'настроен (нужен jq для подробностей)'
  fi
}

sa_diag() {
  printf '\n--- сервисы с ошибками:\n'
  systemctl --failed --no-pager 2>/dev/null | head -10 || true
  printf '\n--- слушающие порты:\n'
  ss -ltnH 2>/dev/null | awk '{ print "  " $4 }' | sort -u | head -15 || true
  printf '\n--- fail2ban:\n'
  if command -v fail2ban-client >/dev/null 2>&1; then
    fail2ban-client status 2>/dev/null | tail -3 || printf '  не отвечает\n'
  else
    printf '  не установлен\n'
  fi
  printf '\n--- sing-box:\n'
  if command -v sbox >/dev/null 2>&1; then
    sbox status 2>/dev/null | head -14 || printf '  sbox не отвечает\n'
  else
    printf '  sbox нет\n'
  fi
  printf '\n'
}

sa_call() {
  local bin="$1"
  shift
  if [ ! -x "${BIN_DIR}/${bin}" ]; then
    sv_err "не найдена команда ${BIN_DIR}/${bin} (переустанови: bootstrap.sh --local)"
    return 1
  fi
  if [ "${#SA_ARGS[@]}" -gt 0 ]; then
    "${BIN_DIR}/${bin}" "${SA_ARGS[@]}" "$@" || true
  else
    "${BIN_DIR}/${bin}" "$@" || true
  fi
}

sa_menu() {
  local ch
  while :; do
    printf 'что настраиваем на этом узле?\n'
    printf '  1) fail2ban          защита SSH, recidive, ротация логов       [%s]\n' "$(sa_fail2ban_state)"
    printf '  2) sing-box туннель  выход / посредник / переключение выхода   [%s]\n' "$(sa_sbox_state)"
    printf '  3) wireguard         ещё не написан\n'
    printf '  4) nginx hardening   ещё не написан\n'
    printf '  5) бэкап конфигов    ещё не написан\n'
    printf '  6) диагностика узла\n'
    printf '  0) выход\n'
    printf 'выбор [0]: '
    if ! read -r ch; then
      return 0
    fi
    case "${ch:-0}" in
      1) sa_call sysadmin-fail2ban ;;
      2) sa_call sbox ;;
      3 | 4 | 5) printf '  этот скрипт ещё не написан, будет позже\n' ;;
      6) sa_diag ;;
      0 | q | Q) return 0 ;;
      *) printf '  нет такого пункта\n' ;;
    esac
    printf '\n'
  done
}

# --- разбор своих флагов ----------------------------------------------------
while [ "$#" -gt 0 ]; do
  case "${1:-}" in
    -h | --help) usage; exit 0 ;;
    --no-menu) NO_MENU=1; shift ;;
    --dry-run | --no-dry-run | -y | --yes | --non-interactive | --batch | --interactive | --debug)
      SA_ARGS+=("$1")
      shift
      ;;
    info) sa_info; exit 0 ;;
    *) sv_die "неизвестный флаг: $1 (см. --help)" ;;
  esac
done

sa_info

if [ "$NO_MENU" -eq 1 ] || [ ! -t 0 ]; then
  exit 0
fi

sa_menu
