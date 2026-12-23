# Протокол и топология: VLESS + Reality + Vision

Основной транспорт: Reality + Vision на :443 (ADR-003). Для мобильных сетей, где Reality режется, добавлен XHTTP поверх обычного TLS на том же порту (ADR-007). Российские сервисы идут напрямую с устройства (Happ `RU direct`, ADR-005), RU-мост делит остальное. Для Happ оба транспорта собраны в один профиль `RU auto` с автопереключением (ADR-009): `ru-reality` получает VLESS `fallbacks` в `ru-xhttp` (XHTTP поверх Reality), запасной путь XHTTP/TLS идёт через Caddy на `sub.<DOMAIN>`, маршрутизация зашита в JSON-шаблон подписки.

## Развёртывание

![Развёртывание](img/deployment.svg)

- Клиент (Happ, ядро Xray) подключается только к RU-мосту на :443. Маршрутизация на клиенте (Happ, профиль `RU direct` с `--geoip`, ADR-005): напрямую с телефона идут все `.ru` (кроме `example.com`), `.рф`, `.su`, список российских сервисов с не-`.ru` доменами и `geoip:ru` (тонкий geoip с сервера подписки); остальное в туннель. DNS для прямых сайтов - DoH Яндекса (DomesticDNS). Серверная маршрутизация RU (ниже) - страховка для клиентов без такого профиля.
- Xray на RU проверяет пропуск Reality. Своих клиентов обслуживает сам, чужие соединения прозрачно передаёт в Caddy `127.0.0.1:9443` (заглушка `ru.`, страница подписки `sub.`).
- Маршрутизация на RU: российские адреса и домены (`geoip:ru`, `.ru`, `.рф`, `.su`, `category-ru`) уходят напрямую с IP моста, `example.com` и остальное идут в FOREIGN.
- Участок RU→FOREIGN — тоже VLESS Reality (SNI `foreign.example.com`). FOREIGN принимает его на :443 тем же Xray; нераспознанные соединения уходят в Caddy-заглушку.

## Рукопожатие Reality и Vision

![Рукопожатие](img/reality-handshake.svg)

```mermaid
sequenceDiagram
  autonumber
  participant C as Клиент (Happ, uTLS Chrome)
  participant X as Xray RU :443 (Reality)
  participant F as Caddy 127.0.0.1:9443
  participant N as FOREIGN-выход
  participant S as Целевой сайт
  Note over C: ECDH(эфемерный ключ, pbk) → authKey
  C->>X: ClientHello TLS 1.3, SNI ru.example.com, session_id = Enc(authKey: shortId, время)
  X->>X: ECDH(privateKey, key_share) → authKey, проверка session_id
  alt пропуск неверный (сканер, браузер)
    X->>F: прозрачный прокси байтов
    F-->>C: настоящий сертификат Let's Encrypt, сайт-заглушка
  else свой клиент
    X-->>C: временный сертификат, подпись HMAC(authKey)
    C->>X: [TLS] VLESS: UUID, flow=xtls-rprx-vision, адрес
    C->>X: внутренний TLS + паддинг Vision, затем splice
    X->>N: VLESS Reality (SNI foreign.example.com)
    N->>S: TCP
  end
```

## Слои одного соединения клиент → RU

| Слой | Что видит ТСПУ |
|---|---|
| IP, TCP :443 | IP клиента и моста, объёмы, тайминги |
| TLS 1.3 Reality: SNI, отпечаток Chrome, session_id | SNI `ru.example.com`; отпечаток как у браузера; session_id выглядит случайным |
| VLESS: UUID, команда, адрес | зашифровано |
| Vision: паддинг первых пакетов, затем splice | длины не выдают «TLS внутри TLS» |
| Полезная нагрузка (TLS пользователя) | зашифровано |

Flow `xtls-rprx-vision` на участке RU→FOREIGN задаётся outbound `to-foreign` профиля `ru-bridge`; при сомнениях сверяйте профиль в панели.
