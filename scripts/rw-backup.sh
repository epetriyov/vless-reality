#!/usr/bin/env bash
# Локальный бэкап БД панели: pg_dump -Fc + .env панели и ноды; шифруется age, если задан BACKUP_AGE_PUBKEY.
# Ставится установщиком на FOREIGN как /usr/local/sbin/rw-backup.sh + systemd rw-backup.timer. Хранение 14 дней.
set -Eeuo pipefail
umask 077
OUT=/var/backups/remnawave
mkdir -p "$OUT"
TS=$(date +%Y%m%d-%H%M)
TMP=$(mktemp -d /dev/shm/rwb.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
docker exec remnawave-db sh -c 'pg_dump -Fc -U "$POSTGRES_USER" "$POSTGRES_DB"' > "$TMP/db.dump"
cp /opt/remnawave/.env "$TMP/panel.env"
[ -f /opt/remnanode/.env ] && cp /opt/remnanode/.env "$TMP/node.env"
tar -C "$TMP" -cf "$TMP/rw.tar" .
if [ -n "${BACKUP_AGE_PUBKEY:-}" ] && command -v age >/dev/null; then
  age -r "$BACKUP_AGE_PUBKEY" -o "$OUT/rw-$TS.tar.age" "$TMP/rw.tar"
else
  # Без age архив содержит секреты панели в открытом виде: права 600, каталог 700
  cp "$TMP/rw.tar" "$OUT/rw-$TS.tar"
fi
chmod 600 "$OUT"/rw-"$TS".tar*
find "$OUT" -name 'rw-*.tar*' -mtime +14 -delete
