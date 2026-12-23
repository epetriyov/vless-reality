services:
  tunnel:
    build: .
    image: ru-nodeapi-tunnel:1
    container_name: ru-nodeapi-tunnel
    restart: always
    network_mode: host
    volumes: ["/opt/ru-nodeapi-tunnel:/k:ro"]
    logging: { driver: json-file, options: { max-size: "1m", max-file: "2" } }
    # ADR-008: канал управления RU-нодой не зависит от Xray. Привязка к шлюзу docker-сети панели.
    command: >
      ssh -N -p ${SSH_PORT} -o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3
          -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/k/known_hosts
          -o IdentitiesOnly=yes -i /k/id_ed25519
          -L ${PANEL_GATEWAY}:2223:127.0.0.1:2222 ${TUNNEL_USER}@${RU_IP}
