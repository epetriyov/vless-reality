# Техническое задание: нативный VPN-клиент (Android / iOS / macOS)

Статус: черновик v0.1, проектное предложение (клиент не реализован). Владелец: system-architect.
Источники: `docs/client-guide.md`, `docs/runbook.md`, `docs/architecture/protocol.md`, `docs/decisions/`.
Секреты (UUID, ключи Reality, shortId, ссылки подписок) в документе заменены плейсхолдерами `<...>`.

## 1. Цель и границы

**Цель.** Собственный клиент для 4–20 доверенных пользователей, который подключается к уже
развёрнутому каскаду `клиент → VLESS (Reality Vision :443 | XHTTP) → RU-мост → VLESS Reality → FOREIGN-выход`
и убирает три боли сторонних клиентов (`docs/cx/client-guide.md`):
1. на iOS/macOS клиенты (Happ, v2RayTun) удалены из RU App Store и требуют Apple ID другого региона;
2. режим «RU напрямую» настраивается вручную и по-разному в каждом клиенте;
3. нет единого поведения при деградации: пользователь сам переключает Reality → XHTTP.

**В границах (MVP):** импорт и автообновление подписки Remnawave; подключение с автофолбэком
транспорта; режим «RU напрямую» с локальными geo-правилами; kill switch; автоподключение;
статус/трафик/пинг; диагностика без секретов; защита от утечек DNS/IPv6; Android per-app split tunneling.

**Вне границ:** Windows/Linux (остаются v2rayN/Throne/Clash Verge Rev); аккаунты, оплата, свой бэкенд
сверх subscription API Remnawave; аналитика третьих сторон; поддержка чужих серверов/протоколов
(VMess, Trojan, Hysteria, WireGuard); мультипользовательские профили; расшаривание по сети.

**Допущения (приняты по умолчанию, отменяются только через ADR):**
- A1. Ядро — Xray-core через libXray (gomobile/cgo). Обоснование — раздел 5.2.
- A2. Shared-логика — Kotlin Multiplatform; UI нативный (Jetpack Compose, SwiftUI).
- A3. Единственный источник конфигураций — подписка Remnawave на `sub.<DOMAIN>`; клиент не хранит
  серверных настроек, кроме полученных из подписки и локальных пользовательских предпочтений.
- A4. Один пользователь = одно устройство = одна подписка (несколько подписок — Later).
- A5. Публикация MVP для iOS/macOS — вне App Store RU-региона (TestFlight / Developer ID), см. раздел 10.

## 2. Пользователи и сценарии

**Персоны.**
- *Житель РФ на мобильном интернете* (основная). Два-три оператора, частая смена Wi-Fi ↔ LTE, DPI с
  «заморозкой» TLS после ~16 КБ, периодические «белые списки». Хочет «включил и забыл».
- *Пользователь банков и Госуслуг.* Нужен режим «RU напрямую» и (на Android) исключение приложений.
- *Администратор* (владелец серверов). Меняет IP при блокировке, выдаёт/отзывает подписки, собирает
  диагностику у пользователей без получения их секретов.

**Use cases.**

| ID | Сценарий | Результат |
|----|----------|-----------|
| UC-01 | Первый запуск: вставить ссылку / отсканировать QR / открыть deep link | Подписка импортирована, профили показаны, предложено подключиться |
| UC-02 | Нажать «Подключить» | Туннель поднят основным транспортом; при неудаче — автофолбэк на XHTTP |
| UC-03 | Пропал интернет / смена сети | Клиент переподключается сам; при kill switch трафик мимо туннеля не уходит |
| UC-04 | Зайти в банк | В режиме «RU напрямую» RU-домены/IP идут мимо туннеля; на Android — приложение исключено |
| UC-05 | Администратор сменил IP RU-сервера | Клиент обновил подписку (по расписанию или при ошибке подключения) и подключился к новому адресу |
| UC-06 | «Не работает» | Пользователь экспортирует лог без секретов и шлёт администратору |
| UC-07 | Подписка истекла / лимит трафика | Клиент показывает причину из `subscription-userinfo`, не пытается бесконечно переподключаться |
| UC-08 | Перезагрузка телефона | Always-on (Android) / On-Demand (Apple) поднимают туннель без участия пользователя |

```mermaid
flowchart LR
  U[Пользователь] --> C[Клиент]
  C -- "HTTPS GET /<shortUuid>" --> S[sub.DOMAIN<br/>Remnawave subscription-page]
  C -- "VLESS Reality :443<br/>или XHTTP" --> RU[RU-мост<br/>ru.DOMAIN]
  RU -- "geoip:ru, geosite:ru-available-only-inside → direct" --> RUNET[(Рунет)]
  RU -- "VLESS Reality" --> FOREIGN[FOREIGN-выход<br/>foreign.DOMAIN]
  FOREIGN --> INET[(Интернет)]
  C -. "RU напрямую: geo-правила в клиенте" .-> RUNET
```

## 3. Функциональные требования

Приоритет: **MVP** — обязательно к первому релизу; **Later** — после MVP.

### 3.1 Подписка и профили

| ID | Требование | Приоритет |
|----|------------|-----------|
| FR-001 | Импорт подписки по URL (вставка из буфера, ручной ввод) | MVP |
| FR-002 | Импорт по QR-коду (камера) — содержимое QR: URL подписки или deep link | MVP |
| FR-003 | Deep link / universal link: `<APP_SCHEME>://import?url=<base64url>` и `https://sub.<DOMAIN>/...` (App Links / Universal Links) | MVP |
| FR-004 | Запрос подписки с `User-Agent: <AppName>/<ver> (<platform>)`, заголовком `Accept` на JSON-формат и разбор ответа Xray-JSON; фолбэк — base64 со списком `vless://` ссылок | MVP |
| FR-005 | Разбор заголовков ответа: `profile-title`, `profile-update-interval`, `subscription-userinfo` (upload/download/total/expire), `announce`, `support-url`; отображение в UI | MVP |
| FR-006 | Автообновление подписки: по `profile-update-interval` (дефолт 12 ч), при старте приложения, при 3 подряд неудачных подключениях, вручную | MVP |
| FR-007 | Обновление подписки выполняется **через активный туннель, если он поднят, иначе напрямую**; при ошибке — повтор напрямую (sub-домен на RU, доступен без VPN) | MVP |
| FR-008 | Валидация подписки: только `vless` с `security=reality` или `network=xhttp`; неизвестные outbound'ы игнорируются с предупреждением в лог | MVP |
| FR-009 | Хранение последней успешной подписки локально; при недоступности `sub.` клиент работает на кэше | MVP |
| FR-010 | Замена подписки (новая ссылка) с подтверждением; удаление подписки стирает все секреты | MVP |
| FR-011 | Несколько подписок одновременно | Later |

### 3.2 Подключение и транспорты

| ID | Требование | Приоритет |
|----|------------|-----------|
| FR-020 | Кнопка «Подключить/Отключить», состояния: `Disconnected → Connecting → Connected → Degraded → Reconnecting → Disconnecting` | MVP |
| FR-021 | Режим выбора сервера «Авто» (дефолт) и ручной выбор профиля из подписки | MVP |
| FR-022 | Порядок попыток в «Авто»: Reality Vision :443 → XHTTP; переход к следующему при: нет TCP-handshake за 5 с, нет первого байта ответа health-check за 8 с, обрыв 3 TCP-потоков подряд на объёме 8–32 КБ («симптом 16 КБ») | MVP |
| FR-023 | Health-check после поднятия туннеля: HTTPS HEAD/GET на 2 эталонных URL (один зарубежный, один RU) через туннель; размер ответа ≥ 64 КБ для зарубежного (проверка «заморозки») | MVP |
| FR-024 | Запоминание последнего рабочего транспорта на 24 ч **в разрезе сети** (SSID / оператор + тип сети); следующая попытка начинается с него | MVP |
| FR-025 | Автопереподключение при смене сети, выходе из сна, потере туннеля; экспоненциальный backoff 1→2→4→…→60 с, джиттер ±20 % | MVP |
| FR-026 | Kill switch: при включённом туннеле или в состоянии `Reconnecting` трафик мимо туннеля блокируется; Android — `VpnService` без `allowBypass` + Always-on «Block connections without VPN»; Apple — `includeAllNetworks` + `excludeLocalNetworks` | MVP |
| FR-027 | Автоподключение при старте устройства (Android Always-on; Apple On-Demand `connect` для любой сети) с переключателем в настройках | MVP |
| FR-028 | Пауза на N минут (туннель выключен, автоподключение временно отключено) | Later |
| FR-029 | Ручной «Переключить транспорт» в один тап из главного экрана | MVP |

### 3.3 Маршрутизация

| ID | Требование | Приоритет |
|----|------------|-----------|
| FR-040 | Режим «Всё через VPN» (дефолт) и «RU напрямую»: `geoip:ru`, `geosite:ru-available-only-inside`, `geosite:category-ru` → direct; приватные сети (`geoip:private`) → direct всегда | MVP |
| FR-041 | Geo-файлы `runetfreedom/russia-v2ray-rules-dat` встроены в сборку (версия фиксируется в CI) и обновляются по сети раз в 7 дней с проверкой SHA-256 из релиза; на iOS — хранение в App Group, загрузка **только из контейнера приложения**, не из NE | MVP |
| FR-042 | Исключения пользователя: список доменов/CIDR «мимо VPN» и «всегда через VPN» | MVP |
| FR-043 | Android: per-app split tunneling (`addDisallowedApplication`), пресет «Банки и госсервисы» (редактируемый список пакетов, хранится в приложении) | MVP |
| FR-044 | Домены самой инфраструктуры (`ru.`, `sub.`, `foreign.<DOMAIN>`) и адрес сервера всегда идут напрямую (исключение петли) | MVP |
| FR-045 | Профиль маршрутизации из подписки (если Remnawave отдаёт Happ-совместимые правила) имеет приоритет над встроенным пресетом; локальные исключения пользователя — поверх | Later |

### 3.4 DNS и утечки

| ID | Требование | Приоритет |
|----|------------|-----------|
| FR-050 | DNS внутри туннеля: запросы к встроенному DNS Xray (`fakedns` + удалённый DoH через туннель для «VPN»-доменов; системный/оператора DNS напрямую для `geosite:ru`-доменов в режиме «RU напрямую») | MVP |
| FR-051 | Защита от утечки IPv6: туннель объявляет маршрут `::/0`; IPv6 либо проксируется, либо блокируется (переключатель, дефолт — блокировать) | MVP |
| FR-052 | Встроенный тест утечек: IP (RU/FOREIGN), DNS-резолвер, IPv6 — результат на экране диагностики | MVP |

### 3.5 Статус, диагностика, настройки

| ID | Требование | Приоритет |
|----|------------|-----------|
| FR-060 | Главный экран: состояние, активный профиль/транспорт, внешний IP (страна), скорость ↑↓, трафик за сессию, время сессии, остаток лимита и срок из `subscription-userinfo` | MVP |
| FR-061 | Пинг профилей (TCP-handshake к `:443` + HTTP через временный инстанс, `pingBatch` libXray) по кнопке | MVP |
| FR-062 | Экран «Диагностика»: тест подписки, тест каждого транспорта, тест утечек, версии ядра/geo, последние 200 строк лога | MVP |
| FR-063 | Экспорт лога (share sheet) с редактированием: UUID, shortId, pbk, URL подписки, внешний IP пользователя заменяются на `<redacted>` | MVP |
| FR-064 | Уведомление/статус-бар с состоянием туннеля; Android Quick Settings tile «VPN вкл/выкл»; macOS — menu bar extra | MVP |
| FR-065 | Отображение `announce` из подписки (сообщение администратора) | MVP |
| FR-066 | Локализация: русский (основной), английский | MVP |
| FR-067 | Виджеты, Siri Shortcuts / App Intents, Wear | Later |

## 4. Нефункциональные требования

| ID | Требование | Метрика / проверка |
|----|------------|--------------------|
| NFR-001 | Безопасность хранения: UUID, Reality pbk/shortId, URL подписки — только в Keystore/Keychain-шифрованном хранилище (раздел 8) | Статический анализ, ревью; дамп FS без root не содержит секретов в открытом виде |
| NFR-002 | Никаких секретов в логах, крэш-репортах, скриншотах экрана подключения (URL подписки показывается маскированным) | Тест экспорта лога (TC-30) |
| NFR-003 | Приватность: нет сторонних SDK аналитики/рекламы; сетевые адреса, к которым ходит клиент: `sub.<DOMAIN>`, серверы из подписки, GitHub releases (geo), эталонные URL health-check | Проверка трафика в тесте (mitm на стенде) |
| NFR-004 | Память NE на iOS: RSS процесса Packet Tunnel ≤ 35 МБ в установившемся режиме, пик ≤ 45 МБ (лимит jetsam ~50 МБ); geo-файлы в NE не грузятся целиком (см. 6.2) | Instruments/Xcode Memory Gauge, 30 мин стриминга видео |
| NFR-005 | Производительность: пропускная способность на устройстве среднего класса ≥ 80 % от скорости тех же серверов в Happ/v2rayNG; задержка добавляет ≤ 5 мс на туннеле | Сравнительный замер iperf/speedtest |
| NFR-006 | Батарея: в idle с поднятым туннелем ≤ 1 % заряда/час на iOS и Android (без фоновых запросов, кроме keepalive) | 8-часовой тест |
| NFR-007 | Время подключения: Reality — медиана ≤ 2 с, фолбэк до XHTTP — ≤ 15 с с начала попытки | TC-10/11 |
| NFR-008 | Стойкость к DPI: никаких собственных сигнатур поверх Xray (без доп. пробников, без обращений к чужим SNI); health-check только к эталонным URL, которые выглядят как обычный HTTPS | Ревью, pcap на стенде |
| NFR-009 | Устойчивость: переподключение после смены сети ≤ 5 с; нет утечки трафика в окне переподключения при kill switch | TC-20 |
| NFR-010 | Размер приложения: Android AAB ≤ 40 МБ (с geo), iOS ≤ 60 МБ; libXray xcframework ≤ 25 МБ на архитектуру | CI-проверка размера артефакта |
| NFR-011 | Поддерживаемые ОС: Android 8.0+ (API 26), iOS 16+, macOS 13+ | Обоснование — раздел 6 |
| NFR-012 | Доступность: VoiceOver/TalkBack на главном экране, Dynamic Type | Ручная проверка |
| NFR-013 | Обновляемость: ядро и geo-файлы — отдельные версионируемые компоненты; версия ядра видна в UI | — |
| NFR-014 | Offline-first: приложение полностью работоспособно без доступа к `sub.` на кэше подписки | TC-05 |

## 5. Архитектура клиента

### 5.1 Модули

```mermaid
flowchart TB
  subgraph UI["UI (нативный)"]
    AC[Android: Jetpack Compose]
    SU[iOS/macOS: SwiftUI]
  end
  subgraph Shared["KMP shared (Kotlin)"]
    SUB[subscription: загрузка, парсинг, валидация, кэш]
    PROF[profiles: модель серверов/транспортов, выбор, score]
    ROUTE[routing: пресеты, исключения, генератор Xray-config]
    STATE[tunnel-state: FSM, backoff, фолбэк-политика]
    STORE[secure-store: expect/actual Keystore/Keychain]
    LOG[diag: логгер с редактированием секретов, экспорт]
    GEO[geo-updater: загрузка, проверка хэша, версии]
  end
  subgraph Native["Платформенный туннель"]
    AVS[Android VpnService + libXray tun]
    NE[Apple PacketTunnelProvider + libXray tun]
  end
  XC[(libXray / Xray-core)]
  UI --> Shared
  Shared --> Native
  Native --> XC
  SUB -- HTTPS --> SRV[sub.DOMAIN]
```

- **KMP shared** — чистая бизнес-логика, без UI и без прямого доступа к Xray: порождает JSON-конфиг
  Xray и команды FSM. Тестируется unit-тестами на JVM. Используется на Android напрямую, на Apple — как
  framework **только в контейнерном приложении**; в NE Kotlin/Native не грузится (экономия памяти
  и исключение двух рантаймов в одном процессе).
- **Платформенный туннель** — тонкий слой: получает готовый JSON-конфиг (через IPC/App Group),
  запускает libXray, отдаёт файловый дескриптор TUN, репортит статистику.
- **IPC контейнер ↔ туннель:** Android — `Binder`/`LocalBroadcast` + `SharedPreferences` (зашифрованные);
  Apple — `NETunnelProviderSession.sendProviderMessage` + файлы в App Group.

### 5.2 Ядро: Xray-core (libXray) vs sing-box

| Критерий | libXray (Xray-core, пин v26.9.30) | sing-box (1.14.3, libbox) |
|----------|-----------------------------------|---------------------------|
| Reality + Vision | нативно, эталонная реализация | есть |
| XHTTP (packet-up) — наш запасной транспорт | есть | нет / неполная совместимость, риск с серверной стороной |
| Совместимость с конфигом Remnawave Xray-JSON | 1:1 | требуется конвертация |
| Встроенный TUN | есть (`tun` inbound, gVisor/системный стек) | есть, зрелее на Apple |
| Память на iOS NE | Go-рантайм, GC раз в секунду на iOS; требует тюнинга (см. 6.2) | аналогично (Go) |
| Экосистема/референс | Happ, v2rayNG, v2RayTun — те же серверы уже проверены | sing-box-клиенты (SFI/SFA) |
| Риск | API libXray нестабилен (`Invoke` JSON v3), поддерживается только последний Xray | ежемесячные breaking changes формата конфига |

**Решение:** libXray. Решающий фактор — XHTTP как фолбэк и совместимость с серверной схемой без
конвертации. Фиксируется отдельным ADR клиента (ядро), пересмотр — если XHTTP уйдёт из схемы.
Ограничение libXray: в одном процессе нельзя загружать второй Go-рантайм, значит tun2socks
отдельной Go-библиотекой использовать нельзя — только встроенный `tun` inbound Xray.

### 5.3 Жизненный цикл туннеля (FSM)

```mermaid
stateDiagram-v2
  [*] --> Disconnected
  Disconnected --> Connecting: connect()/on-demand
  Connecting --> Connected: health-check OK
  Connecting --> Connecting: следующий транспорт (фолбэк)
  Connecting --> Failed: транспорты исчерпаны
  Failed --> Reconnecting: backoff
  Connected --> Degraded: обрывы потоков / health-check fail
  Degraded --> Connecting: смена транспорта
  Connected --> Reconnecting: смена сети / потеря туннеля
  Reconnecting --> Connecting: таймер
  Connected --> Disconnecting: disconnect()
  Reconnecting --> Disconnecting: disconnect()
  Failed --> Disconnected: disconnect()
  Disconnecting --> Disconnected
```

Правило kill switch: в `Connecting`, `Connected`, `Degraded`, `Reconnecting`, `Failed` (пока
пользователь не нажал «Отключить») интерфейс TUN остаётся поднятым с маршрутом по умолчанию —
трафик мимо туннеля не уходит.

### 5.4 Последовательность подключения с фолбэком

```mermaid
sequenceDiagram
  participant UI
  participant FSM as tunnel-state (KMP)
  participant T as Tunnel (VpnService/NE)
  participant X as libXray
  participant RU as ru.DOMAIN
  UI->>FSM: connect()
  FSM->>FSM: выбрать транспорт (last-good для текущей сети, иначе Reality)
  FSM->>T: start(config: Reality)
  T->>X: runXray(json)
  X->>RU: TLS Reality :443
  alt handshake OK
    T->>FSM: tunnel up
    FSM->>X: health-check (2 URL, ≥64 КБ)
    alt OK
      FSM->>UI: Connected
    else обрыв ~16 КБ / timeout
      FSM->>T: stop(); start(config: XHTTP)
      T->>X: runXray(json XHTTP)
      X->>RU: HTTPS XHTTP
      FSM->>UI: Connected (XHTTP) или Failed
    end
  else timeout 5 с
    FSM->>T: start(config: XHTTP)
  end
  FSM->>FSM: сохранить last-good(сеть, транспорт)
```

Перезапуск Xray при смене транспорта делается без опускания TUN-интерфейса (fd передаётся заново),
чтобы не терять kill switch и не показывать системный диалог.

## 6. Платформенные особенности

### 6.1 Android

- **minSdk 26 (Android 8.0).** Обоснование: `VpnService.Builder.setMetered`/`setUnderlyingNetworks` (API 22+),
  foreground service с уведомлением обязателен с 8.0; Always-on VPN «Block connections without VPN» — с 8.0;
  Quick Settings `TileService` — с 7.0; libXray требует API 21. Ниже 26 — ~1 % активных устройств, не
  стоит тестирования. targetSdk — текущий требуемый Google Play.
- `VpnService` + встроенный `tun` inbound libXray (fd от `Builder.establish()`); `protect()` для сокетов
  ядра — через Android-хук libXray (`protect` callback).
- Foreground service типа `specialUse`/`connectedDevice` по требованиям Play; уведомление с состоянием.
- Always-on VPN и lockdown через системные настройки; приложение объявляет
  `android.net.VpnService.SUPPORTS_ALWAYS_ON`.
- Per-app: `addDisallowedApplication` (список исключений) — режим по умолчанию; «только выбранные» — Later.
- `TileService` для быстрого включения; виджет — Later.
- Battery: запрос исключения из Doze не делаем; keepalive Xray ≤ 1 запрос/мин.
- Сборка: Gradle, AGP, AAB; libXray как `.aar` из CI (gomobile), версия пинится.

### 6.2 iOS

- **iOS 16+**: SwiftUI, `NetworkExtension` Packet Tunnel Provider (App Extension), App Group для
  обмена конфигом/логами/geo, Keychain access group.
- **Память NE ≈ 50 МБ** (недокументированный лимит jetsam, по данным Apple DTS для iOS 15–16; на новых
  версиях может меняться — обязательное тестирование на реальных устройствах). Меры:
  - в NE не грузить KMP-фреймворк; Swift-обвязка минимальна;
  - `geoip.dat` (18 МБ) и `geosite.dat` (74 МБ) из `russia-v2ray-rules-dat` целиком в NE не загружать:
    на этапе сборки/обновления вырезать только нужные категории (`ru`, `private`, `ru-available-only-inside`,
    `category-ru`) в компактные файлы ≤ 3 МБ (утилита в CI, обновление — в контейнерном приложении);
  - `GOGC` снижен, GC раз в секунду (встроено в libXray на iOS); буферы `tun` ограничены;
  - отключить лишние компоненты Xray (`stats` только по необходимости, без `api`, без логов `debug`);
  - mitigation при приближении к лимиту: NE сбрасывает кэш DNS и перезапускает ядро без опускания туннеля.
- On-Demand rules: `NEOnDemandRuleConnect` для любой сети (переключатель «Автоподключение»);
  `isOnDemandEnabled` синхронизируется с настройкой.
- `includeAllNetworks = true`, `excludeLocalNetworks = true` (kill switch, локальная сеть доступна);
  `enforceRoutes = true`. Известная цена `includeAllNetworks`: часть системных сервисов (AirDrop, hotspot)
  может деградировать — дать переключатель «Строгий kill switch».
- Сложность: геолокация/Wi-Fi SSID для last-good в разрезе сети требует разрешений; используем
  только тип сети (Wi-Fi/Cellular + carrier) без SSID на iOS.
- Дистрибуция: Apple Developer **Organization** account (для NE entitlements `packet-tunnel-provider`
  и публикации VPN-приложений требуется аккаунт организации), TestFlight как основной канал MVP.

### 6.3 macOS

- **macOS 13+**, тот же SwiftUI-код, что и iOS (общие модули), menu bar extra.
- Варианты расширения:
  - *App Extension (Packet Tunnel)*: только для App Store / Mac Catalyst-подобной дистрибуции, ограничен песочницей;
  - *System Extension (`NEPacketTunnelProvider` в `systemextension`)*: работает в Developer ID-сборках
    с нотаризацией, требует одобрения пользователя в System Settings при первом запуске.
  **Решение для MVP: System Extension + Developer ID + notarization** (не зависим от App Store, см. 10).
  Лимита памяти 50 МБ на macOS нет, но код общий с iOS — ограничения iOS соблюдаем.
- Автозапуск: Login Item + On-Demand.
- Универсальный бинарь (arm64 + x86_64); libXray xcframework с обеими архитектурами.

## 7. Интеграция с сервером (Remnawave)

Фактические параметры серверной части (см. `config/versions.env`): панель `remnawave/backend 3.4.5`, ноды `remnawave/node 3.4.2`,
Xray в образе 26.7.28, `SUB_PUBLIC_DOMAIN=sub.<DOMAIN>`, subscription-page на RU (`127.0.0.1:3010` за Caddy).
Сервер: Reality `dest 127.0.0.1:9443`, `xver 1`, `serverNames [ru.<DOMAIN>, sub.<DOMAIN>]`; участок RU -> FOREIGN
(Reality, SNI `foreign.<DOMAIN>`) клиента не касается, он ходит только на RU.

**Подписка.**
- URL: `https://sub.<DOMAIN>/<shortUuid>`. Форматы Remnawave 3.x (сверить со Swagger своей версии, см.
  runbook §2): по умолчанию — base64 список share-ссылок; JSON-форматы — по суффиксу (`/json`,
  `/v2ray-json`, `/singbox`, `/clash`) и/или по `User-Agent` (в панели настраивается маппинг UA → шаблон).
- Клиент запрашивает **Xray-JSON** (`/v2ray-json` или свой UA в маппинге панели) — полный Xray-конфиг
  с outbounds, что исключает ручную сборку из `vless://`. Фолбэк — парсинг `vless://` (libXray
  `convertShareLinksToXrayJson`). Клиент при этом **заменяет** inbounds, routing и dns на свои (из KMP),
  берёт из подписки только outbounds.
- Заголовки ответа: `profile-title`, `profile-update-interval` (часы), `subscription-userinfo`
  (`upload=…; download=…; total=…; expire=<unix>`), `announce`, `support-url`, `routing` (Happ-формат,
  Later). Клиент терпим к отсутствию любого из них.
- Ожидаемые профили в base64-подписке (не-Happ UA; Happ получает один `RU auto` с балансировщиком, ADR-009): `RU-Reality` (`vless`, `flow=xtls-rprx-vision`, `security=reality`,
  `sni=ru.<DOMAIN>`, `pbk=<...>`, `sid=<...>`, `fp=chrome`) и `RU-XHTTP` (`type=xhttp`, `mode=stream-one`,
  `path=<...>`, `host=ru.<DOMAIN>`, `security=tls|reality`). Классификация транспорта — по `type`/`security`,
  не по названию.
- Деградация: HTTP 404/403 → «Подписка отозвана»; 5xx/таймаут → кэш; `expire` в прошлом или
  `download+upload ≥ total` → UC-07.

**Что доработать на сервере (задачи devops-engineer, зависимости для клиента):**
1. Добавить в панели маппинг UA `<AppName>/*` → шаблон `XRAY_JSON`; проверить, что `/v2ray-json` отдаёт оба профиля.
2. Заполнить `profile-title`, `support-url`, `profile-update-interval=12`; проверить `subscription-userinfo`.
3. Включить CORS не нужно; но убедиться, что `sub.` отвечает без VPN из РФ (уже так по схеме).
4. Эталонный health-check URL на RU-стороне: `https://ru.<DOMAIN>/` (заглушка Caddy, 200) — уже есть;
   зарубежный эталон — крупный статический объект на CDN (выбор — открытый вопрос Q4).
5. Geo-файлы: публиковать на `sub.<DOMAIN>/geo/` компактные вырезки с SHA-256 (cron уже качает полные
   файлы на RU — добавить шаг вырезки) — чтобы клиент не ходил на GitHub из РФ.
6. Опционально: `routing`-заголовок в Happ-формате — для FR-045 (Later).
7. Опционально: хост-запись «XHTTP через TLS с валидным сертификатом ru.<DOMAIN>» — для сетей, где
   Reality режется (проверить, что оба inbound'а живы, runbook §6).

## 8. Безопасность и хранение секретов

- **Хранилище.** Android: `EncryptedSharedPreferences`/Tink с мастер-ключом в AndroidKeyStore
  (`setUserAuthenticationRequired=false`, StrongBox при наличии). iOS/macOS: Keychain, access group
  общий с NE, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (иначе On-Demand после перезагрузки
  не прочитает ключ), без iCloud-синхронизации (`kSecAttrSynchronizable=false`).
- **Что секрет:** URL подписки (содержит shortUuid), UUID пользователя, `pbk`, `sid`, `path` XHTTP,
  полный Xray-конфиг. Хранится только в шифрованном хранилище; в App Group передаётся конфиг,
  зашифрованный ключом из Keychain (файл в App Group читается NE после расшифровки).
- **Логи.** Единый `Redactor` в KMP: регулярные выражения для UUID v4, base64url ≥ 40 символов,
  `shortUuid`, IP пользователя; применяется до записи в файл, а не при экспорте. Уровень `debug` Xray
  включается только на экране диагностики на 10 минут.
- **Бэкап.** Android `allowBackup=false`, `dataExtractionRules` исключают хранилище; iOS —
  `isExcludedFromBackup` для файлов App Group.
- **Защита приложения.** Биометрия/PIN на открытие — Later. Скриншоты экрана с URL —
  `FLAG_SECURE` только на экране подписки.
- **Сеть.** Запрос подписки — только HTTPS с системными доверенными корнями; pinning не делаем
  (LE-сертификаты ротируются, блокировка домена требует быстрой смены). TLS к `sub.` идёт напрямую,
  не через чужие прокси.
- **Supply chain.** libXray собирается в своём CI из пина Xray-core (тег + sha), а не берётся готовым
  бинарём; SBOM артефакта; Dependabot/Renovate на Gradle/SPM.
- **Угрозы вне модели:** компрометация устройства (root/jailbreak), MITM на `sub.` при подмене
  корневого сертификата, атака на сервер.

## 9. Тестирование и критерии приёмки

**Уровни.** Unit (KMP: парсер подписки, генератор конфига, FSM, Redactor — покрытие ≥ 80 %);
интеграционные (Android instrumentation с реальным libXray против тестового Xray-сервера в Docker,
воспроизводящего Reality + XHTTP; iOS — XCTest на симуляторе с NE); e2e ручные на устройствах; стенд
с эмуляцией DPI (`tc`/`iptables` на промежуточном Linux: рвать TCP-поток после 16 КБ к зарубежным IP,
блокировать `:443` по SNI — воспроизводим «заморозку» и «белые списки»).

**Ключевые тест-кейсы (acceptance для MVP).**

| ID | Проверка | Критерий |
|----|----------|----------|
| TC-01 | Импорт по URL/QR/deep link | Оба профиля в списке, `profile-title` показан |
| TC-05 | `sub.` недоступен | Подключение с кэша; UI показывает дату последнего обновления |
| TC-10 | Подключение Reality на Wi-Fi | `Connected` ≤ 2 с медиана; внешний IP = FOREIGN; `https://2ip.ru` через туннель — IP FOREIGN (в режиме «всё через VPN») |
| TC-11 | Фолбэк: Reality-inbound на RU остановлен (runbook §6) | Авто-переход на XHTTP ≤ 15 с, без действий пользователя |
| TC-12 | Стенд «обрыв 16 КБ»: поток рвётся после 16 КБ на основном транспорте | Клиент детектирует `Degraded` и переключает транспорт; скачивание 100 МБ завершается |
| TC-13 | Скачивание 100 МБ через каждый транспорт | Без обрывов, скорость в NFR-005 |
| TC-14 | Мобильные операторы: 3 российских мобильных оператора (состав уточнить), LTE и 5G | Хотя бы один транспорт работает у каждого; результат фиксируется в `docs/qa/` по оператору |
| TC-15 | «Белые списки»: `https://ru.<DOMAIN>` открывается без VPN с мобильного; при эмуляции белого списка (разрешён только RU) туннель поднимается | Reality к RU-серверу проходит — каскад не требует зарубежных соединений с клиента |
| TC-20 | Смена Wi-Fi → LTE при `Connected`, kill switch включён | Переподключение ≤ 5 с; pcap на устройстве/роутере: ни одного пакета мимо туннеля |
| TC-21 | Перезагрузка устройства | Туннель поднят до разблокировки (Android Always-on) / после первой сети (iOS On-Demand) |
| TC-22 | Утечки: DNS leak test, IPv6 test через туннель | Резолвер — не оператора; IPv6 отсутствует или идёт через FOREIGN |
| TC-23 | «RU напрямую»: банковское приложение, Госуслуги, `2ip.ru` | RU-IP пользователя; зарубежный сайт — FOREIGN |
| TC-24 | Android per-app: банк в исключениях, VPN «всё через VPN» | Банк — домашний IP, браузер — FOREIGN |
| TC-30 | Экспорт лога после сессии с ошибками | `grep -E` по UUID/pbk/sid/shortUuid — 0 совпадений |
| TC-31 | iOS NE память: 30 мин видео 1080p + 50 вкладок | RSS ≤ 45 МБ, ноль перезапусков NE |
| TC-32 | Батарея: 8 ч idle с туннелем | ≤ 8 % расхода |
| TC-40 | Истёкшая подписка / лимит | Понятное сообщение, нет бесконечного реконнекта |
| TC-41 | Смена IP RU-сервера (runbook §5.1) с тем же доменом | Клиент переподключился после автообновления подписки без действий пользователя |

**Definition of Done релиза MVP:** все TC-xx зелёные на: Android 10 и 14 (два вендора), iPhone на
актуальной и предыдущей iOS, macOS 13 и текущая; TC-14 — минимум на двух операторах; отчёт в
`docs/qa/client-acceptance.md`.

## 10. CI/CD и релиз

По `docs/conventions.md` (trunk-based, Conventional Commits, GitHub Actions; мобильные — release-engineer):

- **Репозиторий:** monorepo `client/` с `shared/` (KMP), `android/`, `apple/` (Xcode workspace iOS+macOS),
  `core/` (скрипты сборки libXray, пин Xray-core), `tools/geo-trim/`.
- **PR (Linux-раннер):** ktlint/detekt, swiftlint (через контейнер — lint only), KMP unit-тесты (JVM),
  Android debug-сборка, проверка размера, `gitleaks`.
- **main (macOS-раннер):** сборка libXray xcframework из кэша (пересборка при смене пина), iOS/macOS
  сборка, XCTest, Android AAB; публикация beta: TestFlight internal, Play internal testing; macOS —
  нотаризованный `.dmg` как артефакт.
- **Тег `vX.Y.Z` (environment `prod`, ручной gate):** TestFlight external / Play draft; macOS
  Developer ID `.dmg` + Sparkle-фид (для обновлений вне App Store) на `sub.<DOMAIN>/dl/` или GitHub Releases.
- Автосабмит на review запрещён; без секретов сторов пайплайн остаётся зелёным (артефакты).
- Версионирование: SemVer приложения + отдельно отображаемая версия Xray-core и geo-файлов.
- Crash-репорты: без сторонних SDK; на iOS — системные MetricKit/crash logs, на Android — локальный
  сбор в файл с приложением к экспорту диагностики.

**Риски публикации (глубокий анализ — зависимость от legal-counsel, `docs/legal/risks.md`):**
- App Store: с марта 2026 Apple удаляет из RU-региона кастомные VPN-клиенты (Happ, v2RayTun, Streisand,
  V2Box); приложение частного круга с большой вероятностью не пройдёт RU-регион и может быть удалено.
  Для NE-entitlements и VPN-приложений требуется аккаунт организации (не Individual). План MVP:
  TestFlight (100 внутренних / до 10 000 внешних тестеров, сборка живёт 90 дней) + публикация в
  не-RU регионе как резерв; macOS — Developer ID без стора.
- Google Play: Роскомнадзор направляет блокирующие запросы и Google их исполняет для RU-региона;
  резерв — прямой APK с собственной проверкой обновлений (подпись, `sub.<DOMAIN>/dl/`).
- Все три канала публикации нужны одновременно, чтобы удаление из одного не оставило пользователей
  без обновлений.

## 11. Декомпозиция на этапы

Оценки — в «сессиях» агента (одна сессия ≈ 1 задача TDD-цикла, ~0.5 дня человека). Исполнители по
таблице ролей; детальные планы — `docs/architecture/plans/` после утверждения ТЗ.

| Этап | Эпик | Задачи (кратко) | Исполнитель | Оценка | Зависит от |
|------|------|-----------------|-------------|--------|------------|
| E0 | Решения и контракты | ADR клиента: ядро, дистрибуция Apple, контракт подписки (`api/subscription.md`), схема конфига Xray-клиента | system-architect | 3 | ТЗ принято |
| E0 | Серверная подготовка | п.1–5 раздела 7; тестовый Xray-стенд в Docker с DPI-эмуляцией | devops-engineer | 4 | E0 ADR |
| E1 | Ядро | CI-сборка libXray (.aar, .xcframework) из пина, smoke-тест `runXray` на обеих платформах, `geo-trim` утилита | devops-engineer + kmp-developer | 4 | E0 |
| E1 | KMP shared | модели; парсер подписки (JSON + vless://) + заголовки; генератор Xray-конфига (inbound tun, dns, routing-пресеты); FSM с фолбэком; secure-store expect/actual; Redactor/логгер | kmp-developer | 10 | E0 контракты |
| E2 | Android MVP | VpnService + tun fd + protect; Compose: онбординг/главный/профили/настройки/диагностика; Always-on, tile, per-app; QR; deep links | android-developer | 10 | E1 |
| E2 | iOS MVP | NE Packet Tunnel + App Group + Keychain; SwiftUI экраны (общие с macOS); On-Demand; kill switch; память NE в бюджете (TC-31) | ios-developer | 12 | E1 |
| E2 | macOS MVP | System Extension, Developer ID, notarization, menu bar, Sparkle | ios-developer | 5 | iOS NE |
| E3 | Качество | стенд DPI, TC-10…TC-41, операторы, отчёт | qa-automation | 6 | E2 |
| E3 | Релиз | пайплайны по разделу 10, TestFlight/Play internal, runbook клиента (`docs/ops/client-release.md`), обновление `docs/cx/client-guide.md` | release-engineer, cx-manager | 4 | E2 |
| E4 | Later | несколько подписок, routing из подписки, пауза, виджеты, биометрия | — | — | MVP |

Критический путь: E0 → libXray CI → KMP FSM/парсер → iOS NE (риск памяти) → QA на операторах.
Параллель: Android и iOS после E1; серверная подготовка — с первого дня.
Итого MVP ≈ 58 сессий; календарно при 2 параллельных исполнителях — 6–8 недель.

## 12. Риски

| # | Риск | Вероятность / влияние | Митигирование |
|---|------|-----------------------|---------------|
| R1 | NE на iOS превышает ~50 МБ с Go-рантаймом Xray + geo | Средняя / высокое | Вырезка geo, без KMP в NE, замеры с E1 (spike до начала E2 iOS); запасной план — sing-box-ядро только для Apple (ADR) |
| R2 | Reality режется у конкретного оператора, XHTTP деградирует | Высокая / среднее | Автофолбэк, last-good по сети; серверный резерв — XHTTP через TLS (раздел 7 п.7) |
| R3 | Удаление из App Store / Play, отказ в ревью | Высокая / высокое | TestFlight + Developer ID + APK; аккаунт организации; legal-counsel |
| R4 | libXray меняет API / отстаёт от Xray-core | Средняя / среднее | Пин версии в CI, собственная сборка, тонкая обёртка `Invoke` в одном модуле |
| R5 | Формат подписки Remnawave меняется при обновлении панели | Средняя / среднее | Контракт в `api/subscription.md`, контрактные тесты против стенда, два парсера (JSON + vless://) |
| R6 | Kill switch + `includeAllNetworks` ломает системные функции iOS | Средняя / низкое | Переключатель «строгий режим», документация в client-guide |
| R7 | Блокировка домена `sub.`/`ru.` | Низкая / высокое | Кэш подписки; смена домена через новую ссылку (runbook §5.1 п.8); запасной домен в подписке — Later |
| R8 | Утечка секретов через логи/скриншоты пользователей | Средняя / среднее | Redactor до записи, TC-30, маскирование URL |
| R9 | Два Go-рантайма в процессе (libXray + сторонняя Go-библиотека) → крэш | Низкая / высокое | Запрет в ревью; только встроенный tun Xray |
| R10 | Health-check или обновление geo создают заметный сетевой паттерн для DPI | Низкая / среднее | Эталонные URL — обычные HTTPS, редкие запросы, geo с `sub.` |

## 13. Открытые вопросы к заказчику

| # | Вопрос | Влияние на | Дефолт, если ответа нет |
|---|--------|------------|-------------------------|
| Q1 | Есть ли Apple Developer аккаунт **организации** (или готовность его оформить, нужен D-U-N-S)? Без него NE и TestFlight external недоступны | E2 iOS/macOS, раздел 10 | Старт с Individual для разработки, публикация блокирована |
| Q2 | Канал дистрибуции iOS для MVP: только TestFlight (90-дневные сборки, нужно переустанавливать) или сразу подача в не-RU регион App Store? | E3, R3 | TestFlight |
| Q3 | Какая версия Remnawave/subscription-page и доступен ли Xray-JSON формат с маппингом UA (сверить по Swagger через `ssh -L` к панели)? | Раздел 7, парсер | Два парсера, JSON приоритетен |
| Q4 | Эталонный зарубежный URL для health-check (≥ 64 КБ, стабильный, нейтральный) и допустимо ли ходить на него раз в подключение | FR-023, NFR-008 | Статический объект крупного CDN, выбор на E0 |
| Q5 | Нужен ли режим «только выбранные приложения через VPN» на Android в MVP или достаточно исключений? | FR-043 | Только исключения |
| Q6 | Поведение по умолчанию: «Всё через VPN» или «RU напрямую»? Второе удобнее для банков, но хуже для приватности и для сайтов, которые по geoip:ru недоступны из-за рубежа | FR-040 | «Всё через VPN», подсказка при первом запуске |
| Q7 | Блокировать IPv6 по умолчанию (проще, надёжнее) или проксировать через FOREIGN (нужна проверка IPv6 на FOREIGN)? | FR-051 | Блокировать |
| Q8 | Состав операторов для TC-14 и кто предоставит SIM/устройства | Раздел 9 | 2 оператора у заказчика |
| Q9 | Имя приложения, bundle id, URL-схема deep link, домен для Universal Links (должен отдавать `apple-app-site-association` — это `sub.<DOMAIN>` или отдельный?) | FR-003, CI | `sub.<DOMAIN>`, схема `<APP_SCHEME>` |
| Q10 | Нужен ли Windows/Linux-клиент в следующем порядке роста (влияет на выбор KMP vs Compose Multiplatform Desktop сейчас) | Архитектура | Нет, остаются сторонние клиенты |
| Q11 | Публиковать компактные geo-вырезки на `sub.<DOMAIN>/geo/` (нужна доработка cron на RU) или клиент качает полные файлы с GitHub (из РФ доступ нестабилен, 90 МБ) | FR-041, раздел 7 п.5 | Публиковать на `sub.` |
