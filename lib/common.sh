#!/usr/bin/env bash
# =============================================================================
# lib/common.sh - общий движок sysadmin-scripts
# Требует bash >= 4.
# Подключение из скрипта в репо:
#   . "$(dirname "$0")/../lib/common.sh"
# Подключение, если скрипт скопирован на узел в одиночку:
#   . /usr/local/lib/sysadmin/common.sh
# =============================================================================
# shellcheck shell=bash

if [ -n "${_SYSADMIN_COMMON_LOADED:-}" ]; then
  return 0
fi
_SYSADMIN_COMMON_LOADED=1

# --- значения по умолчанию (скрипт может переопределить ДО подключения) ------
SYSADMIN_LOG_DIR="${SYSADMIN_LOG_DIR:-/root}"
SYSADMIN_BACKUP_ROOT="${SYSADMIN_BACKUP_ROOT:-/root/backups}"
DRY_RUN="${DRY_RUN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
NONINTERACTIVE="${NONINTERACTIVE:-0}"
DEBUG="${DEBUG:-0}"
SYSADMIN_TS="${SYSADMIN_TS:-$(date +%Y%m%d-%H%M%S)}"

SCRIPT_NAME="${SCRIPT_NAME:-$(basename "${0:-script}")}"
LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)"
LOG_FILE="${LOG_FILE:-}"
BACKUP_DIR="${BACKUP_DIR:-}"
MANIFEST="${MANIFEST:-}"
CHANGED=()
SV_LAST_BACKUP=""

# --- вывод ------------------------------------------------------------------
_sv_ts() { date '+%H:%M:%S'; }

_sv_wlog() {
  [ -n "$LOG_FILE" ] || return 0
  printf '%s\n' "$*" >>"$LOG_FILE" 2>/dev/null || true
}

sv_log() {
  _sv_wlog "[$(_sv_ts)] INFO  $*"
  printf '%s\n' "$*"
}

sv_ok() {
  _sv_wlog "[$(_sv_ts)] OK    $*"
  printf '  %sok%s    %s\n' "$C_GREEN" "$C_RESET" "$*"
}

sv_warn() {
  _sv_wlog "[$(_sv_ts)] WARN  $*"
  printf '  %swarn%s  %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2
}

sv_err() {
  _sv_wlog "[$(_sv_ts)] ERROR $*"
  printf '  %serr%s   %s\n' "$C_RED" "$C_RESET" "$*" >&2
}

sv_debug() {
  [ "$DEBUG" -eq 1 ] || return 0
  _sv_wlog "[$(_sv_ts)] DEBUG $*"
  printf '  debug %s\n' "$*" >&2
}

sv_die() {
  sv_err "$*"
  if [ -n "$LOG_FILE" ]; then
    sv_err "лог: $LOG_FILE"
  fi
  exit "${SYSADMIN_EXIT_CODE:-1}"
}

# --- проверки окружения -----------------------------------------------------
sv_require_root() {
  [ "$(id -u)" -eq 0 ] || sv_die "нужен root (сейчас: $(id -un)). Перезапусти через sudo"
}

sv_detect_os() {
  if [ ! -r /etc/os-release ]; then
    sv_die "нет /etc/os-release - это не Debian/Ubuntu. Скрипт рассчитан только на них"
  fi
  OS_ID="$(. /etc/os-release && printf '%s' "${ID:-}")"
  # shellcheck disable=SC2034  # для отчётов, используется в будущих проверках
  OS_VERSION="$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")"
  OS_PRETTY="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-unknown}")"
  OS_CODENAME="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")"

  case "$OS_ID" in
    debian | ubuntu) : ;;
    *)
      sv_die "ОС '$OS_ID' не поддерживается. Нужен Debian или Ubuntu (найдено: $OS_PRETTY)"
      ;;
  esac

  if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    sv_die "нужен bash >= 4, найден $BASH_VERSION"
  fi

  if command -v apt-get >/dev/null 2>&1; then
    # shellcheck disable=SC2034  # оставлено для будущих скриптов
    PKG_MANAGER=apt
  else
    sv_die "нет apt-get - это не Debian/Ubuntu ($OS_PRETTY)"
  fi

  sv_debug "ОС: $OS_PRETTY, кодовое имя: ${OS_CODENAME:-n/a}"
}

sv_require_cmd() {
  local missing=() c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    sv_die "не найдены команды: ${missing[*]}"
  fi
}

# --- разбор общих флагов ----------------------------------------------------
# Возвращает 0, если флаг понят и обработан; 1 - это чужой флаг, разбирай сам.
sv_common_flag() {
  case "${1:-}" in
    --dry-run) DRY_RUN=1; return 0 ;;
    --no-dry-run) DRY_RUN=0; return 0 ;;
    -y | --yes) ASSUME_YES=1; NONINTERACTIVE=1; return 0 ;;
    --non-interactive | --batch) NONINTERACTIVE=1; return 0 ;;
    --interactive) NONINTERACTIVE=0; return 0 ;;
    --debug) DEBUG=1; return 0 ;;
    *) return 1 ;;
  esac
}

sv_common_help() {
  cat <<'HELP'
Общие флаги (работают во всех скриптах):
  --dry-run              показать, что будет сделано, ничего не менять
  --yes, -y              не спрашивать, всё по умолчанию (для cloud-init/Ansible)
  --non-interactive      то же, но без -y: где можно - берём дефолт
  --debug                подробный вывод
  --help, -h             эта справка
HELP
}

# --- инициализация запуска --------------------------------------------------
_sv_on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ -n "$LOG_FILE" ]; then
    printf '  error завершились с кодом %s. Лог: %s\n' "$rc" "$LOG_FILE" >&2
  fi
  return "$rc"
}

sv_init() {
  if [ -n "$LOG_FILE" ] && [ -f "$LOG_FILE" ]; then
    sv_debug "sv_init: лог уже открыт, продолжаю в $LOG_FILE"
    return 0
  fi

  SCRIPT_NAME="${1:-$SCRIPT_NAME}"
  LOG_FILE="${SYSADMIN_LOG_DIR}/${SCRIPT_NAME}-${SYSADMIN_TS}.log"
  BACKUP_DIR="${SYSADMIN_BACKUP_ROOT}/${SCRIPT_NAME}/${SYSADMIN_TS}"
  MANIFEST="${BACKUP_DIR}/manifest.tsv"

  mkdir -p "$SYSADMIN_LOG_DIR"
  : >"$LOG_FILE"

  trap '_sv_on_exit' EXIT
  trap 'sv_warn "прервано пользователем"; exit 130' INT TERM

  sv_log "=== $SCRIPT_NAME @ $(hostname 2>/dev/null || echo unknown), $(date '+%Y-%m-%d %H:%M:%S') ==="
  sv_log "лог: $LOG_FILE"
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_warn "режим --dry-run: изменения НЕ применяются"
  fi
}

# --- выполнение команд с учётом dry-run -------------------------------------
sv_run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] $*"
    return 0
  fi
  sv_debug "exec: $*"
  "$@"
}

sv_run_sh() {
  local code="$1"
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] sh -c: $code"
    return 0
  fi
  sv_debug "exec sh -c: $code"
  bash -c "$code"
}

# --- бэкап и манифест -------------------------------------------------------
sv_note_change() {
  CHANGED+=("$*")
  _sv_wlog "[$(_sv_ts)] CHANGE $*"
}

sv_backup_init() {
  [ -d "$BACKUP_DIR" ] && return 0
  mkdir -p "${BACKUP_DIR}/files"
  printf '# path\tbackup\tsha256\n' >"$MANIFEST"
}

# Бэкап файла: дерево в /root/backups/<script>/<ts>/ + .bak.<ts> рядом с файлом.
sv_backup_file() {
  local src="$1"
  if [ ! -e "$src" ]; then
    sv_debug "бэкап не нужен, файла нет: $src"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] бэкап: $src"
    return 0
  fi

  sv_backup_init
  if [ -f "$MANIFEST" ] && awk -F'\t' -v p="$src" '$1 == p { f = 1 } END { exit(f ? 0 : 1) }' "$MANIFEST"; then
    sv_debug "уже в бэкапе этого запуска: $src"
    return 0
  fi
  local rel="${src#/}"
  local dst="${BACKUP_DIR}/files/${rel}"
  mkdir -p "$(dirname -- "$dst")"
  cp -a -- "$src" "$dst"
  cp -a -- "$src" "${src}.bak.${SYSADMIN_TS}"

  local sum=""
  if command -v sha256sum >/dev/null 2>&1; then
    sum="$(sha256sum "$src" | awk '{print $1}')"
  fi
  printf '%s\t%s\t%s\n' "$src" "$dst" "$sum" >>"$MANIFEST"
  SV_LAST_BACKUP="$dst"
  sv_debug "бэкап: $src -> $dst (+ ${src}.bak.${SYSADMIN_TS})"
}

# --- идемпотентная правка конфигов ------------------------------------------
# Блок между маркерами. Повторный запуск с тем же tag заменяет блок, не дублирует.
sv_ensure_block() {
  local file="$1" tag="$2" content="$3"
  local begin="# >>> sysadmin:${tag} >>>"
  local end="# <<< sysadmin:${tag} <<<"
  local tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/sv-block.XXXXXX")"

  if [ -f "$file" ]; then
    awk -v b="$begin" -v e="$end" '
      $0 == b { skip = 1; next }
      $0 == e { skip = 0; next }
      skip != 1 { print }
    ' "$file" >"$tmp"
  else
    : >"$tmp"
  fi

  {
    printf '%s\n' "$begin"
    cat "$content"
    printf '%s\n' "$end"
  } >>"$tmp"

  if [ -f "$file" ] && cmp -s "$file" "$tmp"; then
    sv_debug "без изменений: $file [$tag]"
    rm -f "$tmp"
    return 0
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] обновил бы блок [$tag] в $file"
    sv_note_change "[dry-run] обновил бы блок [$tag] в $file"
    rm -f "$tmp"
    return 0
  fi

  sv_backup_file "$file"
  mkdir -p "$(dirname -- "$file")"
  cat "$tmp" >"$file"
  rm -f "$tmp"
  sv_note_change "блок [$tag] в $file"
}

# Одна строка. Добавляет только если её нет.
sv_ensure_line() {
  local file="$1" line="$2"
  if [ -f "$file" ] && grep -qxF -- "$line" "$file" 2>/dev/null; then
    sv_debug "строка уже есть в $file: $line"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] добавил бы в $file: $line"
    sv_note_change "[dry-run] добавил бы в $file: $line"
    return 0
  fi
  sv_backup_file "$file"
  mkdir -p "$(dirname -- "$file")"
  printf '%s\n' "$line" >>"$file"
  sv_note_change "строка в $file: $line"
}

# --- ввод -------------------------------------------------------------------

# Чтение строки с обрезкой CR (вставка из Windows/Telegram приносит \r).
_sv_read() {
  local __v="$1" __line=""
  IFS= read -r __line || __line=""
  __line="${__line%$'\r'}"
  printf -v "$__v" '%s' "$__line"
}
sv_is_interactive() {
  [ "$NONINTERACTIVE" -eq 0 ] && [ -t 0 ]
}

sv_ask() {
  local __var="$1" __prompt="$2" __default="${3:-}" __answer=""
  if ! sv_is_interactive; then
    printf -v "$__var" '%s' "$__default"
    sv_log "  $__prompt -> ${__default:-<пусто>} (дефолт, неинтерактив)"
    return 0
  fi
  printf '%s [%s]: ' "$__prompt" "$__default"
  _sv_read __answer
  if [ -z "$__answer" ]; then
    __answer="$__default"
  fi
  printf -v "$__var" '%s' "$__answer"
  _sv_wlog "[$(_sv_ts)] ASK   $__prompt -> $__answer"
}

sv_ask_yn() {
  local prompt="$1" default="${2:-n}" answer=""
  if ! sv_is_interactive; then
    sv_log "  $prompt -> $default (неинтерактив)"
    [ "$default" = "y" ] && return 0
    return 1
  fi
  while :; do
    printf '%s (y/n) [%s]: ' "$prompt" "$default"
    _sv_read answer
    if [ -z "$answer" ]; then
      answer="$default"
    fi
    case "$answer" in
      y | Y | yes | Yes | да | Да) return 0 ;;
      n | N | no | No | нет | Нет) return 1 ;;
      *) printf '  ответь y или n\n' ;;
    esac
  done
}

sv_ask_choice() {
  local __var="$1" __prompt="$2" __default="$3"
  shift 3
  local options=("$@") i answer="" default_label="$__default"
  for i in "${!options[@]}"; do
    if [ "${options[$i]}" = "$__default" ]; then
      default_label=$((i + 1))
    fi
  done
  if ! sv_is_interactive; then
    printf -v "$__var" '%s' "$__default"
    sv_log "  $__prompt -> $__default (неинтерактив)"
    return 0
  fi
  printf '%s\n' "$__prompt"
  for i in "${!options[@]}"; do
    printf '  %d) %s\n' "$((i + 1))" "${options[$i]}"
  done
  while :; do
    printf 'выбор [%s]: ' "$default_label"
    _sv_read answer
    if [ -z "$answer" ]; then
      answer="$__default"
    fi
    if [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -ge 1 ] && [ "$answer" -le "${#options[@]}" ]; then
      printf -v "$__var" '%s' "${options[$((answer - 1))]}"
      return 0
    fi
    for i in "${options[@]}"; do
      if [ "$answer" = "$i" ]; then
        printf -v "$__var" '%s' "$i"
        return 0
      fi
    done
    printf '  нет такого варианта\n'
  done
}

sv_confirm() {
  local prompt="${1:-Продолжаем?}"
  if [ "$ASSUME_YES" -eq 1 ] || [ "$NONINTERACTIVE" -eq 1 ]; then
    sv_log "  $prompt -> да (авто)"
    return 0
  fi
  sv_ask_yn "$prompt" y
}

sv_plan() {
  local line
  sv_log "--- план ---"
  for line in "$@"; do
    sv_log "  $line"
  done
  sv_log "------------"
}

# --- systemctl с учётом dry-run ---------------------------------------------
sv_systemctl() {
  if ! command -v systemctl >/dev/null 2>&1; then
    sv_warn "systemctl не найден, пропускаю: systemctl $*"
    return 0
  fi
  sv_run systemctl "$@"
}

# --- финал: что изменено и как откатить -------------------------------------
sv_finish() {
  printf '\n'
  sv_log "=== готово: $SCRIPT_NAME ==="
  if [ "${#CHANGED[@]}" -eq 0 ]; then
    sv_log "изменений нет (повторный запуск на уже настроенном узле?)"
  else
    sv_log "что изменено:"
    local c
    for c in "${CHANGED[@]}"; do
      sv_log "  - $c"
    done
  fi

  if [ -d "$BACKUP_DIR" ]; then
    sv_log "бэкап:     $BACKUP_DIR"
    sv_log "манифест:  $MANIFEST"
    sv_log "как откатить:"
    sv_log "  bash ${0} --rollback=${SYSADMIN_TS}"
    sv_log "  или: ${LIB_DIR}/rollback.sh --backup-dir ${BACKUP_DIR}"
  else
    if [ "$DRY_RUN" -eq 1 ]; then sv_log "в --dry-run бэкапы не создаются - так и задумано"; else sv_log "бэкапов не создавалось (менять было нечего)"; fi
  fi

  sv_log "лог:       $LOG_FILE"
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_warn "это был --dry-run, ничего не применено"
  fi
}

# Запомнить сервис, который надо перезапустить при откате.
# Пишется в <backup>/services.txt, дубликатов не бывает.
sv_service_depends() {
  local svc="$1"
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_debug "dry-run: записал бы сервис для отката: $svc"
    return 0
  fi
  sv_backup_init
  if [ -f "$MANIFEST" ] && awk -F'\t' -v p="$src" '$1 == p { f = 1 } END { exit(f ? 0 : 1) }' "$MANIFEST"; then
    sv_debug "уже в бэкапе этого запуска: $src"
    return 0
  fi
  printf '%s\n' "$svc" >>"${BACKUP_DIR}/services.txt"
  sort -u -o "${BACKUP_DIR}/services.txt" "${BACKUP_DIR}/services.txt"
}

# --- полная перезапись файла -------------------------------------------------
# Пишет content-файл в file. Всегда возвращает 0, изменения видны по CHANGED[].
sv_write_file() {
  local file="$1" content="$2" mode="${3:-0644}"
  if [ -f "$file" ] && cmp -s -- "$content" "$file"; then
    sv_debug "без изменений: $file"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] перезаписал бы $file"
    sv_note_change "[dry-run] перезаписал бы $file"
    return 0
  fi
  sv_backup_file "$file"
  mkdir -p "$(dirname -- "$file")"
  if [ -f "$file" ]; then
    cat "$content" >"$file"
  else
    install -m "$mode" -- "$content" "$file"
  fi
  sv_note_change "перезаписан $file"
  return 0
}

# --- цвета (только в терминале; NO_COLOR=1 отключает) -----------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'
  C_DIM=$'\033[2m'
  C_BOLD=$'\033[1m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_RED=$'\033[31m'
  C_CYAN=$'\033[36m'
else
  C_RESET=""
  C_DIM=""
  C_BOLD=""
  C_GREEN=""
  C_YELLOW=""
  C_RED=""
  C_CYAN=""
fi

sv_head() {
  printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"
}

sv_rule() {
  local line
  printf -v line '%s' "$(printf '─%.0s' {1..58})"
  printf '%s%s%s\n' "$C_DIM" "$line" "$C_RESET"
}

# Строка "ключ   значение" с выравниванием по символам (не по байтам).
sv_kv() {
  local key="$1" val="${2:-}" pad
  pad=$((14 - ${#key}))
  if [ "$pad" -lt 1 ]; then pad=1; fi
  printf '  %s%s%s%*s%s\n' "$C_DIM" "$key" "$C_RESET" "$pad" "" "$val"
}

sv_item() {
  printf '  %s%s)%s %s\n' "$C_CYAN" "$1" "$C_RESET" "$2"
}

