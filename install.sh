#!/usr/bin/env bash
# Установщик VPN-каскада (клиент -> RU-мост -> FOREIGN-выход, Remnawave). Режим 2: запуск НА сервере.
#
#   Шаг 1, на FOREIGN:  sudo ./install.sh --role foreign                       -> печатает RU_BOOTSTRAP=...
#   Шаг 2, на RU:  sudo ./install.sh --role ru --bootstrap -   (строка со stdin)  -> печатает FOREIGN_FINALIZE=...
#   Шаг 3, на FOREIGN:  sudo ./install.sh --role foreign --finalize -    (строка со stdin)  -> туннель, настройка панели, ссылка подписки
#   Вместо '-' можно --bootstrap-file / --finalize-file ФАЙЛ. Строку аргументом передавать не стоит: ps, журнал sudo, история shell.
#
# Идемпотентно: повторный запуск ничего не ломает и не перегенерирует секреты (state/secrets.env).
# Отдельная фаза:  --phase ИМЯ,  с фазы и дальше:  --from ИМЯ,  план без изменений:  --dry-run
# shellcheck disable=SC2015,SC2012
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export ROOT
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"

usage() {
  cat >&2 <<'USAGE'
Использование: sudo ./install.sh --role foreign|ru [--bootstrap - | --bootstrap-file ФАЙЛ] [--finalize - | --finalize-file ФАЙЛ]
                                 [--final] [--phase ИМЯ | --from ИМЯ] [--dry-run]
  --role foreign                  шаг 1 (панель + нода FOREIGN); с --finalize или --final - шаг 3 (туннель, настройка панели)
  --role ru --bootstrap -    шаг 2 (нода RU, selfsteal, страница подписки); строка RU_BOOTSTRAP из шага 1 читается из stdin
  --bootstrap-file ФАЙЛ      то же, строка RU_BOOTSTRAP берётся из файла
  --finalize - / --finalize-file ФАЙЛ  строка FOREIGN_FINALIZE из шага 2 (stdin / файл); после первого применения сохраняется,
                             повторно передавать не нужно (--final)
  Строки содержат секреты: передавайте через stdin или файл. Вариант --bootstrap STR / --finalize STR (строка в argv)
  работает, но она попадёт в ps, журнал sudo и историю shell - используйте только если иначе нельзя.
  --phase ИМЯ / --from ИМЯ   выполнить только фазу / начиная с фазы (имена - в --dry-run)
  --dry-run                  напечатать план фаз и выйти, ничего не меняя
Параметры - в vpn.env (см. vpn.env.example).
USAGE
  exit "${1:-2}"
}

ROLE=''; BOOTSTRAP=''; FINALIZE=''; BOOTSTRAP_FILE=''; FINALIZE_FILE=''; FINAL=0; ONLY=''; FROM=''
while [ $# -gt 0 ]; do
  case "$1" in
    --role) ROLE=${2:-}; shift 2 ;;
    --bootstrap) BOOTSTRAP=${2:-}; shift 2 ;;
    --bootstrap-file) BOOTSTRAP_FILE=${2:-}; shift 2 ;;
    --finalize) FINALIZE=${2:-}; FINAL=1; shift 2 ;;
    --finalize-file) FINALIZE_FILE=${2:-}; FINAL=1; shift 2 ;;
    --final) FINAL=1; shift ;;
    --phase) ONLY=${2:-}; shift 2 ;;
    --from) FROM=${2:-}; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "неизвестный аргумент: $1" >&2; usage ;;
  esac
done
export DRY_RUN
case "$ROLE" in foreign|ru) ;; *) echo "нужен --role foreign|ru" >&2; usage ;; esac
trap 'on_err $LINENO' ERR

# ---------- состав шагов ----------
FOREIGN_MAIN=(preflight base secrets selfsteal panel panel-bootstrap node emit-bootstrap)
RU_MAIN=(preflight base ru-user geo node selfsteal subpage emit-finalize)
FOREIGN_FINAL=(tunnel panel-config verify link)

phase_desc() {
  case "$1" in
    preflight)       echo "проверки: ОС, root, DNS A-записи, свободные порты 80/443" ;;
    base)            echo "пакеты, docker, ufw, укрепление ssh, unattended-upgrades" ;;
    secrets)         echo "генерация секретов (Reality x25519, shortId, пути, пароли, ключ туннеля) в state/secrets.env" ;;
    selfsteal)       echo "Caddy selfsteal + сайт-заглушка (ACME HTTP-01 на :80, loopback:9443)" ;;
    panel)           echo "Remnawave (postgres, valkey, backend) на 127.0.0.1:3000 + remnawave-proxy на 127.0.0.1:3080" ;;
    panel-bootstrap) echo "первый админ панели, API-токены, ключ нод (lib/panel.py)" ;;
    node)            echo "remnanode ($ROLE)" ;;
    emit-bootstrap)  echo "печать RU_BOOTSTRAP для шага на RU" ;;
    ru-user)         echo "пользователь ${TUNNEL_USER:-nodeapi} и ограниченный ключ для SSH-туннеля (ADR-008)" ;;
    geo)             echo "geo-файлы runetfreedom, тонкий geoip, cron" ;;
    subpage)         echo "subscription-page на 127.0.0.1:3010" ;;
    emit-finalize)   echo "печать FOREIGN_FINALIZE (host key RU) для шага 3" ;;
    tunnel)          echo "контейнер ru-nodeapi-tunnel: SSH-туннель FOREIGN->RU:${RU_SSH_PORT:-22} к API ноды RU" ;;
    panel-config)    echo "профили foreign-exit/ru-bridge, squads, ноды, шаблон ru-auto, хосты, правило Happ, Happ-routing, первый клиент (lib/panel.py)" ;;
    verify)          echo "проверки scripts/verify.sh (не прерывает установку)" ;;
    link)            echo "печать ссылки подписки и команды ssh -L к панели" ;;
    *)               echo "?" ;;
  esac
}

if [ "$ROLE" = ru ]; then STEP=ru; PHASES=("${RU_MAIN[@]}")
elif [ "$FINAL" = 1 ] || [[ " ${FOREIGN_FINAL[*]} " == *" ${ONLY:-@} "* ]]; then STEP=foreign-final; PHASES=("${FOREIGN_FINAL[@]}")
else STEP=foreign-main; PHASES=("${FOREIGN_MAIN[@]}"); fi

select_phases() {
  local p out=() on=0
  if [ -n "$ONLY" ]; then
    [[ " ${PHASES[*]} " == *" $ONLY "* ]] || die "фаза '$ONLY' не входит в шаг $STEP: ${PHASES[*]}"
    SELECTED=("$ONLY"); return
  fi
  [ -z "$FROM" ] && on=1
  for p in "${PHASES[@]}"; do
    [ "$p" = "$FROM" ] && on=1
    [ "$on" = 1 ] && out+=("$p")
  done
  [ ${#out[@]} -gt 0 ] || die "фаза '$FROM' не входит в шаг $STEP: ${PHASES[*]}"
  SELECTED=("${out[@]}")
}

load_env
select_phases
if [ "$ROLE" = ru ]; then MY_SSH_PORT=$RU_SSH_PORT; else MY_SSH_PORT=$FOREIGN_SSH_PORT; fi

if [ "$DRY_RUN" = 1 ]; then
  echo "План (--dry-run, ничего не изменяется): роль=$ROLE шаг=$STEP" >&2
  i=1; for p in "${SELECTED[@]}"; do printf '  %2d. %-16s %s\n' "$i" "$p" "$(phase_desc "$p")"; i=$((i + 1)); done
  exit 0
fi

[ "$EUID" -eq 0 ] || die "запустите от root: sudo ./install.sh --role $ROLE"
state_init
# Остановить старую установку до генерации новой пары ключей под другим именем.
if [ "$ROLE" = foreign ] && grep -E '^[A-Z]+_(REALITY_PRIV|REALITY_PUB|SHORT_ID)=' "$SECRETS_FILE" | grep -Ev '^(RU|FOREIGN)_' >/dev/null; then
  die "обнаружены прежние имена ключей выхода. Сохраните резервную копию и перенесите параметры по docs/server-setup.md, раздел 5"
fi

# Строки RU_BOOTSTRAP / FOREIGN_FINALIZE содержат секреты: stdin ('-') или файл не светятся в ps, журнале sudo и истории shell.
resolve_secret_arg() { # resolve_secret_arg ИМЯ ЗНАЧЕНИЕ ФАЙЛ -> строка без пробельных символов
  local what=$1 val=$2 file=$3
  if [ -n "$file" ]; then
    [ -r "$file" ] || die "$what: файл '$file' не читается"
    val=$(tr -d '[:space:]' < "$file")
    [ -n "$val" ] || die "$what: файл '$file' пуст"
  elif [ "$val" = - ]; then
    [ ! -t 0 ] || log "$what: вставьте строку и нажмите Enter, затем Ctrl-D (лимит длины строки терминала ~4096 символов; если строка длиннее - сохраните её в файл и используйте --*-file)"
    val=$(tr -d '[:space:]' </dev/stdin)
    [ -n "$val" ] || die "$what: со stdin получена пустая строка"
  elif [ -n "$val" ]; then
    warn "$what передан аргументом командной строки: он виден в ps, журнале sudo и истории shell. Лучше '--$what -' (stdin) или '--$what-file ФАЙЛ'" >&2
  fi
  printf '%s' "$val"
}
if [ "$BOOTSTRAP" = - ] && [ "$FINALIZE" = - ]; then die "stdin можно использовать только для одной строки: bootstrap или finalize"; fi
BOOTSTRAP=$(resolve_secret_arg bootstrap "$BOOTSTRAP" "$BOOTSTRAP_FILE")
FINALIZE=$(resolve_secret_arg finalize "$FINALIZE" "$FINALIZE_FILE")

# ====================================================================================================
# Фазы
# ====================================================================================================
APT_UPDATED=0
apt_install() {
  export DEBIAN_FRONTEND=noninteractive
  if [ "$APT_UPDATED" = 0 ]; then apt-get update -qq; APT_UPDATED=1; fi
  apt-get install -y -qq "$@" >/dev/null
}

phase_preflight() {
  check_os
  command -v python3 >/dev/null && command -v curl >/dev/null && command -v openssl >/dev/null || {
    log "ставлю минимум для проверок: python3 curl openssl"; apt_install python3 curl openssl ca-certificates; }
  validate_config
  # DNS: обе стороны должны видеть правильные записи (иначе ACME не выпустит сертификат)
  check_dns "$RU_HOST" "$RU_IP"; check_dns "$SUB_HOST" "$RU_IP"; check_dns "$FOREIGN_HOST" "$FOREIGN_IP"
  local my_ip; [ "$ROLE" = ru ] && my_ip=$RU_IP || my_ip=$FOREIGN_IP
  ip -4 -o addr show 2>/dev/null | grep -q "[[:space:]]$my_ip/" || warn "адрес $my_ip не найден на интерфейсах (за NAT это нормально); проверьте, что роль --role $ROLE запущена на нужном сервере"
  if [ -f /opt/selfsteal/docker-compose.yml ]; then
    log "найдена прошлая установка - проверку портов 80/443 пропускаю"
  else
    local p; for p in 80 443; do ! port_busy "$p" || die "порт $p занят (ss -ltnp 'sport = :$p'); освободите его: установщику нужны 80 и 443"; done
  fi
  if [ "$ROLE" = foreign ] && ! docker network inspect remnawave-network >/dev/null 2>&1; then
    ip -4 route 2>/dev/null | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ {print $1}' \
      | python3 -c '
import ipaddress, sys
want = ipaddress.ip_network(sys.argv[1], strict=False)
for line in sys.stdin:
    r = ipaddress.ip_network(line.strip(), strict=False)
    if r.prefixlen > 0 and r.overlaps(want):
        sys.exit(1)' "$PANEL_SUBNET" \
      || die "подсеть $PANEL_SUBNET пересекается с маршрутами хоста (ip -4 route); задайте PANEL_SUBNET/PANEL_GATEWAY в vpn.env"
  fi
  local mem; mem=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
  [ "$mem" -ge 900 ] || warn "мало памяти: ${mem} МБ (для FOREIGN с панелью нужно >= 2 ГБ, для RU >= 1 ГБ)"
}

ssh_service() { systemctl list-unit-files 2>/dev/null | grep -q '^ssh\.service' && echo ssh || echo sshd; }

harden_ssh() {
  [ "$HARDEN_SSH" = 1 ] || { warn "HARDEN_SSH=0: укрепление ssh пропущено"; return 0; }
  local admin=${SUDO_USER:-root} home keys
  home=$(getent passwd "$admin" | cut -d: -f6)
  keys="$home/.ssh/authorized_keys"
  if [ ! -s "$keys" ]; then
    warn "нет $keys - вход по паролю НЕ отключаю (иначе потеряете доступ). Добавьте ssh-ключ и повторите: --phase base"
    return 0
  fi
  local root_login=no
  [ "$admin" = root ] && root_login=prohibit-password
  # имя 00-: на Ubuntu cloud-init кладёт 50-cloud-init.conf с PasswordAuthentication yes, первая директива побеждает
  cat > /etc/ssh/sshd_config.d/00-hardening.conf <<EOF
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin $root_login
EOF
  if sshd -t; then
    systemctl reload "$(ssh_service)"
    log "ssh: пароли отключены, PermitRootLogin=$root_login (проверьте вход по ключу во второй сессии ДО выхода из этой)"
  else
    rm -f /etc/ssh/sshd_config.d/00-hardening.conf
    warn "sshd -t не принял конфиг укрепления, файл удалён"
  fi
}

phase_base() {
  local pkgs=(ufw curl ca-certificates unattended-upgrades python3 gettext-base openssl cron)
  [ "$ROLE" = foreign ] && pkgs+=(age)
  apt_install "${pkgs[@]}"
  if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
    warn "docker не найден: выполняю внешний скрипт get.docker.com от root. Чтобы не доверять ему, заранее поставьте docker сами (apt install docker.io docker-compose-v2) и перезапустите"
    log "ставлю docker (get.docker.com)"
    curl -fsSL https://get.docker.com | sh >/dev/null
  fi
  systemctl enable --now docker >/dev/null 2>&1
  [ -z "${SUDO_USER:-}" ] || [ "$SUDO_USER" = root ] || usermod -aG docker "$SUDO_USER"

  # ufw: наружу только ssh, 80, 443. Контейнеры с network_mode: host подчиняются ufw;
  # порты bridge-контейнеров (-p) его обходят, поэтому панель публикуется только на 127.0.0.1.
  # Защита от потери доступа: sshd должен реально слушать порт, который мы оставляем открытым.
  ss -ltnH "sport = :$MY_SSH_PORT" 2>/dev/null | grep -q . \
    || die "sshd не слушает порт $MY_SSH_PORT, а ufw оставит открытым только его: после включения ufw вы потеряете доступ. Узнайте реальный порт (sshd -T | grep '^port'; ss -ltnp | grep sshd) и задайте SSH_PORT (или RU_SSH_PORT/FOREIGN_SSH_PORT) в vpn.env. ufw не изменялся."
  local sp ssh_ports
  ssh_ports=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' || true)
  sp=$(tr "\n" " " <<<"$ssh_ports")
  case " $sp " in *" $MY_SSH_PORT "*) ;; *) [ -z "$ssh_ports" ] || warn "в sshd -T порты: $sp; в vpn.env: $MY_SSH_PORT" ;; esac
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw allow "${MY_SSH_PORT}/tcp" >/dev/null
  for sp in $ssh_ports; do [ "$sp" = "$MY_SSH_PORT" ] || ufw allow "${sp}/tcp" >/dev/null; done
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  if [ "$ROLE" = foreign ]; then
    ufw allow from "$PANEL_SUBNET" to any port 2222 proto tcp comment 'panel -> FOREIGN node API' >/dev/null
    ufw allow from "$PANEL_SUBNET" to any port 2223 proto tcp comment 'panel -> RU node API via ssh tunnel' >/dev/null
  fi
  ufw --force enable >/dev/null
  log "ufw: $(ufw status | grep -c ALLOW) правил(а) allow"

  printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > /etc/apt/apt.conf.d/20auto-upgrades
  harden_ssh
}

gen_x25519() { # gen_x25519 PREFIX -> secrets PREFIX_PRIV / PREFIX_PUB
  secret_has "${1}_PRIV" && secret_has "${1}_PUB" && return 0
  local out priv pub
  out=$(docker run --rm --entrypoint xray "remnawave/node:$RW_NODE_VERSION" x25519)
  # формат вывода зависит от версии Xray: "Private key:/Public key:" или "PrivateKey:/Password (PublicKey):"
  # (разбор проверен на образе remnawave/node:3.4.2, Xray 26.7.28)
  priv=$(awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}' <<<"$out")
  pub=$(awk -F': *' 'tolower($1) ~ /public|password/ {print $2; exit}' <<<"$out")
  [ -n "$priv" ] && [ -n "$pub" ] || die "не удалось разобрать вывод xray x25519 (фаза secrets, функция gen_x25519)"
  secret_set "${1}_PRIV" "$priv"; secret_set "${1}_PUB" "$pub"
  log "сгенерирована пара Reality ${1}"
}

phase_secrets() {
  docker pull -q "remnawave/node:$RW_NODE_VERSION" >/dev/null
  ensure_secret APP_SECRET rand_hex 64
  ensure_secret METRICS_PASS rand_hex 64
  ensure_secret WEBHOOK_SECRET_HEADER rand_hex 64
  ensure_secret POSTGRES_PASSWORD rand_hex 24
  ensure_secret PANEL_ADMIN_PASSWORD rand_pass
  gen_x25519 FOREIGN_REALITY; gen_x25519 RU_REALITY
  ensure_secret FOREIGN_SHORT_ID rand_hex 8
  ensure_secret RU_SHORT_ID rand_hex 8
  ensure_secret RU_XHTTP_PATH rand_alnum 24
  ensure_secret GEO_TOKEN rand_alnum 32 _-
  local d=/opt/ru-nodeapi-tunnel
  mkdir -p "$d"
  if [ ! -f "$d/id_ed25519" ]; then
    ssh-keygen -q -t ed25519 -N '' -C nodeapi-tunnel@foreign -f "$d/id_ed25519"
    log "создан ключ SSH-туннеля"
  fi
  chown 65532 "$d/id_ed25519"  # uid пользователя tun в templates/tunnel/Dockerfile
  chmod 400 "$d/id_ed25519"
  chmod 644 "$d/id_ed25519.pub"
  secret_load
}

SITE_SRC() { echo "${SITE_DIR:-$ROOT/site}"; }

phase_selfsteal() {
  secret_load
  local d=/opt/selfsteal host sub_flag
  if [ "$ROLE" = ru ]; then host=$RU_HOST; else host=$FOREIGN_HOST; fi
  # на RU путь XHTTP приходит из RU_BOOTSTRAP: пустое значение молча ломает транспорт RU XHTTP
  [ "$ROLE" != ru ] || secret_has RU_XHTTP_PATH || die "нет RU_XHTTP_PATH: передайте RU_BOOTSTRAP (--bootstrap - / --bootstrap-file) в этом запуске или выполните шаг 2 целиком"
  mkdir -p "$d/html" "$d/logs"
  cp -a "$(SITE_SRC)/." "$d/html/"
  if [ "$ROLE" = foreign ]; then
    # сайт FOREIGN отличается брендом, чтобы два хоста не выглядели копиями друг друга
    local brand=${SITE_BRAND_FOREIGN//\\/\\\\}; brand=${brand//&/\\&}; brand=${brand//\//\\/}  # экранируем \ & / для sed
    sed -i "s/Ясный Берег/${brand}/g" "$d"/html/*.html
  fi
  find "$d/html" -type d -exec chmod 755 {} + ; find "$d/html" -type f -exec chmod 644 {} +

  if [ "$ROLE" = foreign ]; then sed '/@@SUB_BEGIN/,/@@SUB_END/d' "$ROOT/templates/selfsteal/Caddyfile.tpl" > "$d/Caddyfile"
  else cp "$ROOT/templates/selfsteal/Caddyfile.tpl" "$d/Caddyfile"; fi
  sub_flag=$ROLE
  SELF_STEAL_DOMAIN=$host render "$ROOT/templates/selfsteal/env.tpl" "$d/.env" 600 SELF_STEAL_DOMAIN SUB_HOST RU_XHTTP_PATH ACME_EMAIL
  # на FOREIGN нет RU_XHTTP_PATH: без переменной Caddy берёт заведомо недостижимый путь
  [ "$sub_flag" = ru ] || sed -i '/^RU_XHTTP_PATH=/d' "$d/.env"
  render "$ROOT/templates/selfsteal/docker-compose.yml.tpl" "$d/docker-compose.yml" 644 CADDY_VERSION

  log "валидация Caddyfile"
  docker run --rm --network none --env-file "$d/.env" -v "$d/Caddyfile:/etc/caddy/Caddyfile:ro" \
    "caddy:$CADDY_VERSION" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
  compose "$d" up -d
}

phase_panel() {
  secret_load
  local d=/opt/remnawave
  mkdir -p "$d/proxy"
  render "$ROOT/templates/remnawave/env.tpl" "$d/.env" 600 POSTGRES_PASSWORD APP_SECRET METRICS_PASS WEBHOOK_SECRET_HEADER SUB_HOST FOREIGN_HOST
  render "$ROOT/templates/remnawave/docker-compose.yml.tpl" "$d/docker-compose.yml" 644 \
    RW_PANEL_VERSION RW_POSTGRES_VERSION RW_VALKEY_VERSION PANEL_SUBNET PANEL_GATEWAY
  render "$ROOT/templates/proxy/docker-compose.yml.tpl" "$d/proxy/docker-compose.yml" 644 CADDY_VERSION
  cp "$ROOT/templates/proxy/Caddyfile" "$d/proxy/Caddyfile"
  compose "$d" up -d
  compose "$d/proxy" up -d
  log "жду панель на 127.0.0.1:3080 (до 4 минут, первый старт долгий: миграции БД)"
  wait_for 240 "панель отвечает" curl -fsS -o /dev/null http://127.0.0.1:3080/api/auth/status \
    || die "панель не поднялась: docker logs remnawave --tail 50"
}

# Выполнить lib/panel.py; stdout (строки KEY=VALUE) -> secrets.env, stderr - в лог. Секреты в лог не попадают.
panel_py() { # panel_py КОМАНДА -> заполняет глобальный PANEL_OUT
  secret_load
  export PANEL_URL=http://127.0.0.1:3080
  local rc=0
  PANEL_OUT=$(python3 "$ROOT/lib/panel.py" "$@") || rc=$?
  return $rc
}
store_kv() { # сохранить строки KEY=VALUE из PANEL_OUT в secrets.env
  local line k v
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    k=${line%%=*}; v=${line#*=}
    [[ $k =~ ^[A-Z0-9_]+$ ]] || continue
    secret_set "$k" "$v"
  done <<<"$PANEL_OUT"
}

phase_panel-bootstrap() {
  local rc=0
  panel_py bootstrap || rc=$?
  store_kv
  if [ "$rc" = 10 ]; then
    cat >&2 <<EOF

Автоматическая регистрация первого администратора недоступна (API register отклонён).
Сделайте вручную и перезапустите фазу:
  1. ssh -L 3080:127.0.0.1:3080 <FOREIGN>      (на вашем ПК)
  2. откройте http://localhost:3080 и создайте администратора:
       логин:  $PANEL_ADMIN_USER
       пароль: значение PANEL_ADMIN_PASSWORD из $SECRETS_FILE
  3. sudo ./install.sh --role foreign --phase panel-bootstrap      (или с ПК: ./deploy.sh foreign-panel - фаза идемпотентна)
EOF
    exit 10
  elif [ "$rc" != 0 ]; then
    die "panel.py bootstrap завершился с кодом $rc"
  fi
  secret_load
  for k in NODE_SECRET_KEY RW_TOKEN RW_SUBPAGE_TOKEN; do secret_has "$k" || die "после bootstrap нет $k"; done
}

phase_node() {
  secret_load
  local d=/opt/remnanode
  mkdir -p "$d"
  if [ "$ROLE" = ru ]; then need_bootstrap; fi   # понятное сообщение, если RU_BOOTSTRAP не передан
  require_vars NODE_SECRET_KEY
  render "$ROOT/templates/remnanode/env.tpl" "$d/.env" 600 NODE_SECRET_KEY
  if [ "$ROLE" = ru ]; then
    [ -s "$d/geo/geoip.dat" ] && [ -s "$d/geo/geosite.dat" ] || die "нет geo-файлов в $d/geo: выполните --phase geo"
    render "$ROOT/templates/remnanode/docker-compose.ru.yml.tpl" "$d/docker-compose.yml" 644 RW_NODE_VERSION
  else
    render "$ROOT/templates/remnanode/docker-compose.foreign.yml.tpl" "$d/docker-compose.yml" 644 RW_NODE_VERSION
  fi
  compose "$d" up -d
  # нода без профиля из панели "ждёт конфиг" - это штатно до фазы panel-config
  if [ "$ROLE" = foreign ]; then install_backup; fi
}

# Локальный бэкап БД панели по таймеру: ставится всегда; с BACKUP_AGE_PUBKEY архив шифруется age,
# без него - обычный tar (chmod 600, каталог 700) с секретами панели.
install_backup() {
  install -m 755 "$ROOT/scripts/rw-backup.sh" /usr/local/sbin/rw-backup.sh
  printf 'BACKUP_AGE_PUBKEY=%s\n' "$BACKUP_AGE_PUBKEY" > /etc/default/rw-backup; chmod 600 /etc/default/rw-backup
  install -m 644 "$ROOT/templates/systemd/rw-backup.service" /etc/systemd/system/rw-backup.service
  install -m 644 "$ROOT/templates/systemd/rw-backup.timer" /etc/systemd/system/rw-backup.timer
  systemctl daemon-reload
  systemctl enable --now rw-backup.timer >/dev/null 2>&1
  if [ -n "$BACKUP_AGE_PUBKEY" ]; then log "бэкап БД панели: rw-backup.timer (ежедневно 03:30, 14 дней, /var/backups/remnawave, шифрование age)"
  else warn "BACKUP_AGE_PUBKEY не задан: бэкап БД панели (rw-backup.timer, /var/backups/remnawave) хранится БЕЗ шифрования, chmod 600"; fi
}

phase_emit-bootstrap() {
  secret_load
  local pub payload b64
  pub=$(cat /opt/ru-nodeapi-tunnel/id_ed25519.pub)
  payload=$(printf 'NODE_SECRET_KEY=%s\nRW_SUBPAGE_TOKEN=%s\nRU_XHTTP_PATH=%s\nGEO_TOKEN=%s\nTUNNEL_PUB=%s\n' \
    "$NODE_SECRET_KEY" "$RW_SUBPAGE_TOKEN" "$RU_XHTTP_PATH" "$GEO_TOKEN" "$pub")
  b64=$(printf '%s' "$payload" | base64 | tr -d '\n')
  printf 'RU_BOOTSTRAP=%s\n' "$b64"
  cat >&2 <<EOF

Шаг 1 завершён. Строка RU_BOOTSTRAP выше содержит секреты - передайте её на RU по защищённому каналу
и не публикуйте. На RU-сервере передайте строку через stdin или файл (не аргументом: аргумент виден в ps,
журнале sudo и истории shell):
  sudo ./install.sh --role ru --bootstrap -              (вставьте строку, Enter, Ctrl-D)
  sudo ./install.sh --role ru --bootstrap-file ФАЙЛ      (файл с одной строкой, права 600; удалите после установки)
EOF
}

# ---------- RU ----------
ingest_bootstrap() {
  [ -n "$BOOTSTRAP" ] || return 0
  local decoded line k v
  decoded=$(printf '%s' "$BOOTSTRAP" | base64 -d 2>/dev/null) || die "RU_BOOTSTRAP: не base64"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    k=${line%%=*}; v=${line#*=}
    case "$k" in
      NODE_SECRET_KEY|RW_SUBPAGE_TOKEN|RU_XHTTP_PATH|GEO_TOKEN|TUNNEL_PUB) secret_set "$k" "$v" ;;
      *) warn "RU_BOOTSTRAP: неизвестный ключ '$k' проигнорирован" ;;
    esac
  done <<<"$decoded"
  log "RU_BOOTSTRAP принят"
}
need_bootstrap() {
  local k; for k in NODE_SECRET_KEY RW_SUBPAGE_TOKEN RU_XHTTP_PATH GEO_TOKEN TUNNEL_PUB; do
    secret_has "$k" || die "нет $k: передайте RU_BOOTSTRAP из шага 1 (--bootstrap - через stdin или --bootstrap-file ФАЙЛ)"
  done
  secret_load
}

phase_ru-user() {
  need_bootstrap
  if ! id "$TUNNEL_USER" >/dev/null 2>&1; then
    useradd -m -s /usr/sbin/nologin "$TUNNEL_USER"
    # '*' вместо '!': заблокированная учётка (!) может не пускать по ключу. VERIFY: sshd пускает `ssh -N` с nologin
    usermod -p '*' "$TUNNEL_USER"
  fi
  local home; home=$(getent passwd "$TUNNEL_USER" | cut -d: -f6)
  install -d -m 700 -o "$TUNNEL_USER" -g "$TUNNEL_USER" "$home/.ssh"
  # restrict: без pty/agent/X11; port-forwarding возвращает только проброс; permitopen - только API ноды
  printf 'from="%s",restrict,port-forwarding,permitopen="127.0.0.1:2222",command="/bin/false" %s\n' "$FOREIGN_IP" "$TUNNEL_PUB" \
    > "$home/.ssh/authorized_keys"
  chown "$TUNNEL_USER:$TUNNEL_USER" "$home/.ssh/authorized_keys"; chmod 600 "$home/.ssh/authorized_keys"
  log "пользователь $TUNNEL_USER: вход только с $FOREIGN_IP, только проброс на 127.0.0.1:2222"
}

phase_geo() {
  need_bootstrap
  install -m 755 "$ROOT/scripts/update-geo.sh" /usr/local/bin/update-geo.sh
  install -m 755 "$ROOT/scripts/slim_geoip.py" /usr/local/bin/slim_geoip.py
  cat > /usr/local/bin/update-geo-slim.sh <<EOF
#!/bin/bash
set -euo pipefail
D=/opt/selfsteal/html/${GEO_TOKEN}
mkdir -p "\$D"; chmod 755 "\$D"
python3 /usr/local/bin/slim_geoip.py /opt/remnanode/geo/geoip.dat "\$D/geoip.dat" RU PRIVATE
chmod 644 "\$D/geoip.dat"
EOF
  chmod 700 /usr/local/bin/update-geo-slim.sh
  # обновление файлов - без рестарта ноды (рестарт обрывает клиентов); отложенный рестарт - раз в неделю ночью (вс 01:17 UTC),
  # и только если файлы реально менялись с последнего старта ноды
  printf '17 */12 * * * root /usr/local/bin/update-geo.sh >>/var/log/update-geo.log 2>&1\n17 1 * * 0 root /usr/local/bin/update-geo.sh --restart-if-pending >>/var/log/update-geo.log 2>&1\n' > /etc/cron.d/update-geo
  printf '47 */12 * * * root /usr/local/bin/update-geo-slim.sh >>/var/log/update-geo.log 2>&1\n' > /etc/cron.d/update-geo-slim
  chmod 644 /etc/cron.d/update-geo /etc/cron.d/update-geo-slim
  log "скачиваю geo-файлы (десятки МБ)"
  /usr/local/bin/update-geo.sh >>/var/log/update-geo.log 2>&1 || { tail -5 /var/log/update-geo.log >&2; die "geo-файлы не скачаны"; }
  /usr/local/bin/update-geo-slim.sh
  ls -l /opt/remnanode/geo >&2
  log "клиентский geoip.dat обновлён"
}

phase_subpage() {
  need_bootstrap
  local d=/opt/subscription-page
  mkdir -p "$d"
  # VERIFY: имена переменных окружения subscription-page 8.0.0 (REMNAWAVE_PANEL_URL, REMNAWAVE_API_TOKEN, APP_PORT)
  render "$ROOT/templates/subscription-page/env.tpl" "$d/.env" 600 RW_SUBPAGE_TOKEN
  render "$ROOT/templates/subscription-page/docker-compose.yml.tpl" "$d/docker-compose.yml" 644 RW_SUBPAGE_VERSION
  # VERIFY: до фазы panel-config на :3081 никто не слушает, контейнер может перезапускаться (restart: always) - это нормально
  compose "$d" up -d
}

phase_emit-finalize() {
  local key payload b64
  key=$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)
  [ -n "$key" ] || die "нет /etc/ssh/ssh_host_ed25519_key.pub"
  payload=$(printf 'RU_HOST_KEY=%s\n' "$key")
  b64=$(printf '%s' "$payload" | base64 | tr -d '\n')
  printf 'FOREIGN_FINALIZE=%s\n' "$b64"
  cat >&2 <<EOF

Шаг 2 завершён. Вернитесь на FOREIGN и выполните (строка через stdin/файл, не аргументом):
  sudo ./install.sh --role foreign --finalize -               (вставьте строку FOREIGN_FINALIZE, Enter, Ctrl-D)
  sudo ./install.sh --role foreign --finalize-file ФАЙЛ
EOF
}

# ---------- FOREIGN, шаг 3 ----------
ingest_finalize() {
  if [ -n "$FINALIZE" ]; then
    local decoded line
    decoded=$(printf '%s' "$FINALIZE" | base64 -d 2>/dev/null) || die "FOREIGN_FINALIZE: не base64"
    while IFS= read -r line; do
      case "$line" in RU_HOST_KEY=ssh-ed25519\ *) secret_set RU_HOST_KEY "${line#RU_HOST_KEY=}" ;; esac
    done <<<"$decoded"
  fi
  secret_has RU_HOST_KEY || die "нет RU_HOST_KEY: передайте FOREIGN_FINALIZE из шага 2 (--finalize - через stdin или --finalize-file ФАЙЛ)"
  secret_load
}

phase_tunnel() {
  ingest_finalize
  local d=/opt/ru-nodeapi-tunnel host=$RU_IP
  [ "$RU_SSH_PORT" = 22 ] || host="[$RU_IP]:$RU_SSH_PORT"
  printf '%s %s\n' "$host" "$RU_HOST_KEY" > "$d/known_hosts"; chmod 644 "$d/known_hosts"
  cp "$ROOT/templates/tunnel/Dockerfile" "$d/Dockerfile"
  SSH_PORT=$RU_SSH_PORT render "$ROOT/templates/tunnel/docker-compose.yml.tpl" "$d/docker-compose.yml" 644 SSH_PORT PANEL_GATEWAY TUNNEL_USER RU_IP
  # адрес шлюза существует только при поднятой docker-сети панели
  docker network inspect remnawave-network >/dev/null 2>&1 || die "нет docker-сети remnawave-network: сначала шаг 1 (панель)"
  compose "$d" up -d --build
  wait_for 90 "туннель слушает ${PANEL_GATEWAY}:2223" bash -c "ss -ltnH 'sport = :2223' | grep -q '${PANEL_GATEWAY}'" \
    || { docker logs --tail 20 ru-nodeapi-tunnel >&2 || true
         die "туннель не поднялся. Частые причины: RU не принял ключ (фаза ru-user на RU), другой SSH_PORT, AllowUsers в sshd RU"; }
}

phase_panel-config() {
  local rc=0
  panel_py configure || rc=$?
  store_kv
  [ "$rc" = 0 ] || die "lib/panel.py configure завершился с кодом $rc (фаза идемпотентна: исправьте причину и перезапустите --phase panel-config)"
}

phase_verify() {
  "$ROOT/scripts/verify.sh" foreign || warn "часть проверок не прошла - см. вывод выше (установка не прервана)"
}

phase_link() {
  secret_load
  local link; link=$(secret_get FIRST_CLIENT_LINK)
  [ -n "$link" ] || die "ссылка подписки не найдена: выполните --phase panel-config"
  printf 'SUBSCRIPTION_LINK=%s\n' "$link"
  cat >&2 <<EOF

Готово. Ссылка подписки первого клиента ($FIRST_CLIENT) напечатана выше (строка SUBSCRIPTION_LINK=...).
Панель (только через ssh-туннель):
  ssh -L 3080:127.0.0.1:3080 <FOREIGN>     затем http://localhost:3080
  логин: $PANEL_ADMIN_USER, пароль: PANEL_ADMIN_PASSWORD в $SECRETS_FILE
Добавить пользователей: docs/runbook.md
EOF
}

# ====================================================================================================
log "роль=$ROLE шаг=$STEP фазы: ${SELECTED[*]}"
# RU_BOOTSTRAP принимается один раз до всех фаз (stdin читается единожды); ограниченные --phase получают те же секреты
if [ "$ROLE" = ru ]; then ingest_bootstrap; fi
for p in "${SELECTED[@]}"; do
  CURRENT_PHASE=$p
  RERUN_HINT="sudo ./install.sh --role $ROLE$([ "$STEP" = foreign-final ] && echo ' --final') --phase $p"
  banner "$p" "$(phase_desc "$p")"
  "phase_$p"
done
log "готово: ${SELECTED[*]}"
