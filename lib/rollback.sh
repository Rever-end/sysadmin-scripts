#!/usr/bin/env bash
# =============================================================================
# lib/rollback.sh - откат изменений sysadmin-scripts по манифесту бэкапа
#
#   rollback.sh --list --script fail2ban             показать доступные бэкапы
#   rollback.sh --script fail2ban                    откатить последний
#   rollback.sh --script fail2ban --ts 20260214-1200 откатить конкретный
#   rollback.sh --backup-dir /root/backups/fail2ban/20260214-1200
#   rollback.sh --script sbox --dry-run              посмотреть, что будет
# =============================================================================
set -euo pipefail

SELF_PATH="${BASH_SOURCE[0]}"
if command -v readlink >/dev/null 2>&1; then
  SELF_PATH="$(readlink -f "$SELF_PATH")"
fi
LIB_DIR="$(cd -- "$(dirname -- "$SELF_PATH")" && pwd)"
if [ -f "${LIB_DIR}/common.sh" ]; then
  # shellcheck source=lib/common.sh
  . "${LIB_DIR}/common.sh"
elif [ -f /usr/local/lib/sysadmin/common.sh ]; then
  # shellcheck source=/dev/null
  . /usr/local/lib/sysadmin/common.sh
else
  echo "не найден lib/common.sh" >&2
  exit 1
fi
usage() {
  cat <<'EOF'
Откат по манифесту бэкапа sysadmin-scripts.

  --script NAME        какой скрипт откатывать (fail2ban, sbox, ...)
  --ts TIMESTAMP       конкретный запуск (по умолчанию - последний)
  --backup-dir DIR     явный путь к каталогу бэкапа
  --list               только показать, что есть в бэкапе
  --no-restart         не перезапускать сервисы из services.txt
EOF
  sv_common_help
}

BACKUP_DIR_ARG=""
SCRIPT_ARG=""
TS_ARG=""
LIST_ONLY=0
RESTART_SERVICES=1

while [ $# -gt 0 ]; do
  case "${1:-}" in
    --backup-dir) BACKUP_DIR_ARG="${2:-}"; shift 2 ;;
    --script) SCRIPT_ARG="${2:-}"; shift 2 ;;
    --ts) TS_ARG="${2:-}"; shift 2 ;;
    --list) LIST_ONLY=1; shift ;;
    --no-restart) RESTART_SERVICES=0; shift ;;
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
sv_init "rollback"

resolve_backup_dir() {
  if [ -n "$BACKUP_DIR_ARG" ]; then
    printf '%s' "$BACKUP_DIR_ARG"
    return 0
  fi
  [ -n "$SCRIPT_ARG" ] || sv_die "нужен --script или --backup-dir"
  local root="${SYSADMIN_BACKUP_ROOT}/${SCRIPT_ARG}"
  if [ -n "$TS_ARG" ]; then
    printf '%s' "${root}/${TS_ARG}"
    return 0
  fi
  local last
  last="$(find "$root" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -1)"
  [ -n "$last" ] || sv_die "бэкапов для '$SCRIPT_ARG' нет в $root"
  printf '%s' "$last"
}

SRC_DIR="$(resolve_backup_dir)"
[ -d "$SRC_DIR" ] || sv_die "нет каталога бэкапа: $SRC_DIR"
[ -f "${SRC_DIR}/manifest.tsv" ] || sv_die "нет ${SRC_DIR}/manifest.tsv - это не бэкап sysadmin-scripts"

sv_log "бэкап-источник: $SRC_DIR"

print_manifest() {
  local src bak sum
  local -A seen=()
  while IFS="$(printf '\t')" read -r src bak sum; do
    case "$src" in '' | '#'*) continue ;; esac
    if [ -n "${seen[$src]:-}" ]; then
      continue
    fi
    seen["$src"]=1
    if [ -f "$bak" ]; then
      printf '  ok    %s\n' "$src"
    else
      printf '  НЕТ   %s (бэкап-файл пропал: %s)\n' "$src" "$bak"
    fi
  done <"${SRC_DIR}/manifest.tsv"
  if [ -f "${SRC_DIR}/services.txt" ]; then
    printf 'сервисы к перезапуску:\n'
    sed 's/^/  - /' "${SRC_DIR}/services.txt"
  fi
}

if [ "$LIST_ONLY" -eq 1 ]; then
  sv_log "что будет восстановлено:"
  print_manifest
  exit 0
fi

sv_log "что будет восстановлено:"
print_manifest

sv_confirm "Восстанавливаем?" || sv_die "отменено пользователем"

RESTORED=0
while IFS="$(printf '\t')" read -r src bak sum; do
  case "$src" in '' | '#'*) continue ;; esac

  if [ ! -f "$bak" ]; then
    sv_warn "пропускаю $src: нет файла бэкапа $bak"
    continue
  fi

  if [ -n "$sum" ] && command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$bak" | awk '{print $1}')"
    if [ "$actual" != "$sum" ]; then
      sv_warn "sha256 не совпал для $bak (ожидали $sum, получили $actual) - восстанавливаю как есть"
    fi
  fi

  # страховка: текущее состояние тоже в бэкап, чтобы можно было вернуться
  sv_backup_file "$src"

  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] восстановил бы $src из $bak"
  else
    mkdir -p "$(dirname -- "$src")"
    cp -a -- "$bak" "$src"
    sv_note_change "восстановлен $src из $bak"
    RESTORED=$((RESTORED + 1))
  fi
done <"${SRC_DIR}/manifest.tsv"

if [ "$RESTART_SERVICES" -eq 1 ] && [ -f "${SRC_DIR}/services.txt" ]; then
  while IFS= read -r svc; do
    [ -n "$svc" ] || continue
    sv_systemctl restart "$svc"
  done <"${SRC_DIR}/services.txt"
fi

sv_log "восстановлено файлов: $RESTORED"
sv_finish
