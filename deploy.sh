#!/usr/bin/env bash
# Режим 1: установка обоих серверов с вашего ПК по SSH. Логику не дублирует: копирует репозиторий на серверы
# и вызывает на них те же шаги install.sh, автоматически передавая RU_BOOTSTRAP / NL_FINALIZE.
#
#   ./deploy.sh [all|preflight|base|nl-panel|ru|tunnel|panel-config|verify] [--dry-run]
#
#   all           всё по порядку (по умолчанию)
#   preflight     проверки: ssh, DNS, ОС, порты на обоих серверах
#   base          пакеты, docker, ufw, ssh-укрепление на обоих серверах
#   nl-panel      NL: секреты, selfsteal, панель, первый админ, токены, нода NL  (install.sh --role nl, шаг 1)
#   ru            RU: нода, selfsteal, страница подписки, geo                     (install.sh --role ru, шаг 2)
#   tunnel        NL: SSH-туннель к API RU-ноды (ADR-008)                         (install.sh --role nl --finalize, шаг 3)
#   panel-config  NL: профили, squads, ноды, шаблон ru-auto, хосты, правило Happ, Happ-routing, первый клиент
#   verify        проверки на обоих серверах и снаружи
# Идемпотентно: любую фазу можно перезапускать. Требуется vpn.env (RU_SSH, NL_SSH: root или sudo без пароля;
# порты sshd: SSH_PORT или раздельно RU_SSH_PORT / NL_SSH_PORT).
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
    all|preflight|base|nl-panel|ru|tunnel|panel-config|verify) PHASE=$a ;;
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
  preflight     локально: ssh-доступ, DNS; на RU и NL: install.sh --phase preflight
  base          на RU и NL: install.sh --phase base
  nl-panel      на NL: install.sh --role nl --from secrets  -> RU_BOOTSTRAP
  ru            на RU: install.sh --role ru --bootstrap - --from ru-user  (RU_BOOTSTRAP передаётся через stdin ssh, не в argv)  -> NL_FINALIZE
  tunnel        на NL: install.sh --role nl --finalize - --phase tunnel  (NL_FINALIZE через stdin ssh)
  panel-config  на NL: install.sh --role nl --final --phase panel-config
  verify        на NL: install.sh --final --phase verify (+ link); на RU: scripts/verify.sh ru; локально: scripts/verify.sh external
Фазы install.sh по шагам:
EOF
  for r in nl ru; do "$ROOT/install.sh" --role "$r" --dry-run; done
  "$ROOT/install.sh" --role nl --final --dry-run
  exit 0
fi

require_vars RU_SSH NL_SSH
validate_config
command -v ssh >/dev/null && command -v tar >/dev/null || die "нужны ssh и tar"

# ---------- ssh ----------
# StrictHostKeyChecking=accept-new: первое подключение к серверу принимает его host key без вопроса (TOFU);
# сверьте отпечаток с консолью хостера заранее (docs/server-setup.md, раздел 4).
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ConnectTimeout=15)
rssh() { # rssh TARGET команда...  (порт: RU_SSH_PORT для RU_SSH, NL_SSH_PORT для NL_SSH)
  local t=$1 port=$NL_SSH_PORT; shift
  [ "$t" != "$RU_SSH" ] || port=$RU_SSH_PORT
  ssh "${SSH_OPTS[@]}" -p "$port" "$t" "$@"
}
declare -A SUDO
detect_sudo() { # detect_sudo TARGET
  local t=$1 uid
  uid=$(rssh "$t" id -u 2>/dev/null) || die "нет ssh-доступа к $t (проверьте ключ, RU_SSH/NL_SSH, SSH_PORT)"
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
  for key in DOMAIN RU_HOST NL_HOST SUB_HOST RU_IP NL_IP ACME_EMAIL PANEL_ADMIN_USER \
             FIRST_CLIENT SSH_PORT RU_SSH_PORT NL_SSH_PORT TUNNEL_USER HARDEN_SSH \
             FP_RU_REALITY FP_RU_XHTTP PANEL_SUBNET PANEL_GATEWAY SITE_DIR SITE_BRAND_NL \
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
  COPYFILE_DISABLE=1 tar --exclude=.git --exclude=.DS_Store --exclude=state --exclude=secrets \
    --exclude='.env*' --exclude='*.env.*' --exclude='*.key' --exclude='*.pem' \
    -czf - "${files[@]}" -C "$tmp" vpn.env
)
sync_repo() { # sync_repo TARGET
  local t=$1 s=${SUDO[$1]}
  log "копирую установщик на $t:$REMOTE_DIR"
  deployment_archive | rssh "$t" "$s mkdir -p $REMOTE_DIR && $s chmod 700 $REMOTE_DIR && $s tar -xzf - -C $REMOTE_DIR"
}
RU_T=$RU_SSH; NL_T=$NL_SSH
inst() { # inst nl|ru args...
  local role=$1 t a q=''; shift
  if [ "$role" = ru ]; then t=$RU_T; else t=$NL_T; fi
  for a in "$@"; do q+=" $(printf '%q' "$a")"; done
  rssh "$t" "cd $REMOTE_DIR && ${SUDO[$t]} ./install.sh --role $role$q" </dev/null
}
# inst_secret nl|ru СЕКРЕТ ФЛАГ args...: секрет (RU_BOOTSTRAP / NL_FINALIZE) уходит в stdin ssh, а не в argv:
# так он не попадает в ps, журнал sudo и историю shell серверов. ФЛАГ - --bootstrap или --finalize.
inst_secret() {
  local role=$1 secret=$2 flag=$3 t a q=''; shift 3
  if [ "$role" = ru ]; then t=$RU_T; else t=$NL_T; fi
  for a in "$@"; do q+=" $(printf '%q' "$a")"; done
  printf '%s' "$secret" | rssh "$t" "cd $REMOTE_DIR && ${SUDO[$t]} ./install.sh --role $role $flag -$q"
}
kv() { grep -m1 "^$1=" <<<"$2" | cut -d= -f2- || true; } # значение KEY из вывода

prepare() {
  detect_sudo "$RU_T"; detect_sudo "$NL_T"
  sync_repo "$RU_T"; sync_repo "$NL_T"
}

# ---------- фазы ----------
d_preflight() {
  banner preflight "локальные проверки (ssh, DNS)"
  command -v python3 >/dev/null || die "локально нужен python3 (проверка DNS)"
  check_dns "$RU_HOST" "$RU_IP"; check_dns "$SUB_HOST" "$RU_IP"; check_dns "$NL_HOST" "$NL_IP"
  prepare
  log "preflight на RU";  inst ru --phase preflight >/dev/null
  log "preflight на NL";  inst nl --phase preflight >/dev/null
}
d_base() {
  prepare
  log "base на RU"; inst ru --phase base >/dev/null
  rssh "$RU_T" true </dev/null || die "после base потерян ssh-доступ к RU (порт $RU_SSH_PORT закрыт ufw?). Зайдите через консоль хостера: ufw status; sshd -T | grep ^port; исправьте RU_SSH_PORT в vpn.env"
  log "base на NL"; inst nl --phase base >/dev/null
  rssh "$NL_T" true </dev/null || die "после base потерян ssh-доступ к NL (порт $NL_SSH_PORT закрыт ufw?). Зайдите через консоль хостера: ufw status; sshd -T | grep ^port; исправьте NL_SSH_PORT в vpn.env"
  log "контрольные новые ssh-подключения к RU и NL после base: ok"
}
d_nl_panel() {
  prepare
  local out; out=$(inst nl --from secrets)
  [ -n "$(kv RU_BOOTSTRAP "$out")" ] || die "NL не вернул RU_BOOTSTRAP"
}
d_ru() {
  prepare
  local boot out
  boot=$(kv RU_BOOTSTRAP "$(inst nl --phase emit-bootstrap)")
  [ -n "$boot" ] || die "не удалось получить RU_BOOTSTRAP с NL (сначала: ./deploy.sh nl-panel)"
  out=$(inst_secret ru "$boot" --bootstrap --from ru-user)
  [ -n "$(kv NL_FINALIZE "$out")" ] || die "RU не вернул NL_FINALIZE"
}
get_finalize() {
  local fin; fin=$(kv NL_FINALIZE "$(inst ru --phase emit-finalize)")
  [ -n "$fin" ] || die "не удалось получить NL_FINALIZE с RU (сначала: ./deploy.sh ru)"
  printf '%s' "$fin"
}
d_tunnel() {
  prepare
  inst_secret nl "$(get_finalize)" --finalize --phase tunnel >/dev/null
}
pull_secrets() {
  mkdir -p "$ROOT/state"; chmod 700 "$ROOT/state"
  ( umask 077; rssh "$NL_T" "${SUDO[$NL_T]} cat $REMOTE_DIR/state/secrets.env" > "$ROOT/state/secrets.env" )
  chmod 600 "$ROOT/state/secrets.env"
  log "копия секретов (включая пароль админа панели) сохранена локально: state/secrets.env"
}
d_panel_config() {
  prepare
  inst nl --final --phase panel-config >/dev/null
}
d_verify() {
  prepare
  local out
  out=$(inst nl --final --from verify) || true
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
  ssh -L 3080:127.0.0.1:3080 $NL_SSH      затем http://localhost:3080
  логин: $PANEL_ADMIN_USER; пароль: PANEL_ADMIN_PASSWORD в state/secrets.env
Секреты: state/secrets.env (chmod 600) - храните в менеджере паролей, в git не коммитить.
==================================================================
EOF
}

case "$PHASE" in
  preflight)    d_preflight ;;
  base)         d_base ;;
  nl-panel)     d_nl_panel ;;
  ru)           d_ru ;;
  tunnel)       d_tunnel ;;
  panel-config) d_panel_config ;;
  verify)       d_verify ;;
  all)
    d_preflight
    d_base
    d_nl_panel
    d_ru
    d_tunnel
    d_panel_config
    d_verify
    ;;
esac
log "фаза '$PHASE' выполнена"
