#!/usr/bin/env bash
# =============================================================================
# bootstrap.sh - установка sysadmin-scripts на чистый Debian/Ubuntu
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/Rever-end/sysadmin-scripts/main/bootstrap.sh)
#   bash <(curl -fsSL .../bootstrap.sh) --ref v1.0.0        конкретный тег
#   bash <(curl -fsSL .../bootstrap.sh) --update            подтянуть свежий код
#   bash <(curl -fsSL .../bootstrap.sh) --uninstall         снести
#
# Скрипт самодостаточен: при запуске из <(...) его собственный путь - /dev/fd/N,
# поэтому lib/common.sh здесь не подключается.
# =============================================================================
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/Rever-end/sysadmin-scripts.git}"
REF="${REF:-main}"
INSTALL_DIR="${INSTALL_DIR:-/opt/sysadmin-scripts}"
LIB_LINK_DIR="/usr/local/lib/sysadmin"
BIN_DIR="/usr/local/sbin"
TS="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="/root/bootstrap-${TS}.log"

MODE="install"
LOCAL=0
DRY_RUN=0
ASSUME_YES=0
FORCE=0
NO_MENU=0

# name->path внутри репо
LINKS=(
  "sysadmin:sysadmin.sh"
  "sbox:singbox/sbox"
  "sysadmin-fail2ban:fail2ban/install-fail2ban.sh"
  "sysadmin-wireguard:wireguard/setup.sh"
  "sysadmin-nginx:nginx/hardening.sh"
  "sysadmin-backup:backup/configs.sh"
  "sysadmin-rollback:lib/rollback.sh"
)

_log() {
  local lvl="$1"
  shift
  printf '[%s] %-5s %s\n' "$(date '+%H:%M:%S')" "$lvl" "$*" | tee -a "$LOG_FILE" >&2
}
inf() { _log INFO "$*"; }
ok_() { _log OK "$*"; }
wrn() { _log WARN "$*"; }
die() {
  _log ERROR "$*"
  _log ERROR "лог: $LOG_FILE"
  exit 1
}

run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    inf "[dry-run] $*"
    return 0
  fi
  "$@"
}

usage() {
  cat <<'EOF'
Установка sysadmin-scripts.

  --ref REF          ветка или тег (по умолчанию main)
  --dir PATH         куда ставить (по умолчанию /opt/sysadmin-scripts)
  --update           обновить существующий клон (git fetch + reset --hard)
  --local            не качать с GitHub, ставить из этого же дерева
  --uninstall        убрать симлинки (клон останется, если не дать -y)
  --force            не спрашивать при обновлении/удалении
  --dry-run          показать, что будет сделано
  -y, --yes          без вопросов
  -h, --help         эта справка

Переменные: REPO_URL, REF, INSTALL_DIR
EOF
}

while [ $# -gt 0 ]; do
  case "${1:-}" in
    --ref) REF="${2:?нужен ref}"; shift 2 ;;
    --dir) INSTALL_DIR="${2:?нужен путь}"; shift 2 ;;
    --update) MODE="update"; shift ;;
    --uninstall) MODE="uninstall"; shift ;;
    --local) LOCAL=1; shift ;;
    # shellcheck disable=SC2034  # --force пока только дублирует -y
    --force) FORCE=1; ASSUME_YES=1; shift ;;
    --no-menu) NO_MENU=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -y | --yes) ASSUME_YES=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "неизвестный флаг: $1 (см. --help)" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "нужен root (сейчас: $(id -un))"
: >"$LOG_FILE"
if [ "$DRY_RUN" -eq 1 ]; then inf "=== bootstrap sysadmin-scripts, режим: ${MODE}, dry-run ==="; else inf "=== bootstrap sysadmin-scripts, режим: ${MODE} ==="; fi
inf "лог: $LOG_FILE"

# --- проверка ОС ------------------------------------------------------------
[ -r /etc/os-release ] || die "нет /etc/os-release - это не Debian/Ubuntu"
# shellcheck disable=SC1091
OS_ID="$(. /etc/os-release && printf '%s' "${ID:-}")"
OS_PRETTY="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-unknown}")"
case "$OS_ID" in
  debian | ubuntu) ok_ "ОС: $OS_PRETTY" ;;
  *) die "ОС '$OS_ID' не поддерживается. Нужен Debian или Ubuntu ($OS_PRETTY)" ;;
esac

# --- зависимости ------------------------------------------------------------
ensure_git() {
  command -v git >/dev/null 2>&1 && return 0
  inf "git не найден, ставлю"
  run env DEBIAN_FRONTEND=noninteractive apt-get update -qq
  run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git ca-certificates
  command -v git >/dev/null 2>&1 || die "не удалось поставить git"
  ok_ "git установлен"
}

# --- получение кода ---------------------------------------------------------
fetch_repo() {
  if [ "$LOCAL" -eq 1 ]; then
    SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    case "$SELF" in
      /dev/fd/* | /proc/*) die "--local требует запуска из файла, а не из <(curl ...)" ;;
    esac
    INSTALL_DIR="$SELF"
    REF="$(git -C "$INSTALL_DIR" rev-parse --short HEAD 2>/dev/null || echo local)"
    ok_ "использую локальное дерево: $INSTALL_DIR"
    return 0
  fi

  if [ -d "${INSTALL_DIR}/.git" ]; then
    if [ "$MODE" != "update" ]; then
      ok_ "клон уже есть: $INSTALL_DIR (обновить: --update)"
      return 0
    fi
    if [ "$ASSUME_YES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ -t 0 ]; then
      printf 'Обновить %s до %s? Локальные правки будут потеряны (y/n) [n]: ' "$INSTALL_DIR" "$REF"
      read -r ans || ans=""
      [ "${ans:-n}" = "y" ] || die "отменено"
    fi
    inf "обновляю до $REF"
    run git -C "$INSTALL_DIR" fetch --depth 1 origin "$REF"
    run git -C "$INSTALL_DIR" reset --hard FETCH_HEAD
  else
    ensure_git
    inf "клонирую $REPO_URL ($REF) -> $INSTALL_DIR"
    run mkdir -p "$(dirname -- "$INSTALL_DIR")"
    run git clone --depth 1 --branch "$REF" -- "$REPO_URL" "$INSTALL_DIR"
  fi

  [ "$DRY_RUN" -eq 1 ] && return 0
  REF="$(git -C "$INSTALL_DIR" rev-parse --short HEAD)"
  ok_ "версия: $REF"
}

# --- симлинки ---------------------------------------------------------------
link_scripts() {
  run mkdir -p "$BIN_DIR" "$LIB_LINK_DIR"
  local pair name path
  for pair in "${LINKS[@]}"; do
    name="${pair%%:*}"
    path="${pair#*:}"
    if [ ! -s "${INSTALL_DIR}/${path}" ]; then
      wrn "пропускаю ${name}: ${path} ещё нет в репозитории"
      if [ -L "${BIN_DIR}/${name}" ]; then run rm -f "${BIN_DIR}/${name}"; fi
      continue
    fi
    run ln -sfn "${INSTALL_DIR}/${path}" "${BIN_DIR}/${name}"
    inf "  ${BIN_DIR}/${name} -> ${path}"
  done
  if [ -s "${INSTALL_DIR}/lib/common.sh" ]; then
    run ln -sfn "${INSTALL_DIR}/lib/common.sh" "${LIB_LINK_DIR}/common.sh"
    inf "  ${LIB_LINK_DIR}/common.sh -> lib/common.sh"
  fi
  ok_ "симлинки обновлены"
}

uninstall() {
  local pair name
  for pair in "${LINKS[@]}"; do
    name="${pair%%:*}"
    if [ -L "${BIN_DIR}/${name}" ]; then
      run rm -f "${BIN_DIR}/${name}"
      inf "  удалён ${BIN_DIR}/${name}"
    fi
  done
  [ -L "${LIB_LINK_DIR}/common.sh" ] && run rm -f "${LIB_LINK_DIR}/common.sh"
  if [ -d "$INSTALL_DIR" ] && [ "$INSTALL_DIR" != "/" ]; then
    if [ "$ASSUME_YES" -eq 1 ]; then
      run rm -rf "$INSTALL_DIR"
      inf "  удалён $INSTALL_DIR"
    else
      inf "  клон оставлен: $INSTALL_DIR (удалить: --uninstall -y)"
    fi
  fi
  ok_ "удалено"
}

case "$MODE" in
  uninstall)
    uninstall
    inf "готово"
    ;;
  *)
    fetch_repo
    link_scripts
    printf '\n' >&2
    ok_ "готово. Лог: $LOG_FILE"
    inf "дальше:"
    inf "  sysadmin-fail2ban --dry-run        проверка без изменений"
    inf "  sysadmin-fail2ban -y               поставить fail2ban"
    inf "  sbox status                       состояние sing-box"
    inf "  обновить код:  bootstrap.sh --update"
    ;;
esac

# после установки в интерактиве открываем меню
if [ "$MODE" != "uninstall" ] && [ "$NO_MENU" -eq 0 ] && [ "$ASSUME_YES" -eq 0 ] && [ "$DRY_RUN" -eq 0 ] && [ -t 0 ]; then
  inf "открываю меню (не нужно: --no-menu)"
  "${BIN_DIR}/sysadmin" || true
fi
