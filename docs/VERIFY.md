# Что не проверено на живой установке (VERIFY)

Установщик не прогонялся целиком на двух чистых серверах. В коде такие места помечены комментарием `VERIFY`
(`grep -rn VERIFY install.sh lib scripts templates`). Версии, под которые писалось: [config/versions.env](../config/versions.env).
Доступ к спецификации API своей версии панели: `docker exec remnawave cat /opt/app/openapi.json`.

Если пункт подтвердился или не сошёлся, поправьте код и уберите пометку (или пришлите вывод фазы без секретов в issue).

## API панели (`lib/panel.py`) - наиболее вероятные точки сбоя

| # | Что | Где | Как проверить |
|---|---|---|---|
| 1 | Тело и ограничения пароля `POST /api/auth/register` (первый админ) | `lib/panel.py` (`admin_jwt`), фаза `panel-bootstrap` | `--phase panel-bootstrap`; при отказе скрипт выходит с кодом 10 и просит создать админа в UI (fallback рабочий). Сверить тело с openapi |
| 2 | Поле `pubKey` в ответе `GET /api/keygen` (ключ ноды) | `lib/panel.py` (`cmd_bootstrap`) | после `panel-bootstrap` в `state/secrets.env` есть `NODE_SECRET_KEY`, нода FOREIGN подключается |
| 3 | Форма тела `POST /api/tokens` (API-токены; показывается один раз) | `lib/panel.py` (`cmd_bootstrap`) | в `state/secrets.env` появились `RW_TOKEN` и `RW_SUBPAGE_TOKEN`; `GET /api/users` с токеном отдаёт 200 |
| 4 | `PATCH /api/internal-squads` (список inbound'ов squad) | `lib/panel.py` (`upsert_squad`), фаза `panel-config` | squads `bridge-only`, `ru-users` содержат нужные inbound'ы (UI -> Internal Squads) |
| 5 | Панель принимает hostname в `address` ноды (иначе откат на IP шлюза) | `lib/panel.py` (`upsert_node`), `templates/remnawave/docker-compose.yml.tpl:52` | ноды `FOREIGN-exit`, `RU-bridge` в UI имеют статус Online; при откате адреса выглядят как `172.22.0.1` / `172.22.1` (форма inet_aton) |
| 6 | Набор полей базового профиля Happ (`GlobalProxy`, `RemoteDNS*`, `FakeDNS`, `Geositeurl`, `ProxyIp`, `BlockSites`, `BlockIp`) | `lib/panel.py` (`happ_profile`) | заголовок `routing: happ://routing/onadd/...` в ответе подписки (`verify.sh` проверяет наличие); импорт в Happ без ошибок и применение правил на телефоне |
| 7 | Имена `profileTitle` / `profileUpdateInterval` в subscription-settings | `lib/panel.py` (`apply_subscription_settings`) | настройки подписки в UI показывают название и интервал; `curl -A Happ <ссылка> -D -` содержит соответствующие заголовки |
| 8 | В Xray `email` клиента = числовой id пользователя (правило `user` для `subapi`) | `lib/panel.py` (`cmd_configure`) | `docker logs remnanode` на FOREIGN показывает `email: <id>`; страница подписки отдаётся (`verify.sh ru`, канал `127.0.0.1:3081` = 200) |
| 9 | `activeInbounds` для dokodemo-door inbound'а `sub-api` | `lib/panel.py` (`cmd_configure`) | ссылка `https://sub.../<shortUuid>` отдаёт страницу; если нет - в UI у ноды `RU-bridge` включить inbound `sub-api` |
| 10 | Значения `securityLayer` / `alpn` у хостов | `lib/panel.py` (`cmd_configure`) | хосты `RU Reality` / `RU XHTTP` созданы; клиент подключается обоими; при 400 установщик повторяет без необязательных полей |
| 10a | RU auto (ADR-009): шаблон `ru-auto` (POST только name/type, содержимое PATCH-ем), хосты `RU auto`/`RU RX`/`RU XHTTP fb`, поле `excludeFromSubscriptionTypes`, правило ответа `Happ (ADR-009)`, inbound `ru-rx` в `activeInbounds` ноды RU, `xhttpExtraParams.xmux` | `lib/panel.py` (`ensure_ru_auto_template`, `*_host_body`, `with_happ_rule`) | Happ UA получает один Xray-JSON (`verify.sh external`), curl UA - две ссылки; импорт в Happ показывает один профиль; на телефоне работает на Wi-Fi и мобильном; при 400 на хосте установщик повторяет без `host`. Чистые функции покрыты `tests/test_panel.py`, живая панель не проверялась |

## Шаблоны и окружение

| # | Что | Где | Как проверить |
|---|---|---|---|
| 11 | `.env` панели восстановлен по описанию, а не по `.env.sample` нужной версии | `templates/remnawave/env.tpl:1` | сравнить с `.env.sample` из репозитория backend по тегу `RW_PANEL_VERSION`; панель стартует (`docker logs remnawave`) |
| 12 | compose панели восстановлен по официальному `docker-compose-prod.yml` + правки | `templates/remnawave/docker-compose.yml.tpl:1` | `diff` с официальным файлом по тегу версии; `docker compose config` без ошибок |
| 13 | Каталог данных postgres 18 (`/var/lib/postgresql`, в 17 и ниже `/var/lib/postgresql/data`) | `templates/remnawave/docker-compose.yml.tpl:21` | после перезапуска контейнера БД данные сохраняются (`docker compose down && up -d`, пользователь на месте); том не пуст |
| 14 | Имена переменных subscription-page 8.0.0 (`REMNAWAVE_PANEL_URL`, `REMNAWAVE_API_TOKEN`, `APP_PORT`) | `install.sh:478`, фаза `subpage` | `docker logs remnawave-subscription-page`; сверить с README образа |
| 15 | До `panel-config` на `127.0.0.1:3081` никто не слушает, контейнер sub-page может перезапускаться | `install.sh:481` | штатно; после `panel-config` `ss -ltn \| grep 3081` и `verify.sh ru` зелёные |
| 16 | sshd пускает `ssh -N` (проброс) пользователю с `nologin` и паролем `*`, ограничения `restrict,port-forwarding,permitopen` | `install.sh:438`, фаза `ru-user` | на FOREIGN `docker logs ru-nodeapi-tunnel` без ошибок, `ss -ltn \| grep 2223`; на RU `journalctl -u ssh` не содержит отказов для пользователя туннеля |
| 17 | Основной источник geo (GitHub releases) из РФ, запасное зеркало jsDelivr | `scripts/update-geo.sh:34` | `sudo /usr/local/bin/update-geo.sh` на RU скачивает оба файла (> 1 МБ); `tail /var/log/update-geo.log` |

## Не помечено в коде, но тоже не прогонялось

- Фазы `base` (ufw, укрепление ssh), `tunnel`, `verify` целиком на реальных серверах.
- Восстановление из бэкапа по [runbook.md](runbook.md#4-бэкап-бд-панели) на чистом сервере.
- Еженедельный отложенный рестарт ноды после обновления geo (`update-geo.sh --restart-if-pending`): логика проверена только чтением и `bash -n`.
- Переносимость на Debian 12 / Ubuntu 22.04+ проверена чтением кода, не запуском.
