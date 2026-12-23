# VERIFY: восстановлено по официальному docker-compose-prod.yml панели + правки; сверить с тегом ${RW_PANEL_VERSION}.
x-common: &common
  restart: always
  ulimits: { nofile: { soft: 1048576, hard: 1048576 } }
  networks: [remnawave-network]
x-logging: &logging
  logging: { driver: json-file, options: { max-size: "100m", max-file: "5" } }

services:
  remnawave-db:
    image: postgres:${RW_POSTGRES_VERSION}
    container_name: remnawave-db
    hostname: remnawave-db
    <<: [*common, *logging]
    shm_size: 512mb
    environment:
      POSTGRES_USER: ${POSTGRES_USER}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
      POSTGRES_DB: ${POSTGRES_DB}
      TZ: UTC
    # VERIFY: для postgres:18 данные в /var/lib/postgresql (в 17 и ниже было /var/lib/postgresql/data)
    volumes: [remnawave-db-data:/var/lib/postgresql]
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $${POSTGRES_USER} -d $${POSTGRES_DB}"]
      interval: 3s
      timeout: 10s
      retries: 10

  remnawave-redis:
    image: valkey/valkey:${RW_VALKEY_VERSION}-alpine
    container_name: remnawave-redis
    hostname: remnawave-redis
    <<: [*common, *logging]
    command: ["valkey-server", "--save", "", "--appendonly", "no", "--maxmemory-policy", "noeviction", "--port", "0", "--unixsocket", "/var/run/valkey/valkey.sock", "--unixsocketperm", "777"]
    volumes: [valkey-socket:/var/run/valkey]
    healthcheck:
      test: ["CMD", "valkey-cli", "-s", "/var/run/valkey/valkey.sock", "ping"]
      interval: 3s
      timeout: 10s
      retries: 10

  remnawave:
    image: remnawave/backend:${RW_PANEL_VERSION}
    container_name: remnawave
    hostname: remnawave
    <<: [*common, *logging]
    env_file: .env
    # Только loopback: порты, опубликованные docker'ом, обходят ufw
    ports:
      - "127.0.0.1:3000:3000"
      - "127.0.0.1:3001:3001"
    # VERIFY: панель принимает hostname в address ноды; если нет, panel.py откатывается на IP шлюза
    extra_hosts:
      - "foreign-node.internal:${PANEL_GATEWAY}"
      - "ru-node.internal:${PANEL_GATEWAY}"
    volumes: [valkey-socket:/var/run/valkey]
    healthcheck:
      test: ["CMD-SHELL", "curl -f http://localhost:3001/health || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
    depends_on:
      remnawave-db: { condition: service_healthy }
      remnawave-redis: { condition: service_healthy }

networks:
  remnawave-network:
    name: remnawave-network
    driver: bridge
    ipam:
      config: [{ subnet: "${PANEL_SUBNET}", gateway: "${PANEL_GATEWAY}" }]

volumes:
  remnawave-db-data:
  valkey-socket:
