#!/usr/bin/env bash
# =============================================================================
# sysadmin.sh - главное меню sysadmin-scripts
#
# Показывает что за машина и что на ней настроить. Инструменты остаются
# отдельными командами (sbox, sysadmin-fail2ban), здесь - оглавление.
# Ctrl-C - выход; 0 - назад/выход.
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
sysadmin - состояние узла и меню настроек.

  sysadmin              инфо о сервере + меню
  sysadmin info         только инфо
  sysadmin --no-menu    без меню (для скриптов и Ansible)
  sysadmin -y           передать -y дочерним скриптам
  sysadmin --dry-run    передать --dry-run дочерним скриптам
EOF
  sv_common_help
}

# --- утилиты вывода ---------------------------------------------------------
sa_pad() {
  local text="$1" width="$2" pad
  pad=$((width - ${#text}))
  if [ "$pad" -lt 0 ]; then pad=0; fi
  printf '%s%*s' "$text" "$pad" ""
}

sa_badge() {
  local text="$1" kind="${2:-dim}" color="$C_DIM"
  case "$kind" in
    ok) color="$C_GREEN" ;;
    warn) color="$C_YELLOW" ;;
    err) color="$C_RED" ;;
  esac
  printf '%s%s%s' "$color" "$text" "$C_RESET"
}

sa_line() {
  local num="$1" name="$2" desc="$3" state="$4" kind="$5"
  if [ -n "$state" ]; then
    printf '  %s%s%s) %s %s %s\n' "$C_CYAN" "$num" "$C_RESET" \
      "$(sa_pad "$name" 12)" "$(sa_pad "$desc" 38)" "$(sa_badge "$state" "$kind")"
  else
    printf '  %s%s%s) %s %s\n' "$C_CYAN" "$num" "$C_RESET" \
      "$(sa_pad "$name" 12)" "$desc"
  fi
}

# --- инфо о сервере ---------------------------------------------------------
sa_ip() {
  ip -4 route get 1.1.1.1 2>/dev/null |
    awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }'
}

# Модель CPU, сокеты/ядра/потоки и частота — проверить, что хостер не подсунул другое.
sa_plural() {
  local n="$1" one="$2" few="$3" many="$4"
  case "$n" in
    1) printf '%s %s' "$n" "$one" ;;
    2 | 3 | 4) printf '%s %s' "$n" "$few" ;;
    *) printf '%s %s' "$n" "$many" ;;
  esac
}

sa_cpu() {
  local model sockets cores threads vcpu mhz hyp
  vcpu="$(nproc 2>/dev/null || echo '?')"
  if ! command -v lscpu >/dev/null 2>&1; then
    printf '%s vCPU' "$vcpu"
    return 0
  fi
  model="$(lscpu 2>/dev/null | awk -F': +' '/^Model name/{print $2; exit}')"
  sockets="$(lscpu 2>/dev/null | awk -F': +' '/^Socket\(s\)/{print $2; exit}')"
  cores="$(lscpu 2>/dev/null | awk -F': +' '/^Core\(s\) per socket/{print $2; exit}')"
  threads="$(lscpu 2>/dev/null | awk -F': +' '/^Thread\(s\) per core/{print $2; exit}')"
  mhz="$(lscpu 2>/dev/null | awk -F': +' '/^CPU max MHz/{print int($2); exit}')"
  hyp="$(lscpu 2>/dev/null | awk -F': +' '/^Hypervisor vendor/{print $2; exit}')"

  printf '%s' "${model:-?}"
  if [ -n "$sockets" ] && [ -n "$cores" ] && [ -n "$threads" ]; then
    if [ "$sockets" = "1" ]; then
      printf ' · 1 сокет × %s × %s' "$(sa_plural "$cores" ядро ядра ядер)" "$(sa_plural "$threads" поток потока потоков)"
    else
      printf ' · %s сокетов × %s × %s' "$sockets" "$(sa_plural "$cores" ядро ядра ядер)" "$(sa_plural "$threads" поток потока потоков)"
    fi
  fi
  printf ' = %s vCPU' "$vcpu"
  if [ -n "$mhz" ]; then
    printf ' · %s MHz' "$mhz"
  fi
  if [ -n "$hyp" ]; then
    printf ' · %s' "$hyp"
  fi
}


sa_info() {
  local os kernel cpu ram disk up ver
  os="$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}")"
  kernel="$(uname -r 2>/dev/null || echo '?')"
  cpu="$(sa_cpu)"
  ram="$(awk '/^MemTotal/ { t = $2 } /^MemAvailable/ { a = $2 } END { printf "%.1f GiB (свободно %.1f GiB)", t / 1048576, a / 1048576 }' /proc/meminfo)"
  disk="$(df -h / 2>/dev/null | awk 'NR == 2 { printf "%s из %s (%s)", $3, $2, $5 }')"
  up="$(uptime -p 2>/dev/null || true)"

  sv_rule
  printf ' %s%s%s\n' "$C_BOLD" "$(hostname 2>/dev/null || echo '?')" "$C_RESET"
  sv_rule
  sv_kv "ос" "$os"
  sv_kv "ядро" "$kernel"
  sv_kv "cpu" "$cpu"
  sv_kv "память" "$ram"
  sv_kv "диск" "$disk"
  sv_kv "адрес" "$(sa_ip || echo '?')"
  sv_kv "uptime" "${up#up }"
  if [ -d /opt/sysadmin-scripts/.git ]; then
    ver="$(git -C /opt/sysadmin-scripts rev-parse --short HEAD 2>/dev/null || true)"
    sv_kv "скрипты" "${ver:-?} (/opt/sysadmin-scripts)"
  fi
  sv_rule
}

# --- состояния --------------------------------------------------------------
sa_fail2ban() {
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    printf 'не установлен|dim'
    return 0
  fi
  if ! systemctl is-active --quiet fail2ban 2>/dev/null; then
    printf 'установлен, не запущен|warn'
    return 0
  fi
  local jails
  jails="$(fail2ban-client status 2>/dev/null | awk -F'\t' '/Jail list/ { print $2 }' | tr ',' ' ' | wc -w | tr -d ' ')"
  printf 'active, джейлов: %s|ok' "${jails:-?}"
}

sa_singbox() {
  if ! command -v sing-box >/dev/null 2>&1; then
    printf 'не установлен|dim'
    return 0
  fi
  if [ ! -f /etc/sing-box/config.json ]; then
    printf 'установлен, не настроен|warn'
    return 0
  fi
  local role="exit" transport="reality" state
  state="$(systemctl is-active sing-box 2>/dev/null || echo 'не запущен')"
  if command -v jq >/dev/null 2>&1; then
    if jq -e '[.inbounds[]? | select(.type == "vless")] | length > 0' /etc/sing-box/config.json >/dev/null 2>&1; then
      if jq -e '[.outbounds[]? | select(.type == "vless")] | length > 0' /etc/sing-box/config.json >/dev/null 2>&1; then
        role="relay"
      fi
      if [ "$(jq -r '.inbounds[]? | select(.type == "vless") | .transport.type // "tcp"' /etc/sing-box/config.json 2>/dev/null | head -1)" = "ws" ]; then
        transport="ws"
      fi
    else
      role="чужой конфиг"
    fi
  fi
  if [ "$state" = "active" ]; then
    printf '%s/%s, active|ok' "$role" "$transport"
  else
    printf '%s/%s, %s|warn' "$role" "$transport" "$state"
  fi
}

sa_wireguard() {
  if [ -s /etc/sing-box/sbox/wg.conf ]; then
    printf 'endpoint в sing-box|ok'
  else
    printf 'не настроен|dim'
  fi
}

sa_nginx() {
  local n
  if ! command -v nginx >/dev/null 2>&1; then
    printf 'не установлен|dim'
    return 0
  fi
  n="$(grep -l sysadmin:nginx-tls /etc/nginx/sites-enabled/* 2>/dev/null | wc -l)"
  if [ "${n:-0}" -gt 0 ]; then
    printf 'HSTS на %s сайт(ах)|ok' "$n"
  else
    printf 'без HSTS|warn'
  fi
}

sa_backup() {
  local n
  if ! command -v sysadmin-backup >/dev/null 2>&1; then
    printf 'не установлен|dim'
    return 0
  fi
  n="$(find /root/backups/configs -maxdepth 1 -name '*.tar.gz' 2>/dev/null | wc -l)"
  if [ "${n:-0}" -gt 0 ]; then
    printf 'архивов: %s|ok' "$n"
  else
    printf 'готов, снимков нет|warn'
  fi
}

sa_diag() {
  sv_head "диагностика"
  printf 'сервисы с ошибками:\n'
  systemctl --failed --no-pager 2>/dev/null | head -10 || true
  printf '\nслушающие порты:\n'
  ss -ltnH 2>/dev/null | awk '{ print "  " $4 }' | sort -u | head -15 || true
  printf '\nfail2ban:\n'
  if command -v fail2ban-client >/dev/null 2>&1; then
    fail2ban-client status 2>/dev/null | tail -3 || printf '  не отвечает\n'
  else
    printf '  не установлен\n'
  fi
  sv_head "sing-box"
  if command -v sbox >/dev/null 2>&1; then
    sbox status 2>/dev/null | head -16 || printf '  sbox не отвечает\n'
  else
    printf '  sbox нет\n'
  fi
  printf '\n'
}

sa_call() {
  local bin="$1"
  shift
  if [ ! -x "${BIN_DIR}/${bin}" ]; then
    sv_err "нет команды ${BIN_DIR}/${bin} (переустанови: bootstrap.sh --local)"
    return 1
  fi
  if [ "${#SA_ARGS[@]}" -gt 0 ]; then
    "${BIN_DIR}/${bin}" "${SA_ARGS[@]}" "$@" || true
  else
    "${BIN_DIR}/${bin}" "$@" || true
  fi
}

# --- меню -------------------------------------------------------------------
sa_menu() {
  local ch fb fb_kind sb sb_kind wg wg_kind ng ng_kind bk bk_kind
  while :; do
    fb="$(sa_fail2ban)"
    fb_kind="${fb#*|}"
    fb="${fb%|*}"
    sb="$(sa_singbox)"
    sb_kind="${sb#*|}"
    sb="${sb%|*}"
    wg="$(sa_wireguard)"
    wg_kind="${wg#*|}"
    wg="${wg%|*}"
    ng="$(sa_nginx)"
    ng_kind="${ng#*|}"
    ng="${ng%|*}"
    bk="$(sa_backup)"
    bk_kind="${bk#*|}"
    bk="${bk%|*}"

    sv_head "что настраиваем"
    sa_line 1 "fail2ban" "защита SSH, recidive, логи" "$fb" "$fb_kind"
    sa_line 2 "туннель" "exit, relay, переключение" "$sb" "$sb_kind"
    sa_line 3 "wireguard" "endpoint в sing-box (sbox wg)" "$wg" "$wg_kind"
    sa_line 4 "nginx" "TLS, HSTS, basic auth" "$ng" "$ng_kind"
    sa_line 5 "бэкап" "снимок конфигов (sysadmin-backup)" "$bk" "$bk_kind"
    sa_line 6 "диагностика" "порты, сервисы, ошибки" "" "dim"
    sa_line 0 "выход" "" "" "dim"
    printf '\nвыбор [0]: '

    if ! read -r ch; then
      printf '\n'
      return 0
    fi
    case "${ch:-0}" in
      1) sa_call sysadmin-fail2ban ;;
      2) sa_call sbox ;;
      3) sa_call sbox wg ;;
      4) sa_call sysadmin-nginx ;;
      5) sa_call sysadmin-backup ;;
      6) sa_diag ;;
      0 | q | Q) return 0 ;;
      *) sv_warn "нет такого пункта" ;;
    esac
  done
}

# --- разбор флагов ----------------------------------------------------------
while [ "$#" -gt 0 ]; do
  case "${1:-}" in
    -h | --help) usage; exit 0 ;;
    info) sa_info; exit 0 ;;
    --no-menu) NO_MENU=1; shift ;;
    --dry-run | --no-dry-run | -y | --yes | --non-interactive | --batch | --interactive | --debug)
      SA_ARGS+=("$1")
      shift
      ;;
    *) sv_die "неизвестный флаг: $1 (см. --help)" ;;
  esac
done

sa_info

if [ "$NO_MENU" -eq 1 ] || [ ! -t 0 ]; then
  exit 0
fi

sa_menu
