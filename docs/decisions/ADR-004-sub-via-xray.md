# ADR-004: sub-page ходит в панель через Xray, а не через SSH-туннель

Статус: принято.

## Контекст
Панель на FOREIGN слушает только loopback. Страница подписки (subscription-page) живёт на RU и должна обращаться к панели. Отдельный постоянный SSH-канал RU -> FOREIGN с собственным пользователем на FOREIGN — лишний признак для DPI и лишняя поверхность атаки.

## Решение
- В профиле `ru-bridge` inbound `sub-api` (dokodemo-door `127.0.0.1:3081` -> `127.0.0.1:3080`). Правило inboundTag `sub-api` -> outbound `to-foreign-subapi` стоит первым; это копия `to-foreign` с UUID отдельного служебного пользователя.
- В профиле `foreign-exit` правило `user` + ip `127.0.0.1` + port `3080` -> outbound `PANEL-LOCAL` стоит перед `geoip:private -> BLOCK`.
- Служебный VLESS-пользователь `subapi`: бессрочный, squad только `bridge-only`. В правиле FOREIGN поле `user` сопоставляется с email клиента в Xray, а Remnawave кладёт туда числовой id пользователя (не username; виден в access-логе как `email: <id>`).
- Обычные пользователи панель через этот канал не достают: правило привязано к `subapi`.
- Ловушка: freedom в Xray 26.x блокирует loopback («blocked target, blackholing»). Нужен отдельный outbound `PANEL-LOCAL` (freedom с `finalRules`: разрешён только tcp 127.0.0.1:3080); через обычный DIRECT запрос зависает.
- Открыт один адрес панели (Caddy `remnawave-proxy` на FOREIGN, `127.0.0.1:3080`), доступный только служебному пользователю.

## Минусы
- Подписки и VPN зависят от одного канала `to-foreign`: упал он — перестают отдаваться и подписки.
- Не удалять и не отключать `subapi`, пока в `ru-bridge` есть `to-foreign-subapi`.

## Откат
Вернуть профили `ru-bridge` и `foreign-exit` из резервной копии JSON (`GET /api/config-profiles` до изменения) и поднять SSH-туннель RU -> FOREIGN до `127.0.0.1:3080`.
