services:
  remnanode:
    image: remnawave/node:${RW_NODE_VERSION}
    container_name: remnanode
    hostname: remnanode
    restart: always
    network_mode: host
    cap_add: [NET_ADMIN]
    env_file: .env
    volumes:
      # ДИРЕКТОРИЯ, не файлы: после атомарного mv контейнер иначе держит старый inode.
      # Полные geoip/geosite от runetfreedom заменяют встроенные (нужны теги ru-blocked и др.).
      - /opt/remnanode/geo:/usr/local/share/xray:ro
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
