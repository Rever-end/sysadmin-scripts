#!/usr/bin/env bash
# install.sh - поставить sysadmin-scripts из этого же дерева, без git.
# Тонкая обёртка над bootstrap.sh --local (для привычки "make install").
set -euo pipefail
SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec "${SELF_DIR}/bootstrap.sh" --local "$@"
