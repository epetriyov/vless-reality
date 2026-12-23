#!/usr/bin/env bash
# Обновление geo-файлов (runetfreedom) на RU: /opt/remnanode/geo/{geoip,geosite}.dat.
# Ставится установщиком в /usr/local/bin/update-geo.sh. Лог: /var/log/update-geo.log.
#
#   update-geo.sh                    скачать; файлы заменяются атомарно (mv в том же каталоге), только если содержимое изменилось.
#                                    Ноду НЕ перезапускает (рестарт обрывает клиентские сессии): ставит метку .pending-restart.
#   update-geo.sh --restart-if-pending   перезапустить remnanode, только если есть метка и нода стартовала раньше неё
#                                    (Xray перечитывает geo только при рестарте). Cron: раз в неделю ночью.
#   GEO_RESTART=1 update-geo.sh      перезапустить сразу, если файлы изменились (ручной запуск).
set -Eeuo pipefail
GEO_DIR="${GEO_DIR:-/opt/remnanode/geo}"
MARK="$GEO_DIR/.pending-restart"
MIN_BYTES=$((1024 * 1024))
now() { date -Is; }

node_running() { [ "$(docker inspect -f '{{.State.Running}}' remnanode 2>/dev/null || true)" = true ]; }
restart_node() {
  docker restart remnanode >/dev/null
  rm -f "$MARK"
  echo "$(now) remnanode перезапущен (причина: $1); клиентские сессии были разорваны"
}

if [ "${1:-}" = --restart-if-pending ]; then
  [ -f "$MARK" ] || { echo "$(now) geo не менялись с последнего рестарта - нода не перезапускается"; exit 0; }
  node_running || { echo "$(now) remnanode не запущен - рестарт пропущен, метка оставлена"; exit 0; }
  started=$(date -d "$(docker inspect -f '{{.State.StartedAt}}' remnanode)" +%s)
  if [ "$started" -gt "$(stat -c %Y "$MARK")" ]; then
    rm -f "$MARK"; echo "$(now) нода уже стартовала после обновления geo - рестарт не нужен"; exit 0
  fi
  restart_node "еженедельное применение обновлённых geo-файлов"
  exit 0
fi

# VERIFY: основной источник - GitHub releases; из РФ он иногда медленный, поэтому есть запасное зеркало jsDelivr
SRC_MAIN="https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download"
SRC_MIRROR="https://cdn.jsdelivr.net/gh/runetfreedom/russia-v2ray-rules-dat@release"

mkdir -p "$GEO_DIR"
changed=0
for f in geoip.dat geosite.dat; do
  tmp=$(mktemp "$GEO_DIR/.$f.XXXXXX")
  trap 'rm -f "$tmp"' EXIT
  ok=0
  for src in "$SRC_MAIN" "$SRC_MIRROR"; do
    if curl -fsSL --retry 3 --max-time 300 -o "$tmp" "$src/$f" \
       && [ "$(stat -c %s "$tmp")" -ge "$MIN_BYTES" ]; then ok=1; break; fi
  done
  if [ "$ok" != 1 ]; then echo "$(now) $f: не удалось скачать (или файл < 1 МБ), старый файл оставлен" >&2; rm -f "$tmp"; continue; fi
  if [ -f "$GEO_DIR/$f" ] && cmp -s "$tmp" "$GEO_DIR/$f"; then rm -f "$tmp"; continue; fi
  chmod 644 "$tmp"; mv "$tmp" "$GEO_DIR/$f"; changed=1
  echo "$(now) $f обновлён"
done
if [ "$changed" = 1 ]; then
  touch "$MARK"
  if [ "${GEO_RESTART:-0}" = 1 ] && node_running; then
    restart_node "GEO_RESTART=1, файлы изменились"
  elif node_running; then
    echo "$(now) файлы изменились; remnanode НЕ перезапущен, новые geo применятся при еженедельном рестарте (вс 01:17 UTC) или вручную: update-geo.sh --restart-if-pending"
  fi
fi
[ -s "$GEO_DIR/geoip.dat" ] && [ -s "$GEO_DIR/geosite.dat" ] || { echo "geo-файлов нет" >&2; exit 1; }
