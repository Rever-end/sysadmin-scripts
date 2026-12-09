#!/usr/bin/env bash
# =============================================================================
# backup/configs.sh - снимок конфигов узла(ов) в архив
#
#   sysadmin-backup                       снять конфиги этого узла
#   sysadmin-backup --list                что попадёт в архив
#   sysadmin-backup --pull HOST|МЕТКА     стянуть по ssh с удалённого узла
#   sysadmin-backup --all                 все узлы из инвентаря
#   sysadmin-backup --keep 7              сколько архивов на узел держать (0 = все)
#
# Инвентарь (вне git): /etc/sysadmin-scripts/inventory
#   метка адрес [пользователь]      # комментарий
# =============================================================================
set -euo pipefail

SCRIPT_NAME="sysadmin-backup"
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

BK_INVENTORY="${BK_INVENTORY:-/etc/sysadmin-scripts/inventory}"
BK_DEST="${BK_DEST:-/root/backups/configs}"
BK_KEEP="${BK_KEEP:-7}"

# Что снимаем. Всё, чего нет на узле, просто пропускается.
BK_PATHS=(
  /etc/sing-box
  /etc/fail2ban
  /etc/nginx
  /etc/letsencrypt
  /etc/wireguard
  /etc/systemd/system
  /etc/apt/sources.list.d/sagernet.list
  /etc/sysadmin-scripts
  /root/.ssh/authorized_keys
)

usage() {
  cat <<'EOF'
sysadmin-backup - снимок конфигов узла в tar.gz

  sysadmin-backup                     конфиги этого узла
  sysadmin-backup --list              только список путей
  sysadmin-backup --pull HOST|МЕТКА   стянуть по ssh с другого узла
  sysadmin-backup --all               все узлы из инвентаря
  sysadmin-backup --keep N            сколько архивов на узел держать (0 = все)

  --dest DIR    куда складывать (по умолчанию /root/backups/configs)
  --dry-run     показать, что будет снято
  -y            без подтверждений

Инвентарь: /etc/sysadmin-scripts/inventory
  метка адрес [пользователь]      # комментарий
EOF
  sv_common_help
}

bk_paths_existing() {
  local p
  for p in "${BK_PATHS[@]}"; do
    [ -e "$p" ] && printf '%s\n' "${p#/}"
  done
}

bk_list() {
  sv_head "что попадает в архив"
  local p n=0
  for p in "${BK_PATHS[@]}"; do
    if [ -e "$p" ]; then
      sv_item "+" "$p"
      n=$((n + 1))
    else
      printf '  %s-%s %s %s(нет)%s\n' "$C_DIM" "$C_RESET" "$p" "$C_DIM" "$C_RESET"
    fi
  done
  sv_head "инвентарь"
  if [ -f "$BK_INVENTORY" ]; then
    sv_kv "файл" "$BK_INVENTORY"
    awk 'NF && $1 !~ /^#/ { printf "  %-12s %s %s\n", $1, $2, ($3 == "" ? "" : "(" $3 ")") }' "$BK_INVENTORY"
  else
    sv_kv "файл" "нет (--pull LABEL будет недоступен, только --pull user@host)"
  fi
  sv_kv "каталог" "$BK_DEST"
  sv_kv "хранить" "$([ "$BK_KEEP" -eq 0 ] && printf 'все' || printf '%s' "$BK_KEEP")"
  printf '\n  найдено путей: %s\n\n' "$n"
}

bk_resolve() {
  local name="$1" line addr user
  if [ -f "$BK_INVENTORY" ]; then
    line="$(awk -v n="$name" '$1 == n && $1 !~ /^#/ { print; exit }' "$BK_INVENTORY" 2>/dev/null || true)"
    if [ -n "$line" ]; then
      # shellcheck disable=SC2086
      set -- $line
      addr="$2"
      user="${3:-root}"
      printf '%s@%s' "$user" "$addr"
      return 0
    fi
  fi
  case "$name" in
    *@*) printf '%s' "$name" ;;
    *) printf 'root@%s' "$name" ;;
  esac
}

bk_retain() {
  local label="$1"
  [ "$BK_KEEP" -gt 0 ] || return 0
  local old
  old="$(find "$BK_DEST" -maxdepth 1 -name "${label}-*.tar.gz" 2>/dev/null | sort -r | tail -n "+$((BK_KEEP + 1))")"
  if [ -n "$old" ]; then
    printf '%s\n' "$old" | while read -r f; do
      [ -n "$f" ] || continue
      sv_run rm -f "$f"
      sv_debug "удалён старый архив: $f"
    done
  fi
}

bk_write_meta() {
  local out="$1" label="$2" target="$3" count="$4"
  local meta="${out%.tar.gz}.info"
  {
    printf 'host:    %s\n' "$label"
    printf 'target:  %s\n' "$target"
    printf 'date:    %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf 'files:   %s\n' "$count"
    printf 'size:    %s\n' "$(du -h "$out" | awk '{print $1}')"
    printf 'sha256:  %s\n' "$(sha256sum "$out" | awk '{print $1}')"
    printf 'restore: tar xzf %s -C /\n' "$(basename "$out")"
  } >"$meta"
  chmod 600 "$meta"
  printf '%s' "$meta"
}

bk_tar_local() {
  local out="$1"
  local -a rel=()
  while IFS= read -r p; do
    rel+=("$p")
  done < <(bk_paths_existing)
  [ "${#rel[@]}" -gt 0 ] || sv_die "нечего снимать: ни один путь из списка не существует"
  tar czf "$out" -C / --exclude='*.bak.*' "${rel[@]}"
}

bk_tar_remote() {
  local target="$1" out="$2"
  local -a rel=()
  while IFS= read -r p; do
    rel+=("$p")
  done < <(bk_paths_existing)
  sv_require_cmd ssh
  if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "test -d /etc" >/dev/null 2>&1; then
    sv_die "нет ssh-доступа к ${target} без пароля (нужен ключ)"
  fi
  ssh -o BatchMode=yes -o ConnectTimeout=20 "$target" "tar czf - -C / --exclude='*.bak.*' ${rel[*]} 2>/dev/null" >"$out"
}

bk_check_archive() {
  local out="$1" n
  [ -s "$out" ] || return 1
  n="$(tar tzf "$out" 2>/dev/null | wc -l | tr -d ' ')"
  [ "${n:-0}" -gt 0 ] || return 1
  printf '%s' "$n"
}

bk_one() {
  local target="$1" label out count
  if [ "$target" = "local" ]; then
    label="$(hostname -s 2>/dev/null || echo local)"
  else
    label="${target##*@}"
  fi
  out="${BK_DEST}/${label}-$(date +%Y%m%d-%H%M%S).tar.gz"

  if [ "$DRY_RUN" -eq 1 ]; then
    sv_log "  [dry-run] снял бы ${target} → ${out}"
    return 0
  fi

  mkdir -p "$BK_DEST"
  chmod 700 "$BK_DEST"

  if [ "$target" = "local" ]; then
    bk_tar_local "$out"
  else
    bk_tar_remote "$target" "$out"
  fi

  chmod 600 "$out"
  if ! count="$(bk_check_archive "$out")"; then
    rm -f "$out"
    sv_err "архив пустой или битый: ${target}"
    return 1
  fi

  local meta
  meta="$(bk_write_meta "$out" "$label" "$target" "$count")"
  sv_ok "${label}: ${count} файлов, $(du -h "$out" | awk '{print $1}')"
  sv_kv "архив" "$out"
  sv_kv "описание" "$meta"
  bk_retain "$label"
  return 0
}

# --- разбор флагов ----------------------------------------------------------
MODE="local"
BK_TARGETS=()
LIST_ONLY=0
while [ "$#" -gt 0 ]; do
  case "${1:-}" in
    --list) LIST_ONLY=1; shift ;;
    --pull) MODE="pull"; BK_TARGETS+=("$(bk_resolve "${2:?нужен хост или метка}")"); shift 2 ;;
    --all) MODE="all"; shift ;;
    --keep) BK_KEEP="${2:?нужно число}"; shift 2 ;;
    --dest) BK_DEST="${2:?нужен каталог}"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *)
      if ! sv_common_flag "$1"; then
        sv_die "неизвестный флаг: $1 (см. --help)"
      fi
      shift
      ;;
  esac
done

sv_init "$SCRIPT_NAME"

if [ "$LIST_ONLY" -eq 1 ]; then
  bk_list
  exit 0
fi

case "$MODE" in
  local)
    sv_head "снимок локального узла"
    bk_one local || sv_die "не удалось снять конфиги"
    ;;
  pull)
    for t in "${BK_TARGETS[@]}"; do
      sv_head "снимок ${t}"
      bk_one "$t" || sv_warn "пропущено: ${t}"
    done
    ;;
  all)
    [ -f "$BK_INVENTORY" ] || sv_die "нет инвентаря ${BK_INVENTORY} (см. --help)"
    sv_head "снимок всех узлов из инвентаря"
    while read -r label addr user; do
      case "$label" in '' | '#'*) continue ;; esac
      sv_head "${label} (${addr})"
      bk_one "${user:-root}@${addr}" || sv_warn "пропущено: ${label}"
    done <"$BK_INVENTORY"
    ;;
esac

sv_head "готово"
sv_kv "каталог" "$BK_DEST"
sv_kv "архивов" "$(find "$BK_DEST" -maxdepth 1 -name '*.tar.gz' 2>/dev/null | wc -l | tr -d ' ')"
printf '\n  восстановить: tar xzf <архив> -C /  (и перезапустить сервисы)\n\n'
