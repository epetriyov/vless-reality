{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "tag": "ru-reality",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": {
        "clients": [], "decryption": "none",
        "fallbacks": [{"dest": "127.0.0.1:3082", "xver": 0}, {"alpn": "h2", "dest": "127.0.0.1:3082", "xver": 0}]
      },
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true},
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "127.0.0.1:9443",
          "xver": 1,
          "serverNames": ["${RU_HOST}", "${SUB_HOST}"],
          "privateKey": "${RU_REALITY_PRIV}",
          "shortIds": ["${RU_SHORT_ID}"]
        }
      }
    },
    {
      "tag": "ru-xhttp",
      "listen": "127.0.0.1",
      "port": 3082,
      "protocol": "vless",
      "settings": {"clients": [], "decryption": "none"},
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true},
      "streamSettings": {
        "network": "xhttp",
        "security": "none",
        "xhttpSettings": {"path": "/${RU_XHTTP_PATH}", "mode": "stream-one"}
      }
    },
    {
      "tag": "ru-rx",
      "listen": "127.0.0.1",
      "port": 3084,
      "protocol": "vless",
      "settings": {"clients": [], "decryption": "none"},
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true},
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "127.0.0.1:9443",
          "xver": 1,
          "serverNames": ["${RU_HOST}", "${SUB_HOST}"],
          "privateKey": "${RU_REALITY_PRIV}",
          "shortIds": ["${RU_SHORT_ID}"]
        },
        "xhttpSettings": {"path": "/${RU_XHTTP_PATH}", "mode": "stream-one"}
      }
    },
    {
      "tag": "sub-api",
      "listen": "127.0.0.1",
      "port": 3081,
      "protocol": "dokodemo-door",
      "settings": {"address": "127.0.0.1", "port": 3080, "network": "tcp"}
    }
  ],
  "outbounds": [
    {
      "tag": "to-foreign",
      "protocol": "vless",
      "settings": {"vnext": [{"address": "${FOREIGN_HOST}", "port": 443,
        "users": [{"id": "${BRIDGE_VLESS_UUID}", "flow": "xtls-rprx-vision", "encryption": "none"}]}]},
      "streamSettings": {"network": "tcp", "security": "reality",
        "realitySettings": {"serverName": "${FOREIGN_HOST}", "fingerprint": "chrome", "publicKey": "${FOREIGN_REALITY_PUB}", "shortId": "${FOREIGN_SHORT_ID}", "spiderX": ""}}
    },
    {
      "tag": "to-foreign-subapi",
      "protocol": "vless",
      "settings": {"vnext": [{"address": "${FOREIGN_HOST}", "port": 443,
        "users": [{"id": "${SUBAPI_VLESS_UUID}", "flow": "xtls-rprx-vision", "encryption": "none"}]}]},
      "streamSettings": {"network": "tcp", "security": "reality",
        "realitySettings": {"serverName": "${FOREIGN_HOST}", "fingerprint": "chrome", "publicKey": "${FOREIGN_REALITY_PUB}", "shortId": "${FOREIGN_SHORT_ID}", "spiderX": ""}}
    },
    {"tag": "DIRECT", "protocol": "freedom"},
    {"tag": "BLOCK", "protocol": "blackhole"}
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {"inboundTag": ["sub-api"], "outboundTag": "to-foreign-subapi"},
      {"ip": ["geoip:private"], "outboundTag": "BLOCK"},
      {"protocol": ["bittorrent"], "outboundTag": "BLOCK"},
      {"domain": ["domain:${DOMAIN}"], "outboundTag": "to-foreign"},
      {"domain": ["geosite:ru-blocked"], "outboundTag": "to-foreign"},
      {"domain": ["geosite:ru-available-only-inside", "geosite:category-ru", "domain:ru", "domain:xn--p1ai", "domain:su"], "outboundTag": "DIRECT"},
      {"ip": ["geoip:ru"], "outboundTag": "DIRECT"},
      {"network": "tcp,udp", "outboundTag": "to-foreign"}
    ]
  }
}
