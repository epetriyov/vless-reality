#!/usr/bin/env python3
"""Тело подписки (stdin, base64 или текст) -> конфиг локального xray-клиента для хоста подписки с заданным именем.
Использование: link2xray.py "RU Reality"|"RU XHTTP" OUT.json SOCKS_PORT < тело_подписки
Печатает сводку (секретный путь и ключи замаскированы). Код 1, если в подписке нет нужной ссылки или её параметры неожиданны.
Нужен для scripts/verify.sh --chain (локальный xray запускается в docker из образа remnawave/node)."""
import base64
import json
import sys
import urllib.parse as up

name, out, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
body = sys.stdin.read().strip()
if "vless://" not in body:
    body = base64.b64decode(body + "=" * (-len(body) % 4)).decode()
links = [l for l in body.split() if l.startswith("vless://")]
names = [up.unquote(l.split("#", 1)[1]) if "#" in l else "" for l in links]
print("строки подписки:", names)
link = next((l for l, n in zip(links, names) if n == name), None)
if not link or not {"RU Reality", "RU XHTTP"} <= set(names):
    print("FAIL: в подписке должны быть обе строки RU Reality и RU XHTTP")
    sys.exit(1)
u = up.urlsplit(link)
q = {k: v[0] for k, v in up.parse_qs(u.query).items()}
user = {"id": u.username, "encryption": "none"}
if name == "RU XHTTP":
    ok = (q.get("type") == "xhttp" and q.get("security") == "tls" and not q.get("flow")
          and len(q.get("path", "")) > 17 and q.get("mode") == "stream-one")
    x = {"path": q["path"], "mode": q.get("mode", "stream-one")}
    if q.get("host"):
        x["host"] = q["host"]
    if q.get("extra"):
        x["extra"] = json.loads(q["extra"])
    stream = {"network": "xhttp", "security": "tls",
              "tlsSettings": {"serverName": q.get("sni", u.hostname), "fingerprint": q.get("fp", "firefox"),
                              "alpn": q.get("alpn", "h2").split(",")},
              "xhttpSettings": x}
else:
    ok = q.get("security") == "reality" and q.get("type", "tcp") == "tcp" and bool(q.get("pbk")) and bool(q.get("sid"))
    if q.get("flow"):
        user["flow"] = q["flow"]
    stream = {"network": "tcp", "security": "reality",
              "realitySettings": {"serverName": q.get("sni", u.hostname), "fingerprint": q.get("fp", "chrome"),
                                  "publicKey": q["pbk"], "shortId": q["sid"], "spiderX": ""}}
print("type=%s security=%s fp=%s flow=%r mode=%s" % (q.get("type"), q.get("security"), q.get("fp"), q.get("flow"), q.get("mode")))
if not ok:
    print("FAIL: параметры ссылки не соответствуют ожиданиям")
    sys.exit(1)
cfg = {"log": {"loglevel": "warning"},
       "inbounds": [{"tag": "socks", "listen": "0.0.0.0", "port": port, "protocol": "socks", "settings": {"udp": True}}],
       "outbounds": [{"tag": "proxy", "protocol": "vless",
                      "settings": {"vnext": [{"address": u.hostname, "port": u.port or 443, "users": [user]}]},
                      "streamSettings": stream}]}
with open(out, "w") as f:
    json.dump(cfg, f, indent=1)
print("конфиг клиента:", out)
