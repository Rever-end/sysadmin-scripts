# sysadmin-scripts

Переиспользуемые скрипты для Debian/Ubuntu. Один репозиторий, одна команда на новом сервере.
Без секретов, без IP, без привязки к конкретной инфраструктуре - только параметры.

## Установка на чистый VPS

    bash <(curl -fsSL https://raw.githubusercontent.com/Rever-end/sysadmin-scripts/main/bootstrap.sh)

Ставит клон в `/opt/sysadmin-scripts` и симлинки в `/usr/local/sbin`:
`sbox`, `sysadmin-fail2ban`, `sysadmin-wireguard`, `sysadmin-nginx`,
`sysadmin-backup`, `sysadmin-rollback`.

    bash <(curl -fsSL .../bootstrap.sh) --ref v1.0.0   # конкретный тег
    bash <(curl -fsSL .../bootstrap.sh) --update       # подтянуть свежий код
    bash <(curl -fsSL .../bootstrap.sh) --uninstall    # снять симлинки

`curl ... | bash` не используйте: pipe съедает stdin, а скрипты интерактивные.
Форма `bash <(curl ...)` оставляет stdin живым.

## Что внутри

| путь | назначение |
|---|---|
| `lib/common.sh` | движок: логи, `--dry-run`, бэкапы, идемпотентные правки, `ask` с дефолтами |
| `lib/rollback.sh` | откат по `manifest.tsv` из любого бэкапа |
| `bootstrap.sh` | установка, обновление и удаление на узле |
| `fail2ban/install-fail2ban.sh` | fail2ban: sshd + recidive (`backend=polling`), ротация лога 500M |
| `singbox/sbox` | CLI над sing-box: `install`, `exit`, `relay`, `switch`, `dump`, `status`, `doctor` |
| `wireguard/setup.sh` | клиент или сервер WG, маршруты по подсетям |
| `nginx/hardening.sh` | TLS, mTLS/basic, `auth_basic off` для путей с `Authorization` |
| `backup/configs.sh` | сбор и rsync конфигов со всех узлов |

## Правила, общие для всех скриптов

- `bash`, `set -euo pipefail`, проверка root и ОС (Debian/Ubuntu), понятный отказ на остальных;
- `--dry-run` - показать и не трогать;  `-y` и `--non-interactive` - для cloud-init и Ansible;
- интерактив спрашивает с дефолтом в скобках, Enter = дефолт;
- бэкап перед любой правкой: `/root/backups/<script>/<ts>/` плюс `.bak.<ts>` рядом с файлом;
- идемпотентность: повторный запуск не дублирует строки и не дёргает сервисы без причины;
- лог: `/root/<script>-<timestamp>.log`;
- в конце - что изменено и как откатить.

## Откат

    sysadmin-fail2ban --rollback            # последний запуск этого скрипта
    sysadmin-fail2ban --rollback=20260214-120045
    sysadmin-rollback --script fail2ban --list
    sysadmin-rollback --backup-dir /root/backups/fail2ban/20260214-120045 --dry-run

Перед восстановлением текущее состояние тоже уезжает в бэкап, поэтому откат отката
тоже возможен. Сервисы из `services.txt` перезапускаются автоматически.

## Разработка

    git clone https://github.com/Rever-end/sysadmin-scripts.git
    make check     # bash -n по всем скриптам
    make lint      # shellcheck
    make fmt       # shfmt
    make install   # симлинки из рабочего дерева

Тестовый цикл на чистом VPS: правка, `git push`, затем на VPS
`bash <(curl -fsSL .../bootstrap.sh) --update`.
Линт гоняется в GitHub Actions на каждый push.

## Чего в репозитории нет и не будет

- IP-адресов, доменов, логинов и ключей - только флаги и переменные;
- инвентаря хостов: `.gitignore` отсекает `inventory*` и `hosts.local*`,
  реальный список узлов держите у себя (например в `/etc/sysadmin-scripts/inventory`).

## Лицензия

MIT, см. `LICENSE`. Пользуйтесь, форкайте, присылайте патчи.
