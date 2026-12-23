#!/usr/bin/env bash
# Режим 1: установка обоих серверов с вашего ПК по SSH. Логику не дублирует: копирует репозиторий на серверы
# и вызывает на них те же шаги install.sh, автоматически передавая RU_BOOTSTRAP / FOREIGN_FINALIZE.
#
#   ./deploy.sh [all|preflight|base|foreign-panel|ru|tunnel|panel-config|verify] [--dry-run]
#
#   all           всё по порядку (по умолчанию)
#   preflight     проверки: ssh, DNS, ОС, порты на обоих серверах
#   base          пакеты, docker, ufw, ssh-укрепление на обоих серверах
#   foreign-panel      FOREIGN: секреты, selfsteal, панель, первый админ, токены, нода FOREIGN  (install.sh --role foreign, шаг 1)
#   ru            RU: нода, selfsteal, страница подписки, geo                     (install.sh --role ru, шаг 2)
#   tunnel        FOREIGN: SSH-туннель к API RU-ноды (ADR-008)                         (install.sh --role foreign --finalize, шаг 3)
#   panel-config  FOREIGN: профили, squads, ноды, шаблон ru-auto, хосты, правило Happ, Happ-routing, первый клиент
#   verify        проверки на обоих серверах и снаружи
# Идемпотентно: любую фазу можно перезапускать. Требуется vpn.env (RU_SSH, FOREIGN_SSH: root или sudo без пароля;
# порты sshd: SSH_PORT или раздельно RU_SSH_PORT / FOREIGN_SSH_PORT).
# shellcheck disable=SC2034,SC2029,SC2015
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export ROOT
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"

PHASE=all
for a in "$@"; do
  case "$a" in
    --dry-run) DRY_RUN=1 ;;
    all|preflight|base|foreign-panel|ru|tunnel|panel-config|verify) PHASE=$a ;;
    -h|--help) sed -n '2,16p' "$0" >&2; exit 0 ;;
    *) die "неизвестный аргумент: $a (см. ./deploy.sh --help)" ;;
  esac
done
export DRY_RUN
CURRENT_PHASE=$PHASE
RERUN_HINT="./deploy.sh $PHASE"
trap 'on_err $LINENO' ERR

load_env
REMOTE_DIR=/opt/vpn-installer

if [ "$DRY_RUN" = 1 ]; then
  echo "План deploy.sh (--dry-run, ничего не выполняется; ssh не используется): фаза=$PHASE" >&2
  cat >&2 <<'EOF'
Соответствие фаз deploy.sh шагам install.sh на серверах:
  preflight     локально: ssh-доступ, DNS; на RU и FOREIGN: install.sh --phase preflight
  base          на RU и FOREIGN: install.sh --phase base
  foreign-panel      на FOREIGN: install.sh --role foreign --from secrets  -> RU_BOOTSTRAP
  ru            на RU: install.sh --role ru --bootstrap - --from ru-user  (RU_BOOTSTRAP передаётся через stdin ssh, не в argv)  -> FOREIGN_FINALIZE
  tunnel        на FOREIGN: install.sh --role foreign --finalize - --phase tunnel  (FOREIGN_FINALIZE через stdin ssh)
  panel-config  на FOREIGN: install.sh --role foreign --final --phase panel-config
  verify        на FOREIGN: install.sh --final --phase verify (+ link); на RU: scripts/verify.sh ru; локально: scripts/verify.sh external
Фазы install.sh по шагам:
EOF
  for r in foreign ru; do "$ROOT/install.sh" --role "$r" --dry-run; done
  "$ROOT/install.sh" --role foreign --final --dry-run
  exit 0
fi

require_vars RU_SSH FOREIGN_SSH
validate_config
command -v ssh >/dev/null && command -v tar >/dev/null || die "нужны ssh и tar"

# ---------- ssh ----------
# StrictHostKeyChecking=accept-new: первое подключение к серверу принимает его host key без вопроса (TOFU);
# сверьте отпечаток с консолью хостера заранее (docs/server-setup.md, раздел 4).
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ConnectTimeout=15)
rssh() { # rssh TARGET команда...  (порт: RU_SSH_PORT для RU_SSH, FOREIGN_SSH_PORT для FOREIGN_SSH)
  local t=$1 port=$FOREIGN_SSH_PORT; shift
  [ "$t" != "$RU_SSH" ] || port=$RU_SSH_PORT
  ssh "${SSH_OPTS[@]}" -p "$port" "$t" "$@"
}
declare -A SUDO
detect_sudo() { # detect_sudo TARGET
  local t=$1 uid
  uid=$(rssh "$t" id -u 2>/dev/null) || die "нет ssh-доступа к $t (проверьте ключ, RU_SSH/FOREIGN_SSH, SSH_PORT)"
  if [ "$uid" = 0 ]; then SUDO[$t]=''; else
    rssh "$t" 'sudo -n true' 2>/dev/null || die "на $t нужен sudo без пароля (NOPASSWD) или вход под root"
    SUDO[$t]='sudo -n'
  fi
}
# Исходный vpn.env может содержать локальные пути, SSH-алиасы и комментарии.
# На сервер уходит отдельный файл только с параметрами установщика.
deployment_archive() (
  umask 077
  local tmp key
  tmp=$(mktemp -d)
  trap 'rm -f "$tmp/vpn.env"; rmdir "$tmp"' EXIT
  for key in DOMAIN RU_HOST FOREIGN_HOST SUB_HOST RU_IP FOREIGN_IP FOREIGN_COUNTRY_CODE ACME_EMAIL PANEL_ADMIN_USER \
             FIRST_CLIENT SSH_PORT RU_SSH_PORT FOREIGN_SSH_PORT TUNNEL_USER HARDEN_SSH \
             FP_RU_REALITY FP_RU_XHTTP PANEL_SUBNET PANEL_GATEWAY SITE_DIR SITE_BRAND_FOREIGN \
             BACKUP_AGE_PUBKEY SKIP_DNS_CHECK; do
    printf '%s=%q\n' "$key" "${!key}"
  done > "$tmp/vpn.env"
  cd "$ROOT"
  local files=(install.sh config/versions.env lib/common.sh lib/panel.py scripts/*.sh scripts/*.py
               templates/*/*.tpl templates/proxy/Caddyfile templates/tunnel/Dockerfile
               templates/systemd/*.service templates/systemd/*.timer site)
  if [[ -n "$SITE_DIR" && "$SITE_DIR" != /* && "$SITE_DIR" != site && "$SITE_DIR" != ./site ]]; then
    [[ "$SITE_DIR" =~ ^(\./)?[a-zA-Z0-9_][a-zA-Z0-9_./-]*$ && "$SITE_DIR" != *..* && -d "$SITE_DIR" ]] \
      || die "SITE_DIR должен указывать на каталог сайта в проекте или абсолютный путь на сервере"
    files+=("./$SITE_DIR")
  fi
  COPYFILE_DISABLE=1 tar --exclude=.git --exclude=.DS_Store --exclude=state --exclude=secrets --exclude=private \
    --exclude='.env*' --exclude='*.env.*' --exclude='*.key' --exclude='*.pem' \
    -czf - "${files[@]}" -C "$tmp" vpn.env
)
sync_repo() { # sync_repo TARGET
  local t=$1 s=${SUDO[$1]}
  log "копирую установщик на $t:$REMOTE_DIR"
  deployment_archive | rssh "$t" "$s mkdir -p $REMOTE_DIR && $s chmod 700 $REMOTE_DIR && $s tar -xzf - -C $REMOTE_DIR"
}
RU_T=$RU_SSH; FOREIGN_T=$FOREIGN_SSH
inst() { # inst foreign|ru args...
  local role=$1 t a q=''; shift
  if [ "$role" = ru ]; then t=$RU_T; else t=$FOREIGN_T; fi
  for a in "$@"; do q+=" $(printf '%q' "$a")"; done
  rssh "$t" "cd $REMOTE_DIR && ${SUDO[$t]} ./install.sh --role $role$q" </dev/null
}
# inst_secret foreign|ru СЕКРЕТ ФЛАГ args...: секрет (RU_BOOTSTRAP / FOREIGN_FINALIZE) уходит в stdin ssh, а не в argv:
# так он не попадает в ps, журнал sudo и историю shell серверов. ФЛАГ - --bootstrap или --finalize.
inst_secret() {
  local role=$1 secret=$2 flag=$3 t a q=''; shift 3
  if [ "$role" = ru ]; then t=$RU_T; else t=$FOREIGN_T; fi
  for a in "$@"; do q+=" $(printf '%q' "$a")"; done
  printf '%s' "$secret" | rssh "$t" "cd $REMOTE_DIR && ${SUDO[$t]} ./install.sh --role $role $flag -$q"
}
kv() { grep -m1 "^$1=" <<<"$2" | cut -d= -f2- || true; } # значение KEY из вывода

prepare() {
  detect_sudo "$RU_T"; detect_sudo "$FOREIGN_T"
  sync_repo "$RU_T"; sync_repo "$FOREIGN_T"
}

# ---------- фазы ----------
d_preflight() {
  banner preflight "локальные проверки (ssh, DNS)"
  command -v python3 >/dev/null || die "локально нужен python3 (проверка DNS)"
  check_dns "$RU_HOST" "$RU_IP"; check_dns "$SUB_HOST" "$RU_IP"; check_dns "$FOREIGN_HOST" "$FOREIGN_IP"
  prepare
  log "preflight на RU";  inst ru --phase preflight >/dev/null
  log "preflight на FOREIGN";  inst foreign --phase preflight >/dev/null
}
d_base() {
  prepare
  log "base на RU"; inst ru --phase base >/dev/null
  rssh "$RU_T" true </dev/null || die "после base потерян ssh-доступ к RU (порт $RU_SSH_PORT закрыт ufw?). Зайдите через консоль хостера: ufw status; sshd -T | grep ^port; исправьте RU_SSH_PORT в vpn.env"
  log "base на FOREIGN"; inst foreign --phase base >/dev/null
  rssh "$FOREIGN_T" true </dev/null || die "после base потерян ssh-доступ к FOREIGN (порт $FOREIGN_SSH_PORT закрыт ufw?). Зайдите через консоль хостера: ufw status; sshd -T | grep ^port; исправьте FOREIGN_SSH_PORT в vpn.env"
  log "контрольные новые ssh-подключения к RU и FOREIGN после base: ok"
}
d_foreign_panel() {
  prepare
  local out; out=$(inst foreign --from secrets)
  [ -n "$(kv RU_BOOTSTRAP "$out")" ] || die "FOREIGN не вернул RU_BOOTSTRAP"
}
d_ru() {
  prepare
  local boot out
  boot=$(kv RU_BOOTSTRAP "$(inst foreign --phase emit-bootstrap)")
  [ -n "$boot" ] || die "не удалось получить RU_BOOTSTRAP с FOREIGN (сначала: ./deploy.sh foreign-panel)"
  out=$(inst_secret ru "$boot" --bootstrap --from ru-user)
  [ -n "$(kv FOREIGN_FINALIZE "$out")" ] || die "RU не вернул FOREIGN_FINALIZE"
}
get_finalize() {
  local fin; fin=$(kv FOREIGN_FINALIZE "$(inst ru --phase emit-finalize)")
  [ -n "$fin" ] || die "не удалось получить FOREIGN_FINALIZE с RU (сначала: ./deploy.sh ru)"
  printf '%s' "$fin"
}
d_tunnel() {
  prepare
  inst_secret foreign "$(get_finalize)" --finalize --phase tunnel >/dev/null
}
pull_secrets() (
  umask 077
  mkdir -p "$ROOT/state"; chmod 700 "$ROOT/state"
  local tmp
  tmp=$(mktemp "$ROOT/state/.secrets.XXXXXX")
  trap 'rm -f "$tmp"' EXIT
  if ! rssh "$FOREIGN_T" "${SUDO[$FOREIGN_T]} cat $REMOTE_DIR/state/secrets.env" > "$tmp" ||
     ! grep -q '^RW_TOKEN=.' "$tmp" || ! grep -q '^FOREIGN_REALITY_PRIV=.' "$tmp"; then
    die "не удалось получить секреты FOREIGN, локальная копия сохранена без изменений"
  fi
  mv -f "$tmp" "$ROOT/state/secrets.env"
  log "копия секретов (включая пароль админа панели) сохранена локально: state/secrets.env"
)
d_panel_config() {
  prepare
  inst foreign --final --phase panel-config >/dev/null
}
d_verify() {
  prepare
  local out
  out=$(inst foreign --final --from verify) || true
  log "проверки на RU"; rssh "$RU_T" "cd $REMOTE_DIR && ${SUDO[$RU_T]} ./scripts/verify.sh ru" || warn "на RU есть проваленные проверки"
  pull_secrets
  print_summary "$out"
}
print_summary() {
  local link; link=$(kv SUBSCRIPTION_LINK "$1")
  [ -n "$link" ] || link=$(grep -m1 "^FIRST_CLIENT_LINK=" "$ROOT/state/secrets.env" | sed "s/^[^=]*='\(.*\)'$/\1/")
  cat >&2 <<EOF

==================================================================
Установка завершена.
EOF
  printf 'SUBSCRIPTION_LINK=%s\n' "$link"
  cat >&2 <<EOF
Панель (только через туннель):
  ssh -L 3080:127.0.0.1:3080 $FOREIGN_SSH      затем http://localhost:3080
  логин: $PANEL_ADMIN_USER; пароль: PANEL_ADMIN_PASSWORD в state/secrets.env
Секреты: state/secrets.env (chmod 600) - храните в менеджере паролей, в git не коммитить.
==================================================================
EOF
}

case "$PHASE" in
  preflight)    d_preflight ;;
  base)         d_base ;;
  foreign-panel)     d_foreign_panel ;;
  ru)           d_ru ;;
  tunnel)       d_tunnel ;;
  panel-config) d_panel_config ;;
  verify)       d_verify ;;
  all)
    d_preflight
    d_base
    d_foreign_panel
    d_ru
    d_tunnel
    d_panel_config
    d_verify
    ;;
esac
log "фаза '$PHASE' выполнена"
