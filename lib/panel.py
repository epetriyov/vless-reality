#!/usr/bin/env python3
"""Настройка панели Remnawave через API (только stdlib). Вызывается из install.sh.

Команды:
  bootstrap   первый админ (register, при неудаче login), ключ нод, два API-токена
  configure   профили foreign-exit / ru-bridge, squads, служебные пользователи, ноды, шаблон ru-auto, хосты,
              subscription-settings + Happ-routing, первый клиент
  status      состояние нод (код 1, если не все connected)
  add-user N  создать клиента N в squad ru-users, напечатать ссылку подписки
  routing     только пересобрать и применить Happ-профиль маршрутизации (и правило ответа Happ -> XRAY_JSON)

Конвенции:
  stdout - только строки KEY=VALUE (их сохраняет install.sh в state/secrets.env); секреты в лог не печатаются.
  stderr - человекочитаемый лог. Код выхода 10 - нужна ручная регистрация администратора.
Все шаги идемпотентны: объекты ищутся по имени/тегу/username и обновляются.
Параметры берутся из окружения (vpn.env + state/secrets.env, их экспортирует install.sh).
Формы тел запросов восстановлены по скриптам проекта и спецификации; сомнительные места помечены VERIFY.
Эталон - /opt/app/openapi.json внутри контейнера remnawave.
"""
import base64
import copy
import json
import os
import string
import subprocess
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ.get("PANEL_URL", "http://127.0.0.1:3080").rstrip("/")
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FAR_FUTURE = "2099-01-01T00:00:00.000Z"
HAPP_PREFIX = "happ://routing/onadd/"


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def emit(key, value):
    print("%s=%s" % (key, value), flush=True)


def env(name, default=None):
    v = os.environ.get(name) or default
    if v is None:
        sys.exit("ОШИБКА: не задана переменная окружения %s" % name)
    return v


class ApiError(Exception):
    def __init__(self, status, body, method, path):
        super().__init__("%s %s -> HTTP %s: %s" % (method, path, status, body[:300]))
        self.status, self.body = status, body


def api(method, path, body=None, token=None, tries=6):
    """Вызов API через remnawave-proxy (он ставит X-Forwarded-Proto: https). Возвращает содержимое поля response."""
    headers = {"Content-Type": "application/json", "X-Forwarded-Proto": "https", "X-Forwarded-For": "127.0.0.1"}
    if token:
        headers["Authorization"] = "Bearer " + token
    data = json.dumps(body).encode() if body is not None else None
    last = None
    for i in range(tries):
        req = urllib.request.Request(BASE + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read().decode() or "{}"
                j = json.loads(raw)
                return j.get("response", j) if isinstance(j, dict) else j
        except urllib.error.HTTPError as e:
            raw = e.read().decode(errors="replace")
            if e.code in (502, 503, 504) and i < tries - 1:
                time.sleep(3)
                continue
            raise ApiError(e.code, raw, method, path)
        except (urllib.error.URLError, ConnectionError, TimeoutError) as e:
            last = e
            time.sleep(3)
    sys.exit("ОШИБКА: панель недоступна на %s: %s" % (BASE, last))


def as_list(resp, *keys):
    if isinstance(resp, list):
        return resp
    for k in keys:
        if isinstance(resp, dict) and isinstance(resp.get(k), list):
            return resp[k]
    return []


def send_degrading(method, path, body, token, optional):
    """Отправить тело; при 400 (панель не знает поля, VERIFY по openapi) повторить без необязательных полей."""
    try:
        return api(method, path, body, token)
    except ApiError as e:
        if e.status != 400 or not optional:
            raise
        slim = {k: v for k, v in body.items() if k not in optional}
        log("  предупреждение: %s %s отклонён (400), повтор без полей %s" % (method, path, sorted(optional)))
        return api(method, path, slim, token)


# ----------------------------------------------------------------------------------------------
# bootstrap
# ----------------------------------------------------------------------------------------------
def admin_jwt():
    user, pw = env("PANEL_ADMIN_USER"), env("PANEL_ADMIN_PASSWORD")
    creds = {"username": user, "password": pw}
    try:
        return api("POST", "/api/auth/login", creds)["accessToken"]
    except ApiError as e:
        log("  вход не удался (HTTP %s), пробую зарегистрировать администратора" % e.status)
    try:
        # VERIFY: тело и ограничения пароля POST /api/auth/register (в проекте админ создавался через UI)
        return api("POST", "/api/auth/register", creds)["accessToken"]
    except ApiError as e:
        log("  register недоступен: HTTP %s" % e.status)
        sys.exit(10)


def cmd_bootstrap():
    have = {k: os.environ.get(k, "") for k in ("NODE_SECRET_KEY", "RW_TOKEN", "RW_SUBPAGE_TOKEN")}
    if all(have.values()):
        log("bootstrap: ключ нод и токены уже есть, пропускаю")
        return
    jwt = admin_jwt()
    log("bootstrap: администратор авторизован")
    if not have["NODE_SECRET_KEY"]:
        emit("NODE_SECRET_KEY", api("GET", "/api/keygen", token=jwt)["pubKey"])  # VERIFY: поле pubKey
        log("bootstrap: ключ нод получен")
    for key, name in (("RW_TOKEN", "installer"), ("RW_SUBPAGE_TOKEN", "subscription-page")):
        if have[key]:
            continue
        try:
            # VERIFY: форма тела POST /api/tokens; токен показывается один раз - сразу уходит в stdout -> secrets.env
            r = api("POST", "/api/tokens", {"tokenName": name, "tokenDescription": "created by installer"}, jwt)
        except ApiError as e:
            sys.exit("ОШИБКА: токен '%s' не создан (%s). Если он уже существует в панели - удалите его в UI "
                     "(Settings -> API tokens) и перезапустите фазу panel-bootstrap." % (name, e))
        emit(key, r["token"])
        log("bootstrap: токен '%s' создан" % name)


# ----------------------------------------------------------------------------------------------
# configure
# ----------------------------------------------------------------------------------------------
def load_profile(name, ctx):
    with open(os.path.join(ROOT, "templates", "profiles", name + ".json.tpl")) as f:
        return json.loads(string.Template(f.read()).substitute(ctx))


def find_by(items, key, value):
    return next((x for x in items if x.get(key) == value), None)


def profiles(tok):
    return as_list(api("GET", "/api/config-profiles", token=tok), "configProfiles")


def upsert_profile(tok, name, config):
    cur = find_by(profiles(tok), "name", name)
    if cur:
        api("PATCH", "/api/config-profiles", {"uuid": cur["uuid"], "config": config}, tok)
        log("  профиль %s обновлён" % name)
    else:
        api("POST", "/api/config-profiles", {"name": name, "config": config}, tok)
        log("  профиль %s создан" % name)
    prof = find_by(profiles(tok), "name", name)
    return prof["uuid"], {i["tag"]: i["uuid"] for i in prof.get("inbounds", [])}


def upsert_squad(tok, name, inbounds):
    cur = find_by(as_list(api("GET", "/api/internal-squads", token=tok), "internalSquads"), "name", name)
    if cur:
        api("PATCH", "/api/internal-squads", {"uuid": cur["uuid"], "inbounds": inbounds}, tok)  # VERIFY: PATCH squad
        return cur["uuid"]
    r = api("POST", "/api/internal-squads", {"name": name, "inbounds": inbounds}, tok)
    return r["uuid"]


def get_user(tok, username):
    try:
        return api("GET", "/api/users/by-username/" + username, token=tok)
    except ApiError as e:
        if e.status == 404:
            return None
        raise


def ensure_user(tok, username, squad_uuid, description=None):
    u = get_user(tok, username)
    if u:
        return u
    body = {"username": username, "expireAt": FAR_FUTURE, "activeInternalSquads": [squad_uuid]}
    if description:
        body["description"] = description
    u = api("POST", "/api/users", body, tok)
    log("  пользователь %s создан" % username)
    return u


def upsert_node(tok, name, host_alias, ip_fallback, port, prof_uuid, inbound_uuids, country):
    nodes = as_list(api("GET", "/api/nodes", token=tok))
    cur = find_by(nodes, "name", name)
    cfg = {"activeConfigProfileUuid": prof_uuid, "activeInbounds": inbound_uuids}
    # VERIFY: панель принимает hostname в address; иначе откат на IP шлюза
    # (для второй ноды - запись "172.22.1", равная 172.22.0.1 в формате inet_aton, т.к. address должен быть уникальным)
    for address in (host_alias, ip_fallback):
        try:
            if cur:
                api("PATCH", "/api/nodes", {"uuid": cur["uuid"], "address": address, "port": port, "configProfile": cfg}, tok)
                return cur["uuid"]
            body = {"name": name, "address": address, "port": port, "configProfile": cfg,
                    "isTrafficTrackingActive": False}
            if country:
                body["countryCode"] = country
            r = send_degrading("POST", "/api/nodes", body, tok, {"isTrafficTrackingActive", "countryCode"})
            log("  нода %s создана (address=%s)" % (name, address))
            return r["uuid"]
        except ApiError as e:
            if e.status != 400:
                raise
            log("  нода %s: address=%s отклонён, пробую запасной вариант" % (name, address))
    sys.exit("ОШИБКА: не удалось создать ноду %s" % name)


def upsert_host(tok, body, optional):
    hosts = as_list(api("GET", "/api/hosts", token=tok), "hosts")
    cur = find_by(hosts, "remark", body["remark"])
    if cur:
        r = send_degrading("PATCH", "/api/hosts", dict(body, uuid=cur["uuid"]), tok, optional)
        return cur["uuid"]
    r = send_degrading("POST", "/api/hosts", body, tok, optional)
    log("  хост '%s' создан" % body["remark"])
    return r["uuid"]


# ---- ADR-009 "RU auto": один профиль Happ (Reality+XHTTP+xmux, запасной XHTTP/TLS) ----
RX_REMARK, FB_REMARK, AUTO_REMARK = "RU RX", "RU XHTTP fb", "RU auto"
TEMPLATE_NAME = "ru-auto"
HAPP_RULE_NAME = "Happ (ADR-009)"
ALL_TYPES = ["XRAY_JSON", "XRAY_BASE64", "MIHOMO", "STASH", "CLASH", "SINGBOX"]
NOT_JSON = [t for t in ALL_TYPES if t != "XRAY_JSON"]
XMUX = {"maxConnections": 2, "cMaxReuseTimes": 0, "hMaxRequestTimes": "600-900",
        "hMaxReusableSecs": "1800-3000", "hKeepAlivePeriod": 35}
BALANCER = {"tag": "ru-auto", "selector": [RX_REMARK], "strategy": {"type": "leastPing"}, "fallbackTag": FB_REMARK}
OBSERVATORY = {"subjectSelector": [RX_REMARK],
               "pingConfig": {"destination": "https://www.gstatic.com/generate_204",
                              "connectivity": "http://www.gstatic.com/generate_204",
                              "interval": "3m", "sampling": 1, "timeout": "5s"}}
DOH_HOST = "common.dot.dns.yandex.net"
RU_TLDS = ["domain:ru", "domain:xn--p1ai", "domain:su"]
NON_RU_TLD = ["sberbank.com", "tbank-online.com", "tinkoff.com", "qiwi.com", "yandex.net", "yandex.com",
              "yastatic.net", "yandexcloud.net", "vk.com", "vk.me", "userapi.com", "vkuser.net", "mycdn.me",
              "pobeda.aero"]
YOUTUBE = ["googlevideo.com", "youtube.com", "ytimg.com", "ggpht.com", "youtu.be",
           "youtube-nocookie.com", "youtubei.googleapis.com"]
PRIVATE_IPS = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "100.64.0.0/10",
               "169.254.0.0/16", "fc00::/7", "fe80::/10"]


def ru_auto_rules(domain):
    """8 правил, побеждает первое совпавшее: свой домен в VPN (он может лежать в .ru), DoH Яндекса напрямую,
    приватные IP, RU-домены, bittorrent напрямую, YouTube в балансировщик, geoip:ru напрямую, остальное - в балансировщик."""
    bt = BALANCER["tag"]
    return [
        {"type": "field", "domain": ["domain:" + domain], "balancerTag": bt},
        {"type": "field", "domain": ["full:" + DOH_HOST], "outboundTag": "direct"},
        {"type": "field", "ip": list(PRIVATE_IPS), "outboundTag": "direct"},
        {"type": "field", "domain": RU_TLDS + ["domain:" + d for d in NON_RU_TLD], "outboundTag": "direct"},
        {"type": "field", "protocol": ["bittorrent"], "outboundTag": "direct"},
        # Российский IP кэша YouTube не должен отправлять видео в direct.
        {"type": "field", "domain": ["domain:" + d for d in YOUTUBE], "balancerTag": bt},
        {"type": "field", "ip": ["geoip:ru"], "outboundTag": "direct"},
        {"type": "field", "network": "tcp,udp", "balancerTag": bt},
    ]


def build_ru_auto_template(default_json, domain):
    """Шаблон XRAY_JSON ru-auto: inbounds из Default, outbounds direct/block, балансировщик по RU RX с запасным
    RU XHTTP fb, outbound-ы вставляет панель из скрытых хостов (remnawave.injectHosts)."""
    inbounds = copy.deepcopy(default_json.get("inbounds", []))
    for inbound in inbounds:
        # Используем SNI только для выбора маршрута, сохраняя исходный IP Telegram.
        if isinstance(inbound.get("sniffing"), dict):
            inbound["sniffing"]["routeOnly"] = True
    return {
        "inbounds": inbounds,
        "dns": {"hosts": {DOH_HOST: "77.88.8.8", "cloudflare-dns.com": "1.1.1.1"},
                "servers": ["1.1.1.1",  # Happ берёт первый сервер для туннеля
                            {"address": "https://%s/dns-query" % DOH_HOST, "domains": list(RU_TLDS), "skipFallback": True},
                            "1.0.0.1"],
                "queryStrategy": "UseIP"},
        "outbounds": [{"tag": "direct", "protocol": "freedom"}, {"tag": "block", "protocol": "blackhole"}],
        "routing": {"domainStrategy": "AsIs", "domainMatcher": "hybrid", "balancers": [copy.deepcopy(BALANCER)],
                    "rules": ru_auto_rules(domain)},
        "burstObservatory": copy.deepcopy(OBSERVATORY),
        "remnawave": {"injectHosts": [{"selector": {"type": "remarkRegex",
                                                    "pattern": "^(%s|%s)$" % (RX_REMARK, FB_REMARK)},
                                       "selectFrom": "HIDDEN", "useHostRemarkAsTag": True}]},
    }


def template_create_body():
    """Remnawave 3.4.5: POST /subscription-templates принимает ТОЛЬКО name/templateType, содержимое - PATCH."""
    return {"name": TEMPLATE_NAME, "templateType": "XRAY_JSON"}


def template_patch_body(uuid, default_json, domain):
    return {"uuid": uuid, "name": TEMPLATE_NAME, "templateType": "XRAY_JSON",
            "templateJson": build_ru_auto_template(default_json, domain)}


def _hidden_host(remark, address, inbound, fp, xmux, **kw):
    b = {"inbound": inbound, "remark": remark, "address": address, "port": 443, "sni": address, "host": None,
         "fingerprint": fp, "isDisabled": False, "isHidden": True, "xhttpExtraParams": {"xmux": xmux},
         "excludeFromSubscriptionTypes": list(NOT_JSON)}
    b.update(kw)
    return b


def rx_host_body(ru_host, path, profile_uuid, inbound_uuid, fp):
    """Скрытый источник основного outbound: xhttp stream-one + Reality через inbound ru-rx (Reality наследуется)."""
    return _hidden_host(RX_REMARK, ru_host, {"configProfileUuid": profile_uuid, "configProfileInboundUuid": inbound_uuid},
                        fp, dict(XMUX), path="/" + path, alpn=None, securityLayer="DEFAULT")


def fb_host_body(sub_host, path, profile_uuid, inbound_uuid, fp):
    """Скрытый источник запасного outbound: XHTTP/TLS на sub-хосте (Caddy). maxConnections 1: на старте до первой
    пробы трафик идёт через него, 1+2 соединения - не больше порога ТСПУ."""
    return _hidden_host(FB_REMARK, sub_host, {"configProfileUuid": profile_uuid, "configProfileInboundUuid": inbound_uuid},
                        fp, dict(XMUX, maxConnections=1), path="/" + path, alpn="h2", securityLayer="TLS")


def auto_host_body(ru_host, profile_uuid, reality_inbound_uuid, template_uuid):
    """Видимый хост RU auto: только XRAY_JSON (Happ) с шаблоном ru-auto."""
    return {"inbound": {"configProfileUuid": profile_uuid, "configProfileInboundUuid": reality_inbound_uuid},
            "remark": AUTO_REMARK, "address": ru_host, "port": 443, "sni": ru_host, "host": None,
            "isDisabled": False, "isHidden": False, "xrayJsonTemplateUuid": template_uuid,
            "excludeFromSubscriptionTypes": list(NOT_JSON)}


def host_order(uuids):
    """uuid по remark в порядке подписки: RU auto, RU Reality, RU XHTTP, затем скрытые источники."""
    names = ("RU auto", "RU Reality", "RU XHTTP", RX_REMARK, FB_REMARK)
    return [uuids[n] for n in names if n in uuids]


def happ_rule(sample_rule):
    """Правило ответа: user-agent содержит happ -> XRAY_JSON. Ключи условия берём у образца (реальная форма панели),
    ключи самого правила - белый список (responseModifications образца не копируем)."""
    cond = {k: None for k in (sample_rule or {}).get("conditions", [{}])[0]}
    cond.update({"headerName": "user-agent", "operator": "CONTAINS", "value": "happ", "caseSensitive": False})
    return {"name": HAPP_RULE_NAME, "description": "ADR-009: Happ получает Xray JSON (RU auto)", "enabled": True,
            "operator": "AND", "responseType": "XRAY_JSON", "conditions": [cond]}


def with_happ_rule(settings):
    """Копия subscription-settings с правилом Happ строго перед безусловным XRAY_BASE64 (Fallback Base64).
    Идемпотентна: существующее правило заменяется на месте."""
    out = copy.deepcopy(settings)
    rules = out["responseRules"]["rules"]
    fb = next((i for i, r in enumerate(rules) if r.get("responseType") == "XRAY_BASE64" and not r.get("conditions")), None)
    if fb is None:
        raise ValueError("нет Fallback Base64 (XRAY_BASE64 без условий) в responseRules")
    sample = next((r for r in rules if r.get("conditions") and r.get("name") != HAPP_RULE_NAME), None)
    new = happ_rule(sample)
    cur = next((i for i, r in enumerate(rules) if r.get("name") == HAPP_RULE_NAME), None)
    if cur is not None:
        rules[cur] = new
    else:
        rules.insert(fb, new)
    return out


def template_marker_ok(tpl_json):
    """Признак применённого шаблона: remnawave, burstObservatory и наш balancer в routing.balancers."""
    if not isinstance(tpl_json, dict) or "remnawave" not in tpl_json or "burstObservatory" not in tpl_json:
        return False
    return any(b.get("tag") == BALANCER["tag"] for b in (tpl_json.get("routing") or {}).get("balancers") or [])


def happ_rule_in_place(settings):
    """True, если правило Happ стоит прямо перед безусловным XRAY_BASE64 (Fallback Base64)."""
    rules = (settings.get("responseRules") or {}).get("rules") or []
    fb = next((i for i, r in enumerate(rules) if r.get("responseType") == "XRAY_BASE64" and not r.get("conditions")), None)
    return fb is not None and fb > 0 and rules[fb - 1].get("name") == HAPP_RULE_NAME


def ensure_ru_auto_template(tok, domain):
    """Создать шаблон ru-auto (POST: имя+тип) и задать содержимое PATCH-ем; вернуть uuid. Идемпотентно."""
    tpls = as_list(api("GET", "/api/subscription-templates", token=tok), "templates", "subscriptionTemplates")
    default = next((t for t in tpls if t.get("name") == "Default" and t.get("templateType") == "XRAY_JSON"), None)
    if default is None:
        sys.exit("ОШИБКА: в панели нет шаблона Default (XRAY_JSON)")
    default_json = api("GET", "/api/subscription-templates/" + default["uuid"], token=tok)["templateJson"]
    cur = next((t for t in tpls if t.get("name") == TEMPLATE_NAME and t.get("templateType") == "XRAY_JSON"), None)
    if cur is None:
        uuid = api("POST", "/api/subscription-templates", template_create_body(), tok)["uuid"]
        log("  шаблон %s создан" % TEMPLATE_NAME)
    else:
        uuid = cur["uuid"]
    want = template_patch_body(uuid, default_json, domain)
    if api("GET", "/api/subscription-templates/" + uuid, token=tok).get("templateJson") != want["templateJson"]:
        api("PATCH", "/api/subscription-templates", want, tok)
        log("  шаблон %s: содержимое задано" % TEMPLATE_NAME)
    got = api("GET", "/api/subscription-templates/" + uuid, token=tok).get("templateJson") or {}
    if not template_marker_ok(got):
        sys.exit("ОШИБКА: панель не сохранила templateJson шаблона %s" % TEMPLATE_NAME)
    return uuid


# ---- Happ routing ("RU direct") ----
def ru_except_ours(label):
    """RE2 без lookahead: любой домен .ru, кроме <label>.ru: длина метки != len(label) ИЛИ отличие хотя бы в одной позиции."""
    n = len(label)
    alts = []
    if n > 1:
        alts.append("[^.]{1,%d}" % (n - 1))
    alts.append("[^.]{%d,}" % (n + 1))
    for i, ch in enumerate(label):
        ch = "\\-" if ch == "-" else ch
        left = "" if i == 0 else ("[^.]" if i == 1 else "[^.]{%d}" % i)
        rest = n - i - 1
        right = "" if rest == 0 else ("[^.]" if rest == 1 else "[^.]{%d}" % rest)
        alts.append("%s[^.%s]%s" % (left, ch, right))
    return "regexp:(?i)(^|\\.)(%s)\\.ru$" % "|".join(alts)


def happ_profile(domain, sub_host, geo_token):
    labels = domain.split(".")
    if domain.endswith(".ru") and len(labels) == 2:
        ru_rule = ru_except_ours(labels[0])
    else:
        ru_rule = "regexp:(?i)(^|\\.)[^.]+\\.ru$"  # свой домен не в .ru - исключение не нужно
    return {
        "Name": "RU direct",
        # VERIFY: GlobalProxy, RemoteDNS*, FakeDNS, Geositeurl, ProxyIp, BlockSites, BlockIp - предположение о базовом профиле Happ
        "GlobalProxy": "true",
        "RemoteDNSType": "DoH",
        "RemoteDNSDomain": "https://cloudflare-dns.com/dns-query",
        "RemoteDNSIP": "1.1.1.1",
        "DomesticDNSType": "DoH",
        "DomesticDNSDomain": "https://common.dot.dns.yandex.net/dns-query",
        "DomesticDNSIP": "77.88.8.8",
        "DomainStrategy": "AsIs",
        "FakeDNS": "false",
        "Geoipurl": "https://%s/%s/geoip.dat" % (sub_host, geo_token),
        "Geositeurl": "",
        "DnsHosts": {"common.dot.dns.yandex.net": "77.88.8.8", "cloudflare-dns.com": "1.1.1.1"},
        "DirectSites": [ru_rule, "domain:xn--p1ai", "domain:su",
                        "domain:sberbank.com", "domain:tbank-online.com", "domain:tinkoff.com", "domain:qiwi.com",
                        "domain:yandex.net", "domain:yandex.com", "domain:yastatic.net", "domain:yandexcloud.net",
                        "domain:vk.com", "domain:vk.me", "domain:userapi.com", "domain:vkuser.net", "domain:mycdn.me",
                        "domain:pobeda.aero"],
        "DirectIp": ["geoip:private", "geoip:ru", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8",
                     "100.64.0.0/10", "169.254.0.0/16", "fc00::/7", "fe80::/10"],
        "ProxySites": ["domain:" + domain],
        "ProxyIp": [], "BlockSites": [], "BlockIp": [],
        "LastUpdated": str(int(time.time())),
    }


def check_geoip(url, attempts=36):
    """200 + разбор GeoIPList (protobuf): должны быть коды RU и PRIVATE. Ждём выпуска сертификата (до ~3 минут)."""
    data, err = None, None
    for _ in range(attempts):
        try:
            data = urllib.request.urlopen(url, timeout=30).read()
            break
        except Exception as e:  # сертификат ещё не выдан / DNS не обновился
            err = e
            time.sleep(5)
    if data is None:
        raise AssertionError("geoip недоступен: %s" % err)
    codes, i = set(), 0

    def vi(i):
        r = sh = 0
        while True:
            c = data[i]
            i += 1
            r |= (c & 0x7F) << sh
            sh += 7
            if not c & 0x80:
                return r, i

    try:
        while i < len(data):
            tag, i = vi(i)
            ln, i = vi(i)
            if tag == 0x0A:
                j, end = i, i + ln
                while j < end:
                    t, j = vi(j)
                    if t & 7 == 2:
                        n, j = vi(j)
                        if t >> 3 == 1:
                            codes.add(data[j:j + n].decode().upper())
                            break
                        j += n
                    elif t & 7 == 0:
                        _, j = vi(j)
                    else:
                        raise ValueError("wire type %d" % (t & 7))
            i += ln
    except IndexError:
        raise AssertionError("geoip.dat повреждён")
    assert {"RU", "PRIVATE"} <= codes, "в geoip нет RU/PRIVATE: %s" % sorted(codes)
    return len(data)


def check_doh():
    q = "AAABAAABAAAAAAAAB2V4YW1wbGUDY29tAAABAAE"  # example.com A; через curl: DoH Яндекса требует h2
    out = subprocess.run(["curl", "-s", "-m", "15", "-o", "/dev/null", "-w", "%{http_code}", "-H",
                          "accept: application/dns-message",
                          "https://common.dot.dns.yandex.net/dns-query?dns=" + q],
                         capture_output=True, text=True).stdout
    assert out == "200", "DoH Яндекса не ответил: %s" % out


def apply_subscription_settings(tok, with_routing=True):
    cur = api("GET", "/api/subscription-settings", token=tok)
    hdr = dict(cur.get("customResponseHeaders") or {})
    skipped = False
    if with_routing:
        domain, sub, geo = env("DOMAIN"), env("SUB_HOST"), env("GEO_TOKEN")
        try:
            size = check_geoip("https://%s/%s/geoip.dat" % (sub, geo))
            check_doh()
            log("  проверки Happ-профиля: geoip %d байт (RU, PRIVATE), DoH ok" % size)
            prof = happ_profile(domain, sub, geo)
            hdr["routing"] = HAPP_PREFIX + base64.b64encode(json.dumps(prof, ensure_ascii=False).encode()).decode()
        except AssertionError as e:
            skipped = True
            log("  ПРЕДУПРЕЖДЕНИЕ: Happ-routing НЕ применён: %s. Перезапустите фазу panel-config позже "
                "(сертификат sub-хоста и тонкий geoip на RU должны быть готовы)." % e)
    body = {"uuid": cur["uuid"], "profileTitle": "VPN", "profileUpdateInterval": 12, "customResponseHeaders": hdr}
    # VERIFY: имена profileTitle/profileUpdateInterval; в скриптах проекта патчатся только uuid + customResponseHeaders
    send_degrading("PATCH", "/api/subscription-settings", body, tok, {"profileTitle", "profileUpdateInterval"})
    # ADR-009: Happ -> XRAY_JSON (RU auto) перед Fallback Base64; отдельным PATCH, чтобы отказ панели не ронял установку
    try:
        if not cur.get("responseRules"):
            raise ValueError("в subscription-settings нет responseRules")
        api("PATCH", "/api/subscription-settings",
            {"uuid": cur["uuid"], "responseRules": with_happ_rule(cur)["responseRules"]}, tok)
        if not happ_rule_in_place(api("GET", "/api/subscription-settings", token=tok)):
            raise ValueError("панель не сохранила правило")
    except (ValueError, ApiError) as e:
        log("  ПРЕДУПРЕЖДЕНИЕ: правило Happ -> XRAY_JSON не применено (%s): Happ получит base64 (два профиля)" % e)
        skipped = True
    return skipped


def wait_nodes(tok, timeout=180):
    end = time.time() + timeout
    while True:
        nodes = as_list(api("GET", "/api/nodes", token=tok))
        state = {n["name"]: bool(n.get("isConnected")) for n in nodes}
        if nodes and all(state.values()):
            log("  ноды connected: %s" % state)
            return True
        if time.time() > end:
            log("  ПРЕДУПРЕЖДЕНИЕ: ноды не connected за %d с: %s" % (timeout, state))
            for n in nodes:
                if not n.get("isConnected"):
                    log("    %s: %s" % (n["name"], n.get("lastStatusMessage")))
            return False
        time.sleep(5)


def subscription_url(user):
    return "https://%s/%s" % (env("SUB_HOST"), user["shortUuid"])


def cmd_configure():
    tok = env("RW_TOKEN")
    ctx = {k: env(k) for k in ("DOMAIN", "RU_HOST", "FOREIGN_HOST", "SUB_HOST", "RU_XHTTP_PATH", "FOREIGN_REALITY_PRIV",
                               "FOREIGN_REALITY_PUB", "FOREIGN_SHORT_ID", "RU_REALITY_PRIV", "RU_SHORT_ID")}
    gw = os.environ.get("PANEL_GATEWAY", "172.22.0.1")

    log("1/10 профиль foreign-exit (без правила PANEL-LOCAL: id пользователя subapi ещё неизвестен)")
    existing = get_user(tok, "subapi")  # при повторном запуске правило не снимается: канал sub-page не прерывается
    foreign = load_profile("foreign-exit", dict(ctx, SUBAPI_ID=str(existing["id"]) if existing else "0"))
    if not existing:
        foreign["routing"]["rules"] = [r for r in foreign["routing"]["rules"] if "user" not in r]
    foreign_uuid, foreign_in = upsert_profile(tok, "foreign-exit", foreign)

    log("2/10 squad bridge-only и служебные пользователи bridge, subapi")
    sq_bridge = upsert_squad(tok, "bridge-only", [foreign_in["foreign-bridge"]])
    bridge = ensure_user(tok, "bridge", sq_bridge, "RU bridge -> FOREIGN exit, not a human")
    subapi = ensure_user(tok, "subapi", sq_bridge, "subscription-page -> panel channel (ADR-004), not a human")

    log("3/10 профиль foreign-exit: добавляю правило PANEL-LOCAL для subapi (id=%s)" % subapi["id"])
    full = load_profile("foreign-exit", dict(ctx, SUBAPI_ID=str(subapi["id"])))  # VERIFY: в Xray email клиента = числовой id
    foreign_uuid, foreign_in = upsert_profile(tok, "foreign-exit", full)

    log("4/10 профиль ru-bridge")
    ru = load_profile("ru-bridge", dict(ctx, BRIDGE_VLESS_UUID=bridge["vlessUuid"], SUBAPI_VLESS_UUID=subapi["vlessUuid"]))
    ru_uuid, ru_in = upsert_profile(tok, "ru-bridge", ru)

    log("5/10 squad ru-users (клиенты не видят FOREIGN напрямую; ru-rx - источник параметров RU RX)")
    sq_users = upsert_squad(tok, "ru-users", [ru_in["ru-reality"], ru_in["ru-xhttp"], ru_in["ru-rx"]])

    log("6/10 ноды")
    upsert_node(tok, "FOREIGN-exit", "foreign-node.internal", gw, 2222, foreign_uuid,
                [foreign_in["foreign-bridge"]], os.environ.get("FOREIGN_COUNTRY_CODE"))
    # VERIFY: activeInbounds для dokodemo-door sub-api (для ru-xhttp необходимость доказана, для sub-api - нет)
    # запасной адрес = шлюз в форме inet_aton "a.b.N" (N = c*256+d): отличается от записи gw, но указывает туда же
    _a, _b, _c, _d = (int(x) for x in gw.split("."))
    gw_alt = "%d.%d.%d" % (_a, _b, _c * 256 + _d)
    upsert_node(tok, "RU-bridge", "ru-node.internal", gw_alt, 2223, ru_uuid,
                [ru_in["ru-reality"], ru_in["ru-xhttp"], ru_in["ru-rx"], ru_in["sub-api"]], "RU")

    log("7/10 шаблон подписки ru-auto (XRAY_JSON, балансировщик RU RX -> RU XHTTP fb)")
    tpl_uuid = ensure_ru_auto_template(tok, ctx["DOMAIN"])

    log("8/10 хосты (видимые: RU auto, RU Reality, RU XHTTP; скрытые источники: RU RX, RU XHTTP fb)")
    h1 = upsert_host(tok, {
        "inbound": {"configProfileUuid": ru_uuid, "configProfileInboundUuid": ru_in["ru-reality"]},
        "remark": "RU Reality", "address": ctx["RU_HOST"], "port": 443, "sni": ctx["RU_HOST"], "host": None,
        "fingerprint": os.environ.get("FP_RU_REALITY", "chrome"), "alpn": None, "path": None,
        "securityLayer": "DEFAULT", "isDisabled": False,
        "excludeFromSubscriptionTypes": ["XRAY_JSON"],  # Happ получает JSON только с хостом RU auto
    }, {"securityLayer", "alpn", "host", "path"})  # VERIFY: значения securityLayer/alpn по openapi
    h2 = upsert_host(tok, {
        "inbound": {"configProfileUuid": ru_uuid, "configProfileInboundUuid": ru_in["ru-xhttp"]},
        "remark": "RU XHTTP", "address": ctx["RU_HOST"], "port": 443, "path": "/" + ctx["RU_XHTTP_PATH"],
        "sni": ctx["RU_HOST"], "host": None, "alpn": "h2", "fingerprint": os.environ.get("FP_RU_XHTTP", "firefox"),
        "securityLayer": "TLS", "isDisabled": False, "excludeFromSubscriptionTypes": ["XRAY_JSON"],
        "xhttpExtraParams": {"xmux": dict(XMUX)},
    }, {"host"})
    fp = os.environ.get("FP_RU_XHTTP", "firefox")
    ru_ref = ctx["RU_HOST"]
    h_rx = upsert_host(tok, rx_host_body(ru_ref, ctx["RU_XHTTP_PATH"], ru_uuid, ru_in["ru-rx"], fp), {"host"})
    h_fb = upsert_host(tok, fb_host_body(ctx["SUB_HOST"], ctx["RU_XHTTP_PATH"], ru_uuid, ru_in["ru-xhttp"], fp), {"host"})
    h_auto = upsert_host(tok, auto_host_body(ru_ref, ru_uuid, ru_in["ru-reality"], tpl_uuid), {"host"})
    order = host_order({"RU auto": h_auto, "RU Reality": h1, "RU XHTTP": h2, RX_REMARK: h_rx, FB_REMARK: h_fb})
    try:
        api("POST", "/api/hosts/actions/reorder",
            {"hosts": [{"uuid": u, "viewPosition": k + 1} for k, u in enumerate(order)]}, tok)
    except ApiError as e:
        log("  порядок хостов не изменён: %s" % e)

    log("9/10 subscription-settings + Happ-routing")
    skipped = apply_subscription_settings(tok)

    log("10/10 первый клиент '%s' и ожидание нод" % env("FIRST_CLIENT", "user1"))
    client = ensure_user(tok, env("FIRST_CLIENT", "user1"), sq_users)
    emit("FIRST_CLIENT_LINK", subscription_url(client))
    ok = wait_nodes(tok)
    if skipped or not ok:
        log("configure завершён с предупреждениями (см. выше)")


def cmd_status():
    nodes = as_list(api("GET", "/api/nodes", token=env("RW_TOKEN")))
    bad = 0
    for n in nodes:
        log("%-12s connected=%s %s" % (n["name"], n.get("isConnected"), "" if n.get("isConnected") else n.get("lastStatusMessage") or ""))
        bad += 0 if n.get("isConnected") else 1
    sys.exit(1 if bad or not nodes else 0)


def cmd_add_user(name):
    tok = env("RW_TOKEN")
    sq = find_by(as_list(api("GET", "/api/internal-squads", token=tok), "internalSquads"), "name", "ru-users")
    if not sq:
        sys.exit("ОШИБКА: squad ru-users не найден - панель ещё не сконфигурирована (фаза panel-config)")
    u = ensure_user(tok, name, sq["uuid"])
    emit("SUBSCRIPTION_LINK", subscription_url(u))


def cmd_routing():
    if apply_subscription_settings(env("RW_TOKEN")):
        sys.exit(1)


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "bootstrap":
        cmd_bootstrap()
    elif cmd == "configure":
        cmd_configure()
    elif cmd == "status":
        cmd_status()
    elif cmd == "add-user" and len(sys.argv) == 3:
        cmd_add_user(sys.argv[2])
    elif cmd == "routing":
        cmd_routing()
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    try:
        main()
    except ApiError as e:
        sys.exit("ОШИБКА API: %s" % e)
