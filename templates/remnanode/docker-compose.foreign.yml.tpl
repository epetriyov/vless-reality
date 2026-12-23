services:
  remnanode:
    image: remnawave/node:${RW_NODE_VERSION}
    container_name: remnanode
    hostname: remnanode
    restart: always
    network_mode: host
    cap_add: [NET_ADMIN]
    env_file: .env
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
