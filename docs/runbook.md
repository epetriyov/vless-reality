# Runbook администратора VPN

Схема: клиент -> VLESS Reality / XHTTP -> RU (мост, `ru.example.com`) -> VLESS Reality -> FOREIGN (выход, `foreign.example.com`).
Remnawave: панель на FOREIGN (контейнер слушает только `127.0.0.1:3000`; доступ - через `remnawave-proxy` на `127.0.0.1:3080`), ноды на RU и FOREIGN, Caddy selfsteal на обоих.
Подписка: `https://sub.example.com/<token>` (страница подписки на RU). Параметры установки: `vpn.env`, версии образов: `config/versions.env`, сгенерированные секреты: `state/secrets.env` (на ПК админа при `deploy.sh`, на FOREIGN при `install.sh`). Порядок хранения и обновления описан в [памятке администратора](secrets.md).

Пути на серверах (по умолчанию установщика): FOREIGN панель `/opt/remnawave` (+ `/opt/remnawave/proxy`), FOREIGN нода `/opt/remnanode`; RU нода `/opt/remnanode`, Caddy `/opt/selfsteal`, sub-page `/opt/subscription-page`. Если у вас иначе, ориентируйтесь на `templates/`.

Команды ниже: `FOREIGN` и `RU` — ваши ssh-цели из `vpn.env` (`FOREIGN_SSH`, `RU_SSH`).

## 1. Доступ к панели

```
ssh -L 3080:127.0.0.1:3080 FOREIGN
# затем в браузере: http://localhost:3080
```

Порт 3080 - это Caddy `remnawave-proxy`, он добавляет заголовок `X-Forwarded-Proto: https`; без него панель на прямом `:3000` отвечает отказом. Safari не принимает Secure-куки на `http://localhost`: `ssh -L 3443:127.0.0.1:3443 FOREIGN` и `https://localhost:3443` (самоподписанный сертификат). Панель наружу не опубликована, не открывать порты 3000/3080/3443 в firewall. Логин и пароль админа (`PANEL_ADMIN_USER`) храните в менеджере паролей. При потере пароля восстановление через CLI панели (см. документацию Remnawave).

## 2. Пользователи

### Через UI
- Добавить: Users -> Create -> username, срок (Expire date), лимит трафика (Traffic limit) и стратегия сброса (день/неделя/месяц/без сброса), Internal Squad (какие inbound'ы доступны). Ссылка подписки: `https://sub.example.com/<shortUuid>`.
- Для частного сервиса без оплаты удобно ставить срок далеко вперёд (2099-01-01). Истёкший пользователь получает в подписке заглушки «Subscription expired» вместо серверов, а Happ заодно пишет «Ошибка загрузки гео файлов».
- Отключить: карточка пользователя -> Disable (или Delete). Подключённая сессия оборвётся после синхронизации с нодами (до минуты).
- Исчерпанные лимит или срок переводят пользователя в статус LIMITED/EXPIRED автоматически.
- Не удалять и не отключать служебного пользователя `subapi` (см. ADR-004) и клиентов squad `bridge-only`: подписки перестанут отдаваться.

### Через API
Токен API: UI -> Settings -> API Tokens (показывается один раз), храните в `state/secrets.env` (`RW_TOKEN`). Точные пути и поля сверяйте со Swagger своей версии панели (HTTP-доки выключены): `ssh FOREIGN docker exec remnawave cat /opt/app/openapi.json`.

```
export P=http://127.0.0.1:3080 ; export T=$(. state/secrets.env; echo $RW_TOKEN)
curl -s -H "Authorization: Bearer $T" $P/api/users | jq '.response.users[] | {username,status,uuid}'
curl -s -X POST -H "Authorization: Bearer $T" -H 'Content-Type: application/json' $P/api/users \
  -d '{"username":"name","expireAt":"2027-01-01T00:00:00Z","trafficLimitBytes":107374182400,"trafficLimitStrategy":"MONTH"}'
curl -s -X POST -H "Authorization: Bearer $T" $P/api/users/<uuid>/actions/disable
curl -s -X POST -H "Authorization: Bearer $T" $P/api/users/<uuid>/actions/enable
```
Панель отвечает только на запросы с `X-Forwarded-Proto: https` (и `X-Forwarded-For`). Через Caddy `remnawave-proxy` на FOREIGN (`127.0.0.1:3080`) заголовки добавляются сами, поэтому команды выше выполняйте на FOREIGN (`ssh FOREIGN`), либо с ПК через туннель: `ssh -fN -L 3080:127.0.0.1:3080 FOREIGN` и `P=http://127.0.0.1:3080`. На прямой `127.0.0.1:3000` заголовки нужно добавлять вручную.

### Токены API и sub-page
- Отзыв/выпуск API-токена: UI -> Settings -> API Tokens. Выпустить новый, записать в `state/secrets.env` на FOREIGN (`RW_TOKEN`), проверить `GET /api/users`, затем удалить старый (UI или `DELETE /api/tokens/{uuid}`). При утечке сначала отозвать, потом выпускать.
- Токен sub-page (`RW_SUBPAGE_TOKEN`, `/opt/subscription-page/.env`) выдаётся со сроком; запишите дату истечения. За две недели до неё: выпустить новый, обновить `RW_SUBPAGE_TOKEN` на FOREIGN и RU в `state/secrets.env`, выполнить на RU `sudo ./install.sh --role ru --phase subpage`, проверить подписку и отозвать старый. Иначе страницы подписки перестанут отдаваться.

## 3. Обновления

Версии закреплены в `config/versions.env`. Обновлять осознанно, по одному компоненту:

1. Прочитать release notes (панель, нода, Xray).
2. Бэкап БД (раздел 4).
3. Поправить версию в `config/versions.env` и повторить нужную фазу установщика (идемпотентно):
   - с ПК админа: `./deploy.sh foreign-panel` (панель и нода FOREIGN), `./deploy.sh ru` (нода RU, Caddy, sub-page);
   - на сервере точечно, без повторного шага целиком (полный `--role foreign` заново печатает RU_BOOTSTRAP с секретами в терминал): FOREIGN - `sudo ./install.sh --role foreign --phase panel` (панель) и/или `--phase node` (нода); RU - `sudo ./install.sh --role ru --bootstrap-file <файл с RU_BOOTSTRAP> --phase node` (или `--phase selfsteal`, `--phase subpage`). RU_BOOTSTRAP читается из файла/stdin (`--bootstrap -`), а не из аргумента.
   Вручную, если нужно обновить один контейнер: `cd <каталог> && docker compose pull && docker compose up -d`.
4. Проверить: `./deploy.sh verify` (или `scripts/verify.sh`), UI, статус нод Online, подключение клиентом, `docker compose logs --tail 50`.
5. Откат: вернуть прежнюю версию в `versions.env`, повторить фазу (при миграциях БД: восстановить дамп).

Порядок: сначала панель, потом ноды (панель обычно совместима с чуть более старыми нодами, обратное не гарантировано). Сначала FOREIGN, затем RU, чтобы не отключить обоих сразу.

- **Xray:** не ниже v26.3.27. Версия ядра идёт в составе образа ноды. Проверка: `docker exec remnanode xray version`.
- **Геофайлы** (runetfreedom/russia-v2ray-rules-dat): скачиваются cron каждые 12 ч на RU (`/usr/local/bin/update-geo.sh`, `/etc/cron.d/update-geo`, лог `/var/log/update-geo.log`). Скрипт заменяет файлы только при реальном изменении содержимого и **не перезапускает ноду** (рестарт обрывает клиентские сессии): он пишет в лог «файлы изменились; remnanode НЕ перезапущен» и ставит метку `/opt/remnanode/geo/.pending-restart`. Новые geo применяются отдельным cron раз в неделю (вс 01:17 UTC, ночью): `update-geo.sh --restart-if-pending` перезапускает ноду, только если метка есть и нода стартовала раньше неё; в логе пишется «remnanode перезапущен». Применить сразу (с обрывом сессий): `ssh RU 'sudo /usr/local/bin/update-geo.sh --restart-if-pending'` или `sudo GEO_RESTART=1 /usr/local/bin/update-geo.sh`. Если скачивание сломалось, старые файлы остаются; проверять дату: `ls -l /opt/remnanode/geo`.
- **Тонкий geoip для клиентов** (ADR-005): `scripts/slim_geoip.py` через cron на RU (через 30 минут после update-geo), источник `/opt/remnanode/geo/geoip.dat`, запись атомарная. В RU сохраняются IPv4-сети с длиной префикса до /22 включительно. Флаг `--full` отключает это ограничение и возвращает IPv6. Раздаётся Caddy по `https://sub.example.com/<GEO_TOKEN>/geoip.dat`, остальные пути дают 404.
- **ОС:** unattended-upgrades (security). Проверка: `systemctl status unattended-upgrades`, `/var/log/unattended-upgrades/`. При обновлении ядра нужна плановая перезагрузка: по одному серверу, FOREIGN и RU не одновременно.
- **sub-page:** тег образа в `config/versions.env` (`RW_SUBPAGE_VERSION`), затем фаза `ru`. Совместимость с панелью проверять по `curl -A Happ https://sub.example.com/<shortUuid>`.

## 4. Бэкап БД панели

Закрывает риск «ключи Reality живут только в БД панели». Таймер ставится установщиком на FOREIGN всегда (фаза `node`). С публичным ключом age в `vpn.env` (`BACKUP_AGE_PUBKEY`) архив шифруется; **без ключа** это обычный tar с секретами панели (права 600, каталог 700): установщик предупреждает об этом при установке.

**Что, куда, когда** (источник истины - `scripts/rw-backup.sh`).
- FOREIGN: `/usr/local/sbin/rw-backup.sh`, systemd `rw-backup.timer` ежедневно 03:30 (`Persistent=true`), юнит `rw-backup.service`, настройка в `/etc/default/rw-backup`.
- Содержимое архива: `db.dump` (`pg_dump -Fc` БД из контейнера `remnawave-db`), `panel.env` (`/opt/remnawave/.env`), `node.env` (`/opt/remnanode/.env`). Промежуточные файлы только в `/dev/shm`, удаляются trap'ом.
- Локально на FOREIGN: `/var/backups/remnawave/rw-YYYYmmdd-HHMM.tar.age` (с ключом) или `rw-YYYYmmdd-HHMM.tar` (без), права 600, хранение 14 дней.
- Перед любым обновлением панели: `sudo systemctl start rw-backup.service` на FOREIGN; статус: `systemctl status rw-backup.service`, `systemctl list-timers rw-backup.timer`.
- **Офсайт-копия установщиком не настраивается.** Бэкап лежит на том же сервере, что и панель: при потере FOREIGN он потерян вместе с ней. Периодически забирайте файлы к себе (например, `scp FOREIGN:/var/backups/remnawave/rw-*.tar.age .`) или настройте доставку на другой хост самостоятельно. Алертов на неудачный или устаревший бэкап нет: проверяйте `systemctl status rw-backup`. Сертификаты Caddy в бэкап не входят (перевыпускаются).

**Ключ.** Приватный ключ age хранится только у оператора (менеджер паролей, ПК), на серверах его нет. Потеря ключа = бэкапы нечитаемы.

**Проверка восстановления** (раз в квартал и после смены версии postgres):
```
scp FOREIGN:/var/backups/remnawave/rw-<дата>.tar.age b.age
age -d -i secrets/backup-age.key -o b.tar b.age && mkdir b && tar -xf b.tar -C b      # db.dump, panel.env, node.env
# на любой машине с docker: временный postgres той же версии, что RW_POSTGRES_VERSION
docker run -d --name pgtest --network none -e POSTGRES_PASSWORD=x postgres:<RW_POSTGRES_VERSION>
docker cp b/db.dump pgtest:/d.dump
docker exec pgtest pg_restore -U postgres -d postgres --no-owner /d.dump
docker exec pgtest psql -U postgres -d postgres -c 'select count(*) from users'
docker rm -f pgtest
```

**Восстановление на новый FOREIGN с нуля.** Порядок важен: панель не должна успеть создать нового администратора и новые секреты в пустой БД.
1. Новый хост: Debian/Ubuntu, `FOREIGN_IP`/`FOREIGN_SSH` в `vpn.env`, DNS `foreign.example.com` на новый IP (если IP меняется, см. 5.2).
2. Расшифровать свежий архив на ПК и распаковать (`db.dump`, `panel.env`, `node.env`).
3. `./deploy.sh base`.
4. Восстановить `state/secrets.env`: положить свою копию (из менеджера паролей) в `/opt/vpn-installer/state/secrets.env` на FOREIGN (`chmod 600`, `chmod 700` каталогу `state`; `deploy.sh` каталог `state/` на сервер не копирует). Если копии нет, создайте файл вручную из `panel.env` (`APP_SECRET`, `POSTGRES_PASSWORD`, `METRICS_PASS`, `WEBHOOK_SECRET_HEADER`, формат `KEY='значение'`) и `node.env` (`NODE_SECRET_KEY`); остальные секреты (Reality, токены) установщик создаст заново, а `panel-config` применит их к профилям (клиентам придётся обновить подписку).
5. На FOREIGN: `sudo ./install.sh --role foreign --phase secrets` (существующие значения не перегенерируются), затем `--phase selfsteal`, `--phase panel` (поднимет панель с пустой БД, но с прежними `APP_SECRET`/`POSTGRES_PASSWORD`; **фазу `panel-bootstrap` не запускать**: администратор придёт из дампа).
6. `docker stop remnawave`, затем восстановление в БД: `docker exec -i remnawave-db sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --no-owner' < db.dump`, затем `docker start remnawave`.
7. `sudo ./install.sh --role foreign --phase node` (нода FOREIGN и таймер бэкапа). Версии образов те же, что в `config/versions.env`.
8. Новый ключ SSH-туннеля создан фазой `secrets`: пересоздайте связь с RU - `./deploy.sh ru` (заново ставит ключ в `authorized_keys` RU), `./deploy.sh tunnel`, `./deploy.sh panel-config`, `./deploy.sh verify`. Режим 2: `sudo ./install.sh --role foreign --phase emit-bootstrap`, на RU `sudo ./install.sh --role ru --bootstrap - --phase ru-user`, затем шаг 3 на FOREIGN.
9. Проверить: логин в панель, ноды Online, подписка отдаётся, клиент через RU -> FOREIGN ходит.

Известные пробелы: нет алерта на неудачный или устаревший бэкап; процедура восстановления на чистом сервере в этом виде не прогонялась на живой установке (см. [VERIFY.md](VERIFY.md)).

## 5. Блокировка IP

Признаки: клиенты не подключаются, а сервер жив (`ssh` работает). Проверить из РФ и из-за рубежа (например, `nc -vz <ip> 443` с обеих сторон), чтобы отличить блокировку от сбоя.

### 5.1 Заблокирован RU IP (мост)
Пока мост недоступен, у пользователей не работает VPN, но российские сайты открываются: они идут напрямую (профиль Happ `RU direct`).
Держите низкий TTL A-записей `ru` и `sub` (30-300 с): от него зависит, как быстро клиенты увидят новый IP.

**А. Основной путь: новый IP на том же VPS (минуты).** Подходит, если заблокирован только адрес, а хостер и аккаунт в порядке.
1. У хостера добавить к серверу новый публичный IPv4. Проверить, что он поднят: `ssh RU 'ip -4 addr'` (иначе прописать в сетевой конфигурации).
2. DNS: A-записи `ru` и `sub` -> новый IP. Обновить `RU_IP` в `vpn.env` (и `HostName` ssh-цели `RU_SSH`, если задана по IP).
3. Проверка из РФ: `nc -vz <новый IP> 443`; `curl -s -o /dev/null -w '%{http_code}' https://ru.example.com` -> 200; `curl -A Happ https://sub.example.com/<shortUuid>` -> 200.
4. Панель ходит к ноде через SSH-туннель FOREIGN -> RU (ADR-008): контейнеру туннеля нужен новый адрес RU (`RU_IP` из `vpn.env`) и обновлённый `known_hosts` для нового IP при смене хоста; перезапустить фазу `./deploy.sh tunnel`.
5. Если вы сами настроили доставку бэкапов на RU (установщик этого не делает), обновить адрес в своей настройке. `from="<FOREIGN_IP>"` в ключе туннеля на RU не меняется (меняется только RU).
6. Отвязать старый IP. Xray и Caddy слушают все адреса, сертификаты выданы на имена, ufw привязан к IP FOREIGN, так что на сервере больше ничего не меняется.
7. Пользователям: обновить подписку (⟳), ссылка прежняя. Проверить цепочку (раздел 6) и с телефона.

**Б. Запасной путь: новый VPS.** Нужен, если заблокирована подсеть или весь хостер, хостер отказывает в обслуживании или не даёт сменить IP.
1. Новый VPS (Debian 12+/Ubuntu 22.04+) у любого хостера. Новый IP и ssh-цель -> `vpn.env` (`RU_IP`, `RU_SSH`). Сразу A-записи `ru` и `sub` на новый IP: без них Caddy не выпустит сертификаты.
2. Повторить фазы RU: `./deploy.sh base`, `./deploy.sh ru`, `./deploy.sh tunnel`, `./deploy.sh panel-config` (нода регистрируется в панели, профили и хосты применяются заново). Режим 2: `sudo ./install.sh --role ru --bootstrap -` на новом RU и `sudo ./install.sh --role foreign --finalize -` на FOREIGN (строки через stdin или `--bootstrap-file`/`--finalize-file`).
3. Если вы вручную настраивали копирование бэкапов на RU (установщик этого не делает), настройте его заново. Старые копии забрать со старого VPS, пока он доступен.
4. Проверить цепочку (раздел 6) и с телефона, затем удалить старый VPS.

**В. Заблокирован домен (SNI `ru.`/`sub.`).** Новый домен: A-записи, `DOMAIN` и хосты в `vpn.env`, повторный `./deploy.sh all` (serverNames профиля `ru-bridge`, хосты в панели, `SUB_PUBLIC_DOMAIN`, Caddyfile). Старая ссылка подписки не работает: новую нужно разослать пользователям по внешнему каналу (мессенджер). Канал заведите заранее.

### 5.2 Заблокирован FOREIGN IP
1. Заказать новый VPS в FOREIGN (или смену IP). Обновить `FOREIGN_IP` и `FOREIGN_SSH` в `vpn.env`.
2. Если на FOREIGN стоит панель: сначала вытянуть свежий дамп БД (раздел 4), развернуть панель и ноду на новом VPS, восстановить БД. Иначе только ноду.
3. Обновить A-запись `foreign.example.com` на новый IP.
4. Если ключи Reality выхода менять не нужно, они восстановятся из БД. Если выход перевыпускается: новая пара (`xray x25519`) и shortId в профиле `foreign-exit`.
5. На RU обновить outbound `to-foreign` (адрес/SNI/publicKey/shortId) в профиле `ru-bridge` (UI -> Config Profiles). Применить и убедиться, что нода RU Online. Обновить на RU `from="<FOREIGN_IP>"` и публичный ключ туннеля в `authorized_keys` пользователя туннеля: это делает фаза `ru-user` (`./deploy.sh ru`, или `sudo ./install.sh --role ru --bootstrap - --phase ru-user`); затем `./deploy.sh tunnel` (на FOREIGN).
6. Проверить цепочку (раздел 6). Старый FOREIGN выключить.

## 6. Диагностика

Быстрая проверка: `./deploy.sh verify` или `scripts/verify.sh`. Что проверяется: HTTPS-ответы `ru.`/`foreign.`/`sub.` (200 на корне, 404 на случайных путях), тонкий geoip по токену (и 404 без токена), подписка (ровно 2 строки `vless://`, заголовок `routing`), на серверах (`foreign`/`ru`) ufw, sshd, контейнеры, слушающие порты, туннель, сертификат FOREIGN, статус нод. С флагом `--chain` поднимается локальный xray и для `RU Reality` и `RU XHTTP` проверяются `generate_204` и внешний IP (должен быть `FOREIGN_IP`). **Не** проверяются автоматически: нагрузка (загрузка файла), число TLS-соединений на мосту, поведение на мобильном интернете: это ручные проверки, см. ниже.

Логи:
- Нода: `docker logs --tail 100 remnanode` (логи Xray идут в stdout контейнера).
- Caddy: RU `docker logs --tail 100 caddy-selfsteal` (access-лог ошибок: `/opt/selfsteal/logs/`); FOREIGN панель-прокси `remnawave-proxy`.
- Панель: `cd /opt/remnawave && docker compose logs --tail 100` на FOREIGN (контейнеры `remnawave`, `remnawave-db`).
- Система: `journalctl -p err -n 50`, `df -h`, `free -m`, `ss -ltnp`.

Проверка цепочки через локальный socks (на клиенте с запущенным v2rayN/Throne или тестовом Xray с socks-inbound на `127.0.0.1:<порт>`):
```
curl -s --socks5-hostname 127.0.0.1:<порт> https://ifconfig.me       # должен показать IP FOREIGN
curl -s --socks5-hostname 127.0.0.1:<порт> -o /dev/null -w '%{http_code} %{time_total}\n' https://example.org
curl -s -o /dev/null -w '%{http_code}\n' https://ru.example.com      # заглушка Caddy отвечает
curl -s -o /dev/null -w '%{http_code}\n' https://sub.example.com
```
- IP не FOREIGN, а RU: проверить правила маршрутизации на RU, свежесть геофайлов.
- Таймаут: смотреть логи ноды RU (дошёл ли коннект), затем FOREIGN; `nc -vz foreign.example.com 443` с RU.
- Сертификаты: `echo | openssl s_client -connect ru.example.com:443 -servername ru.example.com 2>/dev/null | openssl x509 -noout -dates`.
- Reality не работает у оператора: см. «Не работает на сотовой» ниже. После любых правок пройти клиентом оба профиля и проверить RU-сайт и зарубежный сайт.

### Подписка и канал sub-page
- Сборка подписки: `https://sub.example.com/<shortUuid>` -> Caddy RU (SNI `sub.*` приходит через fallback Reality `ru-reality`) -> `127.0.0.1:3010` (контейнер subscription-page, host-сеть, порт 3010 закрыт в ufw).
- Панель на FOREIGN слушает только loopback; sub-page ходит в неё через Xray (ADR-004): `sub-page -> 127.0.0.1:3081` (inbound `sub-api` в `ru-bridge`) -> outbound `to-foreign-subapi` (Reality, служебный пользователь `subapi`) -> на FOREIGN правило `user` + `127.0.0.1:3080` -> outbound `PANEL-LOCAL` -> Caddy `remnawave-proxy`.
- Диагностика: `ssh RU 'curl -s -o /dev/null -w %{http_code} -H "X-Forwarded-Proto: https" http://127.0.0.1:3081/api/auth/status'` (ждём 200); `docker logs --tail 50 remnawave-subscription-page`. Не 200: проверить, что ноды RU и FOREIGN живы, а профили `ru-bridge` и `foreign-exit` содержат `sub-api` и `PANEL-LOCAL`.
- Если канал `to-foreign` упал, подписки перестают отдаваться вместе с VPN (единая точка отказа, минус ADR-004).
- В Xray правило `user` сопоставляется с числовым id пользователя Remnawave (`email: <id>` в access-логе FOREIGN), а не с username. При обновлении панели проверять по логу.

### Не работает на сотовой при рабочем Wi-Fi (ADR-007)
Симптом: на Wi-Fi VPN работает, на мобильном интернете нет, при этом Xray на RU жив.
1. Диагностика на мосту во время попытки подключения с телефона: `ss -tni '( sport = :443 )'` (на RU). Соединение от IP оператора с `Recv-Q`/`bytes_received` около 1288 (ClientHello) и `bytes_sent:0` — заморозка ClientHello DPI, а не поломка сервера.
2. Временная мера (клиенты кроме Happ; у Happ профиль `RU auto` переключается сам, см. раздел «RU auto» ниже): сменить fingerprint хоста `RU Reality` (firefox <-> chrome/ios) в панели; помогает на часы. Перед правкой хостов сохранить `GET /api/hosts`.
3. Постоянная: на мобильном интернете выбрать сервер `RU XHTTP` (в Happ - ничего не делать, `RU auto`) (обычный TLS + XHTTP, мало соединений).
4. Проверка XHTTP отдельно: `scripts/verify.sh external --chain` (прогон `RU Reality` и `RU XHTTP` из base64-подписки через локальный xray: `generate_204` и внешний IP). Нагрузку и число TLS-соединений скрипт не проверяет: вручную во время загрузки большого файла через XHTTP смотрите на RU `ss -tn state established '( sport = :443 )' | wc -l` (XHTTP должен держать единицы соединений, а не десятки).
5. XHTTP не работает, Reality работает: сертификат Caddy (см. выше), `docker logs --tail 50 caddy-selfsteal`, `RU_XHTTP_PATH` в `/opt/selfsteal/.env` совпадает с path хоста. Смена `.env` требует `cd /opt/selfsteal && docker compose up -d --force-recreate caddy` (restart не перечитывает env_file).
6. Нода RU `connected=false`: см. «API RU-ноды» ниже.

### API RU-ноды (ADR-008)
Панель ходит к RU-ноде через SSH-туннель (контейнер `ru-nodeapi-tunnel` на FOREIGN, `172.22.0.1:2223` -> RU `127.0.0.1:2222`), а не через Xray: рестарт ноды или перезагрузка RU панель не отрезают.
- Нода не connected: `ssh FOREIGN docker logs --tail 20 ru-nodeapi-tunnel`; `ss -ltn | grep 2223` на FOREIGN; перезапуск: `./deploy.sh tunnel` или `docker restart ru-nodeapi-tunnel`.
- `Host key verification failed` в логе: изменился host key RU (переустановка). Обновите `known_hosts` туннеля (`./deploy.sh tunnel`).
- Аварийно, если туннель не поднимается: на RU временно `ufw allow from <FOREIGN_IP> to any port 2222 proto tcp`, в панели адрес ноды `<RU_IP>:2222`; после восстановления вернуть туннель и закрыть порт.

### Заглушка (selfsteal) на ru.* и sub.*
Сайт-заглушка нейтральной «компании» (`site/`): на RU `/opt/selfsteal/html/`, Caddyfile из `templates/`. Неизвестные пути на `ru.*` и `sub.*` и любые ошибки Caddy (включая 502 от sub-page на случайных путях) отдают `404.html` со статусом 404. В sub-page проксируются только `/<shortUuid>[/...]`, `/assets/*`, `/locales/*` и статика. Страница подписки грузит ассеты только с session-cookie; отдельный curl по `/assets/...` без cookie даёт 404 — это штатно. Править: изменить `site/` или шаблон Caddyfile, повторить фазу `ru`; перед рестартом проверка `caddy validate`.

## Профиль маршрутизации Happ
Заголовок `routing` в Subscription settings -> customResponseHeaders. Профиль `RU direct`: напрямую с устройства идёт любой `.ru`, кроме `*.example.com` (regexp: в Happ Direct важнее Proxy, а панель без VPN недоступна), `.рф`, `.su` и RU-сервисы вне `.ru`; DirectIp — приватные подсети; остальное в прокси. Причина: сервисы с идентификацией (банки, Госуслуги, маркетплейсы) не должны видеть IP моста. Геофайлы целиком на клиент не грузятся (десятки МБ вешают Android); вместо них тонкий geoip (ADR-005, `Geoipurl`).
- Клиенту: обновить подписку, при неприменении удалить и добавить заново.
- Серверная страховка на RU-мосту (профиль `ru-bridge`): private и bittorrent -> BLOCK; `domain:example.com` и `geosite:ru-blocked` -> `to-foreign`; DIRECT: `geosite:ru-available-only-inside`, `category-ru`, `domain:ru/xn--p1ai/su`, `geoip:ru`; остальное -> `to-foreign`. На `ru-reality` sniffing http/tls/quic с `routeOnly`.
- DNS: `DomesticDNS` = DoH `common.dot.dns.yandex.net` (77.88.8.8) + `DnsHosts`, чтобы зарубежные домены не резолвились открытым UDP:53. Документация Happ не раскрывает, какой DNS используется при `IPIfNonMatch` (предположение).
- Приёмка на телефоне: российские сервисы на не-RU доменах (например, ivi.tv, ozon.com, avito.st) видят IP оператора; зарубежные (example.org, github.com) видят IP FOREIGN.

## RU auto: один профиль Happ (ADR-009)
Happ (user-agent содержит `happ`) получает XRAY_JSON с одним профилем `RU auto`: основной `RU RX` (Reality+XHTTP+xmux, inbound `ru-rx` `127.0.0.1:3084` на RU), запасной `RU XHTTP fb` (XHTTP/TLS через Caddy на `sub.<DOMAIN>`), переключение балансировщиком Xray за ~2-3 мин. Остальные клиенты получают base64 (`RU Reality`, `RU XHTTP`), Clash и прочие форматы без `RU auto`.

Где что (всё создаёт `./deploy.sh panel-config`, фаза идемпотентна):
- Профиль `ru-bridge` (`templates/profiles/ru-bridge.json.tpl`): `fallbacks` в `ru-reality` -> `127.0.0.1:3082`, inbound `ru-rx`.
- Шаблон подписки `ru-auto`; хосты `RU auto` (видимый), `RU RX`, `RU XHTTP fb` (скрытые); правило ответа `Happ (ADR-009)` перед `Fallback Base64` (Subscription settings -> Response rules). Логика - `lib/panel.py`, тесты - `tests/test_panel.py`.
- Caddy на RU `/opt/selfsteal/Caddyfile`: XHTTP-путь на `sub.<DOMAIN>` (запасной вход).

Проверка: `scripts/verify.sh external` (UA `curl` - 2 ссылки `vless://`, UA `Happ/...` - один Xray-JSON с балансировщиком), `scripts/verify.sh ru` (слушает :3084). Офлайн-тесты: `python3 -I -m unittest discover -s tests`.

Диагностика:
- Happ показывает два/три профиля или base64: правило `Happ (ADR-009)` отсутствует или стоит после `Fallback Base64`; повторить `./deploy.sh panel-config`.
- Запасной не работает: `curl -s -o /dev/null -w '%{http_code}' https://sub.<DOMAIN>/<RU_XHTTP_PATH>` (ожидается не 404 от заглушки), в Caddyfile на RU есть `@xhttp` в блоке `sub`.
- Основной не работает, запасной работает: проверить `fallbacks` в `ru-reality` и что нода RU получила `ru-rx` в `activeInbounds`.

Откат: убрать правило `Happ (ADR-009)` в UI (Happ вернётся к base64 и двум профилям ADR-007). Полное удаление и риски - в ADR-009.

У профиля `RU auto` проверьте `sniffing.routeOnly: true` и правило YouTube перед `geoip:ru`. На выходе FOREIGN блокировка `googlevideo.com` действует только для российских IP. После изменения шаблона обновите подписку в Happ.

Править шаблон (Remnawave 3.4.5): `POST /subscription-templates` принимает ТОЛЬКО `name` и `templateType`, содержимое - отдельным `PATCH` (так делает `ensure_ru_auto_template`). Новый скрытый хост для `RU auto`: исключить из всех типов подписки, кроме XRAY_JSON. xmux лежит в `xhttpSettings.extra.xmux` (у запасного `maxConnections 1`). Правило `geoip:ru -> direct` в шаблоне (предпоследнее, всего 8 правил; риск - лимит ~50 МБ iOS Network Extension): откат - убрать правило в `ru_auto_rules()` (`lib/panel.py`) и повторить `panel-config`.

Известно: пинг профиля в UI Happ неточен; на старте до 4 рукопожатий.
