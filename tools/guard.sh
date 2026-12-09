#!/usr/bin/env bash
# =============================================================================
# tools/guard.sh - проверки инвариантов репозитория перед push
#
# Ловит то, на чём мы уже спотыкались руками:
#   - синтаксис всех shell-файлов (bash -n) и shellcheck, если есть
#   - функции определены до case-диспетчера
#   - read-only команды не умеют менять систему
#   - нет двойного экранирования \$ в шаблонах nginx
#   - исполняемые биты в git
#   - нет IP-адресов в трекаемых файлах (кроме документационных и приватных)
#   - секреты/инвентарь не попали под контроль версий
# =============================================================================
set -uo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO" || exit 1

FAILS=0
fail() {
  printf '  FAIL  %s\n' "$*"
  FAILS=$((FAILS + 1))
}
ok() { printf '  ok    %s\n' "$*"; }
head_() { printf '\n%s\n' "$*"; }

# --- 1. синтаксис -----------------------------------------------------------
head_ "синтаксис"
mapfile -t FILES < <(git ls-files '*.sh' 'singbox/sbox' 'sysadmin.sh' | while read -r f; do
  [ -s "$f" ] && printf '%s\n' "$f"
done)
if [ "${#FILES[@]}" -eq 0 ]; then
  fail "не нашёл ни одного скрипта"
fi
for f in "${FILES[@]}"; do
  if bash -n "$f" 2>/dev/null; then
    ok "bash -n $f"
  else
    fail "синтаксис: $f"
  fi
done

# --- 2. shellcheck ----------------------------------------------------------
head_ "shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -x -S warning "${FILES[@]}"; then
    ok "shellcheck чист"
  else
    fail "shellcheck нашёл замечания"
  fi
else
  printf '  skip  shellcheck не установлен\n'
fi

# --- 3. функции до диспетчера ----------------------------------------------
head_ "порядок определений"
if [ -f singbox/sbox ]; then
  disp="$(grep -n '^# --- dispatch' singbox/sbox | cut -d: -f1)"
  if [ -n "$disp" ]; then
    late="$(grep -n '^sb_cmd_[a-z_]*() {' singbox/sbox | awk -F: -v d="$disp" '$1 > d { print $2 }')"
    if [ -z "$late" ]; then
      ok "все sb_cmd_* определены до dispatch"
    else
      fail "определены после dispatch: ${late//$'\n'/ }"
    fi
  else
    fail "не нашёл '# --- dispatch' в singbox/sbox"
  fi
fi

# --- 4. read-only команды не меняют систему --------------------------------
head_ "read-only команды"
if [ -f singbox/sbox ]; then
  body="$(awk '/^sb_cmd_status\(\) \{/,/^}$/' singbox/sbox)"
  if printf '%s' "$body" | grep -qE 'sb_cmd_install|sb_apply_config|sv_run |apt-get'; then
    fail "sb_cmd_status умеет менять систему - это read-only команда"
  else
    ok "sb_cmd_status только читает"
  fi
  if printf '%s' "$body" | grep -q 'sv_confirm'; then
    fail "sb_cmd_status задаёт вопросы (sv_confirm) - не должен"
  else
    ok "sb_cmd_status без вопросов"
  fi
fi

# --- 5. двойное экранирование в шаблонах nginx ----------------------------
head_ "шаблоны nginx"
if [ -f singbox/sbox ]; then
  if grep -qE '\\\\\$[a-z_]' singbox/sbox; then
    fail "двойное экранирование \\\$ в шаблоне: nginx получит литеральный \$"
  else
    ok "переменные nginx экранированы верно"
  fi
fi

# --- 6. исполняемые биты ---------------------------------------------------
head_ "права в git"
bad="$(git ls-files -s '*.sh' 'singbox/sbox' 'sysadmin.sh' 'tools/*.sh' | awk '$1 != "100755" { print $4 }')"
if [ -z "$bad" ]; then
  ok "все скрипты 100755"
else
  fail "не исполняемые: ${bad//$'\n'/ }"
fi

# --- 7. секреты и инвентарь не в git --------------------------------------
head_ "секреты"
tracked="$(git ls-files)"
for pat in 'inventory' 'hosts.local' '.local' 'state.env' 'exits.tsv' 'wg.tsv' '*.log' 'id_rsa'; do
  hit="$(printf '%s\n' "$tracked" | grep -F -- "$pat" | grep -v '^\.gitignore$' || true)"
  if [ -n "$hit" ]; then
    fail "в git попало: ${hit//$'\n'/ }"
  fi
done
[ "$FAILS" -eq 0 ] && ok "инвентаря и стейта в git нет"

# --- 8. IP-адреса в трекаемых файлах -------------------------------------
head_ "IP-адреса"
allowed_ip() {
  case "$1" in
    127.* | 0.0.0.0 | 1.1.1.1 | 1.0.0.1 | 8.8.8.8 | 8.8.4.4 | 9.9.9.9 | 255.255.255.0) return 0 ;;
    10.* | 192.168.*) return 0 ;;
    172.1[6-9].* | 172.2[0-9].* | 172.3[01].*) return 0 ;;
    203.0.113.* | 198.51.100.* | 192.0.2.*) return 0 ;;
    *) return 1 ;;
  esac
}
found=""
for f in $tracked; do
  [ -f "$f" ] || continue
  while read -r ip; do
    [ -n "$ip" ] || continue
    allowed_ip "$ip" || found="${found}${f}: ${ip}"$'\n'
  done < <(grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$f" 2>/dev/null | sort -u)
done
if [ -z "$found" ]; then
  ok "реальных IP в репозитории нет"
else
  printf '%s' "$found" | while read -r line; do
    [ -n "$line" ] && printf '  FAIL  %s\n' "$line"
  done
  FAILS=$((FAILS + 1))
fi

# --- итог ------------------------------------------------------------------
printf '\n'
if [ "$FAILS" -eq 0 ]; then
  printf 'guard: всё чисто\n'
  exit 0
fi
printf 'guard: проблем %s\n' "$FAILS"
exit 1
