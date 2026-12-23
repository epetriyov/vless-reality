#!/usr/bin/env bash
# Общие функции для install.sh / deploy.sh / scripts/*. Подключается через `source`, сам ничего не выполняет.
# shellcheck shell=bash disable=SC1090,SC1091,SC2034

: "${ROOT:?ROOT должен быть задан до подключения lib/common.sh}"
STATE_DIR="${STATE_DIR:-$ROOT/state}"
SECRETS_FILE="$STATE_DIR/secrets.env"
DRY_RUN="${DRY_RUN:-0}"

# ---------- логирование (секреты в лог не попадают: функции принимают только текст сообщения) ----------
if [ -t 2 ]; then C_B=$'\033[1m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_R=$'\033[31m'; C_0=$'\033[0m'; else C_B=; C_G=; C_Y=; C_R=; C_0=; fi
ts()    { date '+%H:%M:%S'; }
log()   { printf '%s[%s]%s %s\n' "$C_G" "$(ts)" "$C_0" "$*" >&2; }
warn()  { printf '%s[%s] ВНИМАНИЕ:%s %s\n' "$C_Y" "$(ts)" "$C_0" "$*" >&2; }
die()   { printf '%s[%s] ОШИБКА:%s %s\n' "$C_R" "$(ts)" "$C_0" "$*" >&2; exit 1; }
banner() { printf '\n%s== Фаза %s: %s ==%s\n' "$C_B" "$1" "$2" "$C_0" >&2; }

on_err() {
  local code=$? line=$1
  printf '%s[%s] Сбой на строке %s (код %s), фаза "%s".%s\n' "$C_R" "$(ts)" "$line" "$code" "${CURRENT_PHASE:-?}" "$C_0" >&2
  printf 'Исправьте причину и перезапустите только эту фазу: %s\n' "${RERUN_HINT:-см. docs/server-setup.md, раздел "Если фаза упала"}" >&2
}

# run CMD...: выполнить или (при --dry-run) только показать
run() {
  if [ "$DRY_RUN" = 1 ]; then printf '[dry-run] %s\n' "$*" >&2; return 0; fi
  "$@"
}

# ---------- окружение ----------
load_env() {
  # versions.env всегда из репозитория; vpn.env - из $VPN_ENV или ROOT/vpn.env
  set -a
  # shellcheck disable=SC1091
  . "$ROOT/config/versions.env"
  local f="${VPN_ENV:-$ROOT/vpn.env}"
  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    . "$f"
  elif [ "$DRY_RUN" = 1 ]; then
    warn "vpn.env не найден, для плана используется vpn.env.example"
    # shellcheck disable=SC1091
    . "$ROOT/vpn.env.example"
  else
    set +a; die "нет $f: cp vpn.env.example vpn.env и заполните"
  fi
  set +a
  : "${SSH_PORT:=22}" "${FIRST_CLIENT:=user1}" "${TUNNEL_USER:=nodeapi}" "${HARDEN_SSH:=1}"
  : "${FOREIGN_COUNTRY_CODE:=}"
  : "${RU_SSH_PORT:=$SSH_PORT}" "${FOREIGN_SSH_PORT:=$SSH_PORT}"
  : "${FP_RU_REALITY:=chrome}" "${FP_RU_XHTTP:=firefox}" "${PANEL_SUBNET:=172.22.0.0/16}" "${PANEL_GATEWAY:=172.22.0.1}"
  : "${SITE_BRAND_FOREIGN:=Тихая Гавань}" "${SKIP_DNS_CHECK:=0}" "${BACKUP_AGE_PUBKEY:=}" "${SITE_DIR:=}"
  export FOREIGN_COUNTRY_CODE SSH_PORT RU_SSH_PORT FOREIGN_SSH_PORT FIRST_CLIENT TUNNEL_USER HARDEN_SSH FP_RU_REALITY FP_RU_XHTTP PANEL_SUBNET PANEL_GATEWAY SITE_BRAND_FOREIGN SKIP_DNS_CHECK BACKUP_AGE_PUBKEY SITE_DIR
}

require_vars() { # require_vars VAR...
  local v missing=()
  for v in "$@"; do [ -n "${!v:-}" ] || missing+=("$v"); done
  [ ${#missing[@]} -eq 0 ] || die "в vpn.env не заданы: ${missing[*]}"
}

validate_config() {
  require_vars DOMAIN RU_HOST FOREIGN_HOST SUB_HOST RU_IP FOREIGN_IP ACME_EMAIL PANEL_ADMIN_USER
  [[ -z "$FOREIGN_COUNTRY_CODE" || "$FOREIGN_COUNTRY_CODE" =~ ^[A-Z]{2}$ ]] || die "FOREIGN_COUNTRY_CODE должен содержать две заглавные латинские буквы"
  local ip
  for ip in "$RU_IP" "$FOREIGN_IP"; do
    [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "некорректный IPv4: $ip"
  done
  [ "$RU_IP" != "$FOREIGN_IP" ] || die "RU_IP и FOREIGN_IP совпадают: нужны два разных сервера"
  [[ $DOMAIN =~ ^[a-z0-9.-]+\.[a-z0-9-]+$ ]] || die "DOMAIN должен быть в нижнем регистре (punycode для IDN): $DOMAIN"
  case "$DOMAIN$RU_HOST$FOREIGN_HOST$SUB_HOST$ACME_EMAIL" in *example.com*) [ "$DRY_RUN" = 1 ] || die "в vpn.env остались значения-заглушки example.com" ;; esac
  local sp; for sp in "$SSH_PORT" "$RU_SSH_PORT" "$FOREIGN_SSH_PORT"; do
    [[ $sp =~ ^[0-9]+$ ]] && [ "$sp" -ge 1 ] && [ "$sp" -le 65535 ] || die "SSH_PORT/RU_SSH_PORT/FOREIGN_SSH_PORT должны быть числом 1-65535"
  done
  [[ $TUNNEL_USER =~ ^[a-z_][a-z0-9_-]*$ ]] || die "TUNNEL_USER: недопустимое имя"
}

# ---------- секреты: state/secrets.env, chmod 600, формат KEY='value' ----------
state_init() { mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"; [ -f "$SECRETS_FILE" ] || { umask 077; : > "$SECRETS_FILE"; }; chmod 600 "$SECRETS_FILE"; }
secret_get() { ( set +u; . "$SECRETS_FILE" 2>/dev/null; printf '%s' "${!1:-}" ); }
secret_has() { [ -n "$(secret_get "$1")" ]; }
secret_set() { # secret_set KEY VALUE
  local k=$1 v=$2 tmp
  [[ $v != *"'"* && $v != *$'\n'* ]] || die "значение секрета $k содержит недопустимый символ"
  tmp=$(mktemp "$STATE_DIR/.s.XXXXXX")
  { grep -v "^${k}=" "$SECRETS_FILE" 2>/dev/null || true; printf "%s='%s'\n" "$k" "$v"; } > "$tmp"
  chmod 600 "$tmp"; mv "$tmp" "$SECRETS_FILE"
}
secret_load() { set -a; set +u; . "$SECRETS_FILE"; set -u; set +a; }
ensure_secret() { # ensure_secret KEY команда-генератор...   (генерирует, только если ещё нет)
  local k=$1; shift
  secret_has "$k" && return 0
  secret_set "$k" "$("$@")"
  log "сгенерирован секрет $k"
}

rand_hex()   { openssl rand -hex "$1"; }
rand_alnum() { python3 -c 'import secrets,string,sys;a=string.ascii_letters+string.digits+sys.argv[2];print("".join(secrets.choice(a) for _ in range(int(sys.argv[1]))))' "$1" "${2:-}"; }
rand_pass()  { # 32 символа, гарантированно: строчные, прописные, цифры (политика пароля панели)
  python3 -c '
import secrets,string
a=string.ascii_letters+string.digits
while True:
    p="".join(secrets.choice(a) for _ in range(32))
    if any(c.islower() for c in p) and any(c.isupper() for c in p) and any(c.isdigit() for c in p): print(p); break'
}

# ---------- шаблоны ----------
# render SRC DST MODE VAR...: envsubst только по перечисленным переменным (остальные ${...} остаются для docker compose)
render() {
  local src=$1 dst=$2 mode=$3; shift 3
  local vars='' v
  for v in "$@"; do vars+="\${$v} "; done
  mkdir -p "$(dirname "$dst")"
  local tmp; tmp=$(mktemp "$dst.XXXXXX"); chmod "$mode" "$tmp"
  envsubst "$vars" < "$src" > "$tmp"
  if [ -f "$dst" ] && cmp -s "$tmp" "$dst"; then rm -f "$tmp"; else mv "$tmp" "$dst"; fi
  chmod "$mode" "$dst"
}
VERSION_VARS=(RW_NODE_VERSION CADDY_VERSION RW_PANEL_VERSION RW_POSTGRES_VERSION RW_VALKEY_VERSION RW_SUBPAGE_VERSION)

# ---------- проверки ----------
resolve4() { python3 -c 'import socket,sys
try: print("\n".join(sorted(set(socket.gethostbyname_ex(sys.argv[1])[2]))))
except OSError: pass' "$1"; }
check_dns() { # check_dns HOST EXPECTED_IP
  local got; got=$(resolve4 "$1")
  if printf '%s\n' "$got" | grep -qx "$2"; then log "DNS ok: $1 -> $2"; return 0; fi
  if [ "$SKIP_DNS_CHECK" = 1 ]; then warn "DNS: $1 -> '${got:-нет записи}', ожидался $2 (SKIP_DNS_CHECK=1)"; return 0; fi
  die "DNS: $1 -> '${got:-нет записи}', ожидался $2. Создайте A-запись и подождите обновления (или SKIP_DNS_CHECK=1)"
}
port_busy() { ss -ltnH "sport = :$1" 2>/dev/null | grep -q .; }

check_os() {
  [ -r /etc/os-release ] || die "нет /etc/os-release"
  # shellcheck disable=SC1091
  local id version; id=$(. /etc/os-release; echo "${ID:-}"); version=$(. /etc/os-release; echo "${VERSION_ID:-0}")
  case "$id" in
    debian) [ "$(printf '%s\n12\n' "$version" | sort -V | head -1)" = 12 ] || die "нужен Debian 12+ (у вас $version)" ;;
    ubuntu) [ "$(printf '%s\n22.04\n' "$version" | sort -V | head -1)" = 22.04 ] || die "нужен Ubuntu 22.04+ (у вас $version)" ;;
    *) die "поддерживаются Debian 12+ и Ubuntu 22.04+ (у вас $id $version)" ;;
  esac
  log "ОС: $id $version"
}

wait_for() { # wait_for SECONDS "описание" команда...
  local t=$1 d=$2 i; shift 2
  for ((i = 0; i < t; i += 3)); do "$@" >/dev/null 2>&1 && { log "готово: $d"; return 0; }; sleep 3; done
  return 1
}

compose() { # compose DIR args...
  local d=$1; shift
  ( cd "$d" && docker compose "$@" )
}
