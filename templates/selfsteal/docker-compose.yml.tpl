services:
  caddy:
    image: caddy:${CADDY_VERSION}
    container_name: caddy-selfsteal
    restart: always
    network_mode: host                 # слушает 127.0.0.1:9443 и 0.0.0.0:80 (ACME HTTP-01)
    env_file: .env
    volumes:
      - /opt/selfsteal/Caddyfile:/etc/caddy/Caddyfile:ro
      - /opt/selfsteal/html:/var/www/html:ro
      - /opt/selfsteal/logs:/var/log/caddy
      - caddy_data:/data               # сертификаты Let's Encrypt
      - caddy_config:/config
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
volumes:
  caddy_data:
  caddy_config:
