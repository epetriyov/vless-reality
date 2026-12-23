{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "tag": "nl-bridge",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": {"clients": [], "decryption": "none"},
      "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true},
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "127.0.0.1:9443",
          "xver": 1,
          "serverNames": ["${NL_HOST}"],
          "privateKey": "${NL_REALITY_PRIV}",
          "shortIds": ["${NL_SHORT_ID}"]
        }
      }
    }
  ],
  "outbounds": [
    {"tag": "DIRECT", "protocol": "freedom"},
    {"tag": "BLOCK", "protocol": "blackhole"},
    {
      "tag": "PANEL-LOCAL",
      "protocol": "freedom",
      "settings": {"finalRules": [{"action": "allow", "network": "tcp", "ip": ["127.0.0.1"], "port": "3080"}]}
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {"user": ["${SUBAPI_ID}"], "inboundTag": ["nl-bridge"], "ip": ["127.0.0.1"], "port": "3080", "outboundTag": "PANEL-LOCAL"},
      {"domain": ["domain:googlevideo.com"], "ip": ["geoip:ru"], "outboundTag": "BLOCK"},
      {"ip": ["geoip:private"], "outboundTag": "BLOCK"},
      {"protocol": ["bittorrent"], "outboundTag": "BLOCK"}
    ]
  }
}
