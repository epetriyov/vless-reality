#!/usr/bin/env bash
# Добавить клиента VPN (на FOREIGN): sudo ./scripts/add-user.sh <имя>  -> печатает ссылку подписки.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; export ROOT
. "$ROOT/lib/common.sh"
name=${1:-}; [[ $name =~ ^[A-Za-z0-9_-]{3,36}$ ]] || die "использование: $0 <имя> (3-36 символов: буквы, цифры, _ и -)"
load_env; secret_has RW_TOKEN || die "нет RW_TOKEN в $SECRETS_FILE: скрипт запускается на FOREIGN после установки"
secret_load
PANEL_URL=http://127.0.0.1:3080 python3 "$ROOT/lib/panel.py" add-user "$name"
