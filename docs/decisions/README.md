# Архитектурные решения (ADR)

Нумерация сохранена из истории проекта. Номера 001 и 002 отсутствуют: они описывали специфику прежнего общего хоста (reverse-proxy на :443 и доступ к панели по домену через него) и для чистой установки неприменимы.

- [ADR-003](ADR-003-only-reality-443.md) — Reality + Vision на :443, российский трафик идёт мимо моста (частично пересмотрен ADR-007). Принято.
- [ADR-004](ADR-004-sub-via-xray.md) — страница подписки на RU ходит в панель через Xray (`sub-api` -> `to-foreign-subapi` -> `PANEL-LOCAL`), без SSH-туннеля. Принято.
- [ADR-005](ADR-005-geoip-on-client.md) — тонкий geoip (только RU) в профиле Happ, DoH для `DomesticDNS`. Принято.
- [ADR-006](ADR-006-node-api-via-reality.md) — API RU-ноды через Reality на том же Xray. Superseded by ADR-008.
- [ADR-007](ADR-007-mobile-xhttp.md) — XHTTP поверх обычного TLS на :443 для мобильных сетей. Принято.
- [ADR-008](ADR-008-node-api-ssh-tunnel.md) — API RU-ноды через SSH-туннель FOREIGN -> RU:22. Принято, заменяет ADR-006.
- [ADR-009](ADR-009-ru-auto.md) — один профиль «RU auto» в Happ: Reality+XHTTP+xmux с автоматическим запасом XHTTP/TLS (балансировщик Xray), geoip:ru напрямую. Принято, частично пересматривает ADR-007.
