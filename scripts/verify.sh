#!/usr/bin/env bash
# Проверки установки (раздел 5 спецификации). Ничего не меняет, секреты в вывод не попадают.
#   scripts/verify.sh [external|foreign|ru|all] [--chain]
#   external (по умолчанию) - снаружи, с любого ПК с vpn.env: HTTPS-ответы, подписка, geoip
#   foreign / ru                 - на соответствующем сервере (sudo): ufw, sshd, контейнеры, порты, туннель/панель, + external
#   --chain                 - поднять локальный xray (docker) и пройти по цепочке RU Reality / RU XHTTP (нужна ссылка подписки)
# Код выхода != 0, если хоть одна проверка не прошла.
# shellcheck disable=SC2015,SC2018,SC2019
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; export ROOT
. "$ROOT/lib/common.sh"
MODE=external; CHAIN=0
for a in "$@"; do case "$a" in external|foreign|ru|all) MODE=$a ;; --chain) CHAIN=1 ;; *) die "неизвестный аргумент $a" ;; esac; done
load_env
[ -f "$SECRETS_FILE" ] && secret_load
FAIL=0
res() { printf '%-5s %s\n' "$1" "$2"; [ "$1" = OK ] || [ "$1" = INFO ] || FAIL=1; }
code() { curl -s -o /dev/null -m 20 -w '%{http_code}' "$@"; }
expect() { # expect описание ожидаемый_код curl-аргументы...
  local d=$1 e=$2 c; shift 2; c=$(code "$@")
  [ "$c" = "$e" ] && res OK "$d = $c" || res FAIL "$d = $c (ожидалось $e)"
}

external() {
  echo "== Снаружи"
  expect "https://$RU_HOST/" 200 "https://$RU_HOST/"
  expect "https://$RU_HOST/случайный-путь" 404 "https://$RU_HOST/zz-$RANDOM$RANDOM"
  expect "https://$FOREIGN_HOST/" 200 "https://$FOREIGN_HOST/"
  expect "https://$SUB_HOST/ (заглушка)" 200 "https://$SUB_HOST/"
  expect "https://$SUB_HOST/случайный-путь" 404 "https://$SUB_HOST/randompath1234"
  if [ -n "${GEO_TOKEN:-}" ]; then
    local r; r=$(curl -s -o /dev/null -m 30 -w '%{http_code} %{size_download}' "https://$SUB_HOST/$GEO_TOKEN/geoip.dat")
    case "$r" in "200 "*) res OK "тонкий geoip: $r байт" ;; *) res FAIL "тонкий geoip: $r" ;; esac
    expect "geoip без токена" 404 "https://$SUB_HOST/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/geoip.dat"
  else res INFO "GEO_TOKEN неизвестен - проверка geoip пропущена"; fi
  if [ -n "${FIRST_CLIENT_LINK:-}" ]; then
    local body; body=$(curl -s -m 20 -A curl/8.0 "$FIRST_CLIENT_LINK" | python3 -c '
import base64,sys
b=sys.stdin.read().strip()
if "vless://" not in b: b=base64.b64decode(b+"="*(-len(b)%4)).decode()
print(b)' 2>/dev/null)
    [ "$(grep -c '^vless://' <<<"$body")" = 2 ] && res OK "подписка: 2 строки vless://" || res FAIL "подписка: ожидалось 2 строки vless://"
    # ADR-009: Happ получает один Xray-JSON "RU auto" (основной RU RX, запасной RU XHTTP fb, балансировщик)
    local j; j=$(curl -s -m 20 -A Happ/3.0 "$FIRST_CLIENT_LINK" | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: print("не JSON"); sys.exit(1)
d=d if isinstance(d,list) else [d]
if len(d)!=1: print("конфигов %d, ожидался 1" % len(d)); sys.exit(1)
c=d[0]; tags={o.get("tag") for o in c.get("outbounds",[])}
bal=[b.get("tag") for b in c.get("routing",{}).get("balancers",[])]
bad=[x for x in ("RU RX","RU XHTTP fb") if x not in tags]
if bad: print("нет outbound %s" % bad); sys.exit(1)
if "ru-auto" not in bal or "burstObservatory" not in c: print("нет балансировщика ru-auto/burstObservatory"); sys.exit(1)
if any(i["sniffing"].get("routeOnly") is not True for i in c.get("inbounds",[]) if isinstance(i.get("sniffing"),dict)):
    print("ожидается sniffing.routeOnly=true"); sys.exit(1)
rules=c["routing"].get("rules",[])
yt=next((i for i,r in enumerate(rules) if "domain:googlevideo.com" in r.get("domain",[]) and r.get("balancerTag")=="ru-auto"),None)
ru=next((i for i,r in enumerate(rules) if "geoip:ru" in r.get("ip",[]) and r.get("outboundTag")=="direct"),None)
if yt is None or ru is None or yt>=ru:
    print("ожидается правило YouTube перед geoip:ru"); sys.exit(1)
print("ok")' 2>&1)
    [ "$j" = ok ] && res OK "подписка Happ: один Xray-JSON RU auto (RU RX + RU XHTTP fb, балансировщик)" || res FAIL "подписка Happ: $j (правило Happ/шаблон ru-auto: ./deploy.sh panel-config)"
    local h; h=$(curl -s -m 20 -A curl/8.0 -D - -o /dev/null "$FIRST_CLIENT_LINK" | tr 'A-Z' 'a-z')
    grep -q '^routing: happ://routing/onadd/' <<<"$h" && res OK "заголовок routing есть" || res FAIL "нет заголовка routing (фаза panel-config: Happ-профиль не применён?)"
  else res INFO "FIRST_CLIENT_LINK неизвестен - проверка подписки пропущена"; fi
}

server_common() {
  echo "== Сервер ($1)"
  ufw status | grep -q 'Status: active' && res OK "ufw активен" || res FAIL "ufw не активен"
  local s; s=$(sshd -T 2>/dev/null | grep -E '^(passwordauthentication|permitrootlogin)')
  res INFO "sshd: $(tr '\n' ' ' <<<"$s")"
  local c; for c in "${@:2}"; do
    docker ps --format '{{.Names}} {{.Status}}' | grep -q "^$c Up" && res OK "контейнер $c" || res FAIL "контейнер $c не запущен"
  done
  for p in 80 443; do ss -ltnH "sport = :$p" | grep -q . && res OK "слушает :$p" || res FAIL "никто не слушает :$p"; done
}

foreign() {
  server_common FOREIGN remnawave remnawave-db remnawave-redis remnawave-proxy remnanode caddy-selfsteal ru-nodeapi-tunnel
  ss -ltnH "sport = :2223" | grep -q "${PANEL_GATEWAY}" && res OK "туннель слушает ${PANEL_GATEWAY}:2223" || res FAIL "нет ${PANEL_GATEWAY}:2223"
  docker logs caddy-selfsteal 2>&1 | grep -qi 'certificate obtained' \
    && res OK "сертификат FOREIGN выпущен" || res FAIL "сертификат FOREIGN не выпущен: docker logs caddy-selfsteal"
  [ -n "${RW_TOKEN:-}" ] && { PANEL_URL=http://127.0.0.1:3080 python3 "$ROOT/lib/panel.py" status 2>&1 && res OK "обе ноды connected" || res FAIL "ноды не connected"; }
}

ru() {
  server_common RU remnanode caddy-selfsteal remnawave-subscription-page
  ls /opt/remnanode/geo/geoip.dat /opt/remnanode/geo/geosite.dat >/dev/null 2>&1 && res OK "geo-файлы на месте" || res FAIL "нет geo-файлов"
  local p; for p in 3081 3082 3084 9443; do ss -ltnH "sport = :$p" | grep -q . && res OK "слушает :$p" || res FAIL "никто не слушает :$p (профиль применён? фаза panel-config на FOREIGN)"; done
  expect "канал sub-api -> панель (127.0.0.1:3081)" 200 -H 'X-Forwarded-Proto: https' http://127.0.0.1:3081/api/auth/status
}

chain() {
  echo "== Цепочка (локальный xray в docker)"
  command -v docker >/dev/null || { res FAIL "нужен docker для --chain"; return; }
  [ -n "${FIRST_CLIENT_LINK:-}" ] || { res FAIL "нет FIRST_CLIENT_LINK"; return; }
  local d; d=$(mktemp -d); trap 'rm -rf "$d"; docker rm -f vpn-verify-xray >/dev/null 2>&1' RETURN
  curl -s -m 20 -A curl/8.0 "$FIRST_CLIENT_LINK" > "$d/body"  # base64-подписка: RU Reality и RU XHTTP
  local n port=10809
  for n in "RU Reality" "RU XHTTP"; do
    python3 -I "$ROOT/scripts/link2xray.py" "$n" "$d/c.json" "$port" < "$d/body" >/dev/null && res OK "$n: ссылка разобрана" || { res FAIL "$n: ссылка не разобрана"; continue; }
    docker rm -f vpn-verify-xray >/dev/null 2>&1
    docker run -d --rm --name vpn-verify-xray -p "127.0.0.1:$port:$port" -v "$d/c.json:/c.json:ro" \
      --entrypoint xray "remnawave/node:$RW_NODE_VERSION" run -c /c.json >/dev/null; sleep 3
    expect "$n: generate_204" 204 -x "socks5h://127.0.0.1:$port" https://www.google.com/generate_204
    local ip; ip=$(curl -s -m 20 -x "socks5h://127.0.0.1:$port" https://ifconfig.me || true)
    [ "$ip" = "$FOREIGN_IP" ] && res OK "$n: внешний IP = FOREIGN_IP" || res FAIL "$n: внешний IP '$ip', ожидался $FOREIGN_IP"
  done
}

case "$MODE" in
  foreign) foreign; external ;;
  ru) ru; external ;;
  all) external ;;
  external) external ;;
esac
[ "$CHAIN" = 1 ] && chain
echo; [ "$FAIL" = 0 ] && echo "ИТОГ: все проверки пройдены" || { echo "ИТОГ: ЕСТЬ ПРОВАЛЫ (см. FAIL)"; exit 1; }
