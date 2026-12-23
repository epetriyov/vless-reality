services:
  caddy:
    image: caddy:${CADDY_VERSION}
    container_name: remnawave-proxy
    restart: always
    networks: [remnawave-network]
    ports:
      - "127.0.0.1:3080:80"
      - "127.0.0.1:3443:443"   # https c tls internal: для браузеров, которым нужны Secure-куки через ssh -L (Safari)
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - proxy_data:/data
networks:
  remnawave-network: { external: true }
volumes:
  proxy_data:
