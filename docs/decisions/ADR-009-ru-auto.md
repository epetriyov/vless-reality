# ADR-009: один профиль «RU auto» в Happ - Reality+XHTTP+xmux с автоматическим запасом XHTTP/TLS

Статус: принято. Частично пересматривает ADR-007 (ручной выбор транспорта). Установщик создаёт это состояние с нуля (`lib/panel.py configure`), миграции по фазам не нужно.

## Зачем
По ADR-007 пользователь Happ сам выбирает «RU Reality» (Wi-Fi) или «RU XHTTP» (мобильный интернет). Нужен один профиль, который сам работает в любой сети и минимально привлекает внимание DPI.
Причина блокировки Reality+Vision в части мобильных сетей по публичным данным (issue Xray-core #6293) - всплеск сотен параллельных TLS-соединений к одному IP, а не Reality как таковой.

## Цели
- В Happ виден один профиль «RU auto».
- Основной транспорт не создаёт всплесков соединений: Reality-маскировка + XHTTP + xmux (1-2 долгоживущих TLS).
- Автопереход на запасной транспорт (XHTTP/TLS), если основной не работает.
- Минимум рукопожатий к RU IP в сети, где основной транспорт заблокирован.

## Анти-цели (провал, даже если «работает»)
- Клиенты v2RayTun / v2rayNG / v2rayN потеряли рабочие профили (они продолжают получать base64-подписку с `RU Reality` и `RU XHTTP`).
- Пробы балансировщика создают регулярный поток новых TLS к RU IP.
- Ошибка в профиле `ru-bridge` отрезает всех пользователей.

## Решение

### Сервер (RU, профиль `ru-bridge`)
1. Inbound `ru-reality` (0.0.0.0:443, Reality, Vision) получает VLESS `fallbacks`:
   `[{"dest":"127.0.0.1:3082","xver":0},{"alpn":"h2","dest":"127.0.0.1:3082","xver":0}]`.
   Клиент XHTTP-over-Reality проходит проверку Reality, первый расшифрованный пакет - h2-преамбула (не VLESS) - уходит fallback-ом в `ru-xhttp` (127.0.0.1:3082, security none, h2c, секретный path). Запись без `alpn` обязательна: для h2 путь не разбирается. Vision-клиенты и неопознанные Reality-клиенты (-> Caddy 9443) не затронуты.
2. Вспомогательный inbound `ru-rx` (127.0.0.1:3084, xhttp + Reality с теми же ключами, что у `ru-reality`, тот же path). Он ничего не слушает снаружи: нужен только как источник параметров Reality (pbk/sid/SNI) для хоста `RU RX`; входит в squad `ru-users` и в `activeInbounds` ноды RU.
3. Caddy на RU: блок `sub.<DOMAIN>` проксирует секретный XHTTP-путь в `h2c://127.0.0.1:3082` (без буферизации и таймаутов чтения, без gzip). Это запасной вход XHTTP/TLS с отдельным SNI (sub), чтобы он не делил счётчик «IP+SNI» с основным. Reality-инбаунд принимает оба SNI (`serverNames`: `ru.` и `sub.`).

### Клиент (Happ, Xray-JSON подписка)
| Тег | Транспорт | Роль |
|---|---|---|
| RU RX | VLESS, xhttp stream-one, security Reality (sni `ru.<DOMAIN>`, fp firefox), path = RU_XHTTP_PATH, xmux | основной |
| RU XHTTP fb | VLESS, xhttp, TLS через Caddy на `sub.<DOMAIN>`, alpn h2, xmux | запасной (`fallbackTag`) |

- xmux лежит в `xhttpSettings.extra.xmux` инжектированного outbound: `maxConnections 2, cMaxReuseTimes 0, hMaxRequestTimes 600-900, hMaxReusableSecs 1800-3000, hKeepAlivePeriod 35`. У запасного `maxConnections 1`: до первой пробы трафик идёт через него, 1+2 = 3 соединения (не больше порога DPI).
- `routing.balancers`: `{tag: "ru-auto", selector: ["RU RX"], strategy: leastPing, fallbackTag: "RU XHTTP fb"}`. Один outbound в selector = приоритет без «прыганья»; мёртв -> fallbackTag. До первого результата пробы балансировщик отдаёт `fallbackTag` (безопасный старт).
- `burstObservatory`: subject `RU RX`, цель `https://www.gstatic.com/generate_204`, `connectivity` - прямой URL проверки сети (офлайн не помечает RU RX мёртвым), interval `3m`, sampling `1`, timeout `5s`. Переключение за интервал + timeout (замеры ~2-3 мин). Интервал 3 мин больше 120-секундной «заморозки» DPI, чтобы проба не продлевала её. Пробы идут внутри живого xmux-соединения.
- Маршрутизация в JSON-режиме Happ переносится в шаблон (свой `routing`-заголовок Happ в этом режиме не накладывает). 8 правил, побеждает первое совпавшее:
  1. `domain:<DOMAIN>` -> балансировщик (свой домен - в VPN, даже если лежит в `.ru`);
  2. DoH Яндекса (`common.dot.dns.yandex.net`) -> direct;
  3. приватные подсети -> direct;
  4. `.ru`, `.рф`, `.su` и список российских сервисов на других доменах -> direct;
  5. bittorrent -> direct;
  6. YouTube и его видеокэши -> балансировщик, даже если IP относится к RU;
  7. `geoip:ru` -> direct (тонкий geoip, ADR-005);
  8. остальное -> балансировщик.

Когда в клиентском inbound уже есть `sniffing`, установщик задаёт `routeOnly: true`. Xray использует домен из SNI при выборе маршрута и сохраняет исходный IP назначения. Это предотвращает подмену адреса сервера Telegram.

### Выход FOREIGN

После правила доступа к панели профиль `foreign-exit` отклоняет соединение, если домен относится к `googlevideo.com` и адрес входит в `geoip:ru`. Быстрый отказ позволяет плееру попробовать другой кэш. Правило использует базу GeoIP ноды FOREIGN.

### Панель (Remnawave 3.4.5)
- Шаблон XRAY_JSON `ru-auto`: inbounds из Default с указанным выше изменением `routeOnly`, outbounds `[direct, block]`, routing/balancer/observatory как выше, `remnawave.injectHosts` по remark `^(RU RX|RU XHTTP fb)$` из скрытых хостов (`selectFrom: HIDDEN`, `useHostRemarkAsTag`).
- Хосты: `RU auto` (видимый, `xrayJsonTemplateUuid` = `ru-auto`), `RU RX` и `RU XHTTP fb` (скрытые, исключены из всех типов подписки, кроме XRAY_JSON). Видимые `RU Reality` и `RU XHTTP` исключены из XRAY_JSON, чтобы Happ видел ровно один профиль. Порядок: RU auto, RU Reality, RU XHTTP.
- Правило ответа подписки `Happ (ADR-009)`: `user-agent CONTAINS happ` -> XRAY_JSON, строго перед `Fallback Base64`. Остальные клиенты получают base64 (RU Reality, RU XHTTP) без `RU auto`/`RU RX`/`RU XHTTP fb`.
- Нюанс 3.4.5: `POST /subscription-templates` принимает только `name` и `templateType`; содержимое (`templateJson`) задаётся отдельным `PATCH`.

Всё это делает `./deploy.sh panel-config` (идемпотентно): профиль, squad, ноды, шаблон, хосты, правило Happ.

## Проверка
- `scripts/verify.sh external`: подписка с UA `curl` - две ссылки `vless://`; с UA `Happ/...` - один Xray-JSON с outbound-ами `RU RX`/`RU XHTTP fb`, балансировщиком и `burstObservatory`.
- `scripts/verify.sh ru`: на RU слушает 127.0.0.1:3084.
- Вручную на телефоне: Happ показывает один профиль «RU auto», работает на Wi-Fi и мобильном интернете; при блокировке основного трафик уходит на запасной за ~3 мин.
- Желательно замерить число одновременных TLS к `:443` RU с IP телефона при обычном использовании (`ss -tn`), критерий не больше 3 за 60 с.

## Риски
- **xmux в ядре Happ.** По косвенным данным ядро Happ 6.x (Xray-core 26.9.x) может не соблюдать `xmux.maxConnections` (XTLS/Xray-core#6797): тогда каждый ожидающий запрос открывает своё TLS - тот же всплеск, что у Vision. Для stream-one не измерено; проверяйте замером выше. Варианты: `maxConcurrency` вместо `maxConnections`, ждать исправления ядра.
- Поддержка balancers/burstObservatory в Happ подтверждена для Desktop 2.14.0; для iOS/Android косвенно. Пинг профиля с балансировщиком в UI Happ может быть неточным.
- Объём памяти Xray зависит от числа сетей в GeoIP (см. ADR-005); на iOS лимит Network Extension около 50 МБ, проявление при превышении - обрыв туннеля под нагрузкой. Откат: убрать правило `geoip:ru` из `ru_auto_rules()` в `lib/panel.py` и перезапустить `./deploy.sh panel-config`.
- Если DPI режет Reality и без всплеска, RU RX мёртв постоянно; раз в 3 мин одна попытка рукопожатия (около 20/ч).
- На старте до 4 рукопожатий (3 долгих + 1 короткое).
- XHTTP без Vision: признак TLS-in-TLS размывается только паддингом XHTTP; риск низкий (DPI смотрит на ClientHello).

## Откат
Вернуть Happ к двум профилям ADR-007: убрать правило `Happ (ADR-009)` из `responseRules` (UI -> Subscription settings -> Response rules) - Happ снова получит base64. Полное удаление: хосты `RU auto`/`RU RX`/`RU XHTTP fb`, шаблон `ru-auto`, inbound `ru-rx` и `fallbacks` в `ru-reality` (профиль `ru-bridge` в UI), затем снять `excludeFromSubscriptionTypes: XRAY_JSON` у `RU Reality`/`RU XHTTP`. Перед правками профиля сохраните `GET /api/config-profiles` и `GET /api/hosts`. Повторный `panel-config` вернёт RU auto.
