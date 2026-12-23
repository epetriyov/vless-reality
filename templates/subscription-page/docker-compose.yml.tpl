services:
  remnawave-subscription-page:
    image: remnawave/subscription-page:${RW_SUBPAGE_VERSION}
    container_name: remnawave-subscription-page
    hostname: remnawave-subscription-page
    restart: always
    network_mode: host         # слушает :3010 (закрыт ufw); ходит в 127.0.0.1:3081 (inbound sub-api в Xray RU)
    env_file: .env
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }
