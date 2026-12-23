# VPN-каскад: RU-мост -> FOREIGN-выход (Remnawave, VLESS Reality + XHTTP)

Установщик «под ключ» для двухузловой схемы: клиент подключается к серверу в России (мост), а трафик выходит в интернет из другой страны (выход). Российские сервисы открываются напрямую с телефона, остальной трафик идёт через выход. Управление - панель [Remnawave](https://docs.rw), клиентское приложение - Happ.

Проект не обещает обход конкретных блокировок и не заменяет оценку правовых рисков. Используйте в соответствии с законодательством вашей страны и условиями хостеров.

## Статус: установщик не проверялся на живой установке с нуля

Установщик написан по описанию и скриптам рабочей схемы, проходит `bash -n`, `shellcheck`, `--dry-run` и автономные проверки, но **end-to-end на двух чистых серверах не прогонялся**. Версии, под которые он писался, закреплены в [config/versions.env](config/versions.env) (панель 3.4.5, нода 3.4.2, subscription-page 8.0.0). Места, где форма API панели, файлы compose/env или поведение sshd восстановлены по описанию и требуют сверки, помечены `VERIFY` в коде; полный список с тем, что проверять и как, - в [docs/VERIFY.md](docs/VERIFY.md) (`grep -rn VERIFY .`). Наиболее вероятные точки сбоя: фазы `panel-bootstrap` и `panel-config` (тела запросов к API панели). Если фаза упала, пришлите её вывод (без секретов) в issue: это ожидаемый риск ранней версии, а не обязательно ваша ошибка.

## Схема

```
                 +------------------- RU-VPS (мост) --------------------+        +--------- FOREIGN-VPS (выход) -----------+
                 |  :443  Xray (remnanode)                              |        |  :443  Xray (remnanode)                 |
  Клиент         |    inbound ru-reality  (VLESS Reality Vision)        |  VLESS |    inbound foreign-bridge (Reality)     |
  (Happ)  ------>|    inbound ru-xhttp    (VLESS XHTTP за Caddy, TLS)   | Reality|                                         |---> Интернет
                 |    RU-сервисы -> DIRECT;  остальное -> to-foreign ----------->|                                         |
                 |  Caddy selfsteal (127.0.0.1:9443, :80 для ACME)      |        |  Caddy selfsteal (127.0.0.1:9443)       |
                 |    + сайт-заглушка, + sub.* -> страница подписки     |        |  Remnawave: панель 127.0.0.1:3000       |
                 |  subscription-page (127.0.0.1:3010)                  |        |  Postgres, Valkey, remnawave-proxy :3080|
                 |  sshd :22  <---- SSH-туннель (ADR-008) ----------------------- ru-nodeapi-tunnel -> API ноды RU          |
                 +------------------------------------------------------+        +-----------------------------------------+
                                                                                       ^
                                                                    вы: ssh -L 3080:127.0.0.1:3080 -> панель
```

Принципы:

- наружу открыты только 22, 80, 443; панель и её API не публикуются никогда;
- на 443 сам слушает Xray; «чужие» (сканеры, браузеры) получают через fallback обычный сайт с настоящим сертификатом;
- канал управления RU-нодой - SSH-туннель FOREIGN -> RU:22, он не зависит от Xray;
- страница подписки на RU ходит в панель через служебного VLESS-пользователя поверх того же каскада;
- два транспорта для клиентов: `RU Reality` (TCP) и `RU XHTTP` (TLS + XHTTP/h2);
- Happ получает один профиль `RU auto` (ADR-009): основной Reality+XHTTP+xmux, запасной XHTTP/TLS через Caddy, переключение балансировщиком Xray; остальные клиенты видят `RU Reality` и `RU XHTTP`.

## Быстрый старт

1. Закажите два чистых VPS (Debian 12+/Ubuntu 22.04+), создайте A-записи `ru.`, `sub.` -> RU, `foreign.` -> FOREIGN, добавьте свой SSH-ключ на оба. Подробно: [docs/server-setup.md](docs/server-setup.md).
2. Заполните конфигурацию:
   ```bash
   install -m 600 vpn.env.example vpn.env  # только при первой настройке
   $EDITOR vpn.env
   ```
3. Установите (с вашего ПК, по SSH):
   ```bash
   ./deploy.sh --dry-run   # посмотреть план
   ./deploy.sh
   ```
   Или вручную на серверах (режим 2): `sudo ./install.sh --role foreign` -> `sudo ./install.sh --role ru --bootstrap -` -> `sudo ./install.sh --role foreign --finalize -`.
4. В конце печатается ссылка подписки первого клиента. Вставьте её в Happ: [docs/client-guide.md](docs/client-guide.md).
5. Панель: `ssh -L 3080:127.0.0.1:3080 admin@FOREIGN_IP`, затем `http://localhost:3080`.

Установщик идемпотентен: упавшую фазу можно перезапустить, секреты не перегенерируются.

## Локальные настройки

Редактируйте `vpn.env`. В Git из файлов окружения хранятся только образец `vpn.env.example` и список версий `config/versions.env`. Для ручного хранения ключей и подписок используйте `secrets/`. Каталог `state/` обслуживает установщик. Git игнорирует оба каталога. [Как хранить и обновлять секреты](docs/secrets.md). При установке `deploy.sh` формирует серверный `vpn.env` из параметров установки. Локальные SSH-алиасы, дополнительные переменные и комментарии остаются на вашем компьютере.

## Документация

| Файл | О чём |
|---|---|
| [docs/server-setup.md](docs/server-setup.md) | пошаговое развёртывание, оба режима, что делать при ошибке фазы |
| [docs/client-guide.md](docs/client-guide.md) | инструкция для пользователей |
| [docs/VERIFY.md](docs/VERIFY.md) | что в установщике не проверено на живых серверах: что сверить, как, где в коде |
| [docs/runbook.md](docs/runbook.md) | эксплуатация: пользователи, обновления, бэкап, блокировка IP, диагностика |
| [docs/architecture/](docs/architecture/) | протокол, требования к клиенту, схемы |
| [docs/decisions/](docs/decisions/) | принятые архитектурные решения (ADR) |

## Состав репозитория

```
install.sh, deploy.sh   установщик: на сервере (режим 2) и с ПК (режим 1)
vpn.env.example         все параметры установки
config/versions.env     закреплённые версии образов
lib/common.sh           общие функции bash
lib/panel.py            настройка панели через API (python3, только stdlib)
templates/              compose, Caddyfile, профили Xray (envsubst-плейсхолдеры), systemd
site/                   сайт-заглушка selfsteal
scripts/                update-geo.sh, slim_geoip.py, verify.sh, add-user.sh, rw-backup.sh, link2xray.py
docs/                   документация
```

## Проверка

Для проверки кода без подключения к серверам выполните `python3 -I -m unittest discover -s tests` и `./deploy.sh --dry-run`.

После установки доступны следующие команды.

```bash
./scripts/verify.sh external              # HTTPS-ответы, подписка, тонкий geoip
sudo ./scripts/verify.sh foreign          # на зарубежном сервере
sudo ./scripts/verify.sh ru               # на российском сервере
./scripts/verify.sh external --chain      # прогон цепочки через локальный xray (docker)
```

## Лицензия

MIT, см. [LICENSE](LICENSE).
