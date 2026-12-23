{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "tag": "foreign-bridge",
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
          "serverNames": ["${FOREIGN_HOST}"],
          "privateKey": "${FOREIGN_REALITY_PRIV}",
          "shortIds": ["${FOREIGN_SHORT_ID}"]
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
      {"user": ["${SUBAPI_ID}"], "inboundTag": ["foreign-bridge"], "ip": ["127.0.0.1"], "port": "3080", "outboundTag": "PANEL-LOCAL"},
      {"domain": ["domain:googlevideo.com"], "ip": ["geoip:ru"], "outboundTag": "BLOCK"},
      {"ip": ["geoip:private"], "outboundTag": "BLOCK"},
      {"protocol": ["bittorrent"], "outboundTag": "BLOCK"}
    ]
  }
}
