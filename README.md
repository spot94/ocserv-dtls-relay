# ocserv-dtls-relay

**«Под ключ» docker→docker DTLS-туннель OpenConnect (`ocserv`) между двумя ВМ:
трафик Xray/3X-UI выходит в интернет через SOCKS5 с IP второй ВМ.**

Полностью контейнеризованный деплой туннеля: **и сервер (ocserv на VM-Server), и
клиент (openconnect на VM-Client) работают в Docker**. Никакой установки пакетов
на хост и настройки systemd — только `docker compose up -d` на каждой ВМ.

Роли ВМ:

- **VM-Server (VM2)** — сервер OpenConnect (`ocserv`) и точка выхода в интернет.
- **VM-Client (VM1)** — клиент OpenConnect; 3X-UI заворачивает трафик в туннель.

## Структура

Корень проекта:

```
.
├── .env.example      # единый шаблон секретов для ОБЕИХ ВМ
├── gen-env.sh        # генератор .env со случайными паролями
├── .github/workflows/build-images.yml  # CI: сборка и пуш образов в GHCR
├── server/           # VM-Server (VM2)
│   ├── docker-compose.yml           # bridge + проброс портов (рекомендуется)
│   ├── docker-compose.host.yml      # альтернатива: сеть host
│   ├── docker-compose.portainer.yml # для Portainer (pull-only, environment:)
│   └── ocserv/{Dockerfile,entrypoint.sh}
└── client/           # VM-Client (VM1)
    ├── docker-compose.yml           # bridge-сеть vpn-net (compose создаёт сам)
    ├── docker-compose.host.yml      # альтернатива: сеть host
    ├── docker-compose.portainer.yml # для Portainer (pull-only, environment:)
    └── openconnect/{Dockerfile,entrypoint.sh}
```

## Схема

```
Пользователь ──VLESS──► VM-Client: 3x-ui ──SOCKS5 outbound──► [туннель] ──► VM-Server: 3x-ui SOCKS5 inbound ──► интернет (IP VM-Server)
                        openconnect ◄──DTLS(UDP)+TLS(TCP)──► ocserv
                             192.168.100.2                    192.168.100.1
```

---

## Образы в GHCR

Образы уже опубликованы в GitHub Container Registry — `ghcr.io/spot94/ocserv` и
`ghcr.io/spot94/openconnect`. Префикс и тег задаются в `.env` (дефолты подходят):

```bash
IMAGE_PREFIX=ghcr.io/spot94
IMAGE_TAG=latest
```

На ВМ образы просто подтягиваются:

```bash
docker compose pull && docker compose up -d
```

> Если пакеты приватные — сделайте их публичными (Packages → Package settings →
> Change visibility) или выполните `docker login ghcr.io` на ВМ с PAT
> (`read:packages`). CI (`.github/workflows/build-images.yml`) пересобирает образы
> при push в `main` и по тегам `v*`.

---

## Шаг 0. Один раз: сгенерировать `.env`

На любой машине из корня проекта:

```bash
./gen-env.sh
# спросит адрес VM-Server (домен или IP) и режим сертификата,
# пароли сгенерирует сам → создаст .env
```

Либо вручную: `cp .env.example .env` и заполните значения. Ключевое:

- `SERVER_HOST` — домен (для `letsencrypt`) или публичный IP VM-Server (для `selfsigned`);
- `CERT_MODE` — `selfsigned` (проще, без домена/DNS) или `letsencrypt`;
- `TUNNEL_PASS`, `CAMO_SECRET`, `SOCKS_PASS` — стойкие секреты.

Сетевые адреса (`DOCKER_SUBNET`, `DOCKER_GATEWAY`, `OPENCONNECT_IP`, `XUI_IP`,
`TUN_SUBNET`) имеют рабочие дефолты — трогайте, только если подсеть `172.74.5.0/24`
конфликтует с уже занятой на хосте. Хардкода в compose нет: значение из `.env`
подхватывают и compose, и iptables.

**Скопируйте готовый `.env` на обе ВМ:** в `server/.env` (VM-Server) и
`client/.env` (VM-Client).

---

## Шаг 1. VM-Server (VM2)

```bash
cd server
# сюда положен общий .env
docker compose up -d --build
docker compose logs -f ocserv
```

В логах должно появиться `Сервер OpenConnect (ocserv) готов` и строка
`pin-sha256:...` (её копировать не нужно — клиент определит сам).

Дефолтный `docker-compose.yml` работает на **bridge-сети с пробросом портов**
(без `network_mode: host`) — наружу торчит только явно проброшенное. По умолчанию
это `443/tcp+udp`. Откройте его в облачном security group.

> **CERT_MODE=letsencrypt:** обязательно раскомментируйте `80:80/tcp` в `ports:`
> и заведите A-запись `SERVER_HOST` (домен, не IP). Перед боевым выпуском
> entrypoint делает **dry-run против staging** — если порт 80 не проброшен или DNS
> не готов, он честно скажет об этом и **не потратит боевые лимиты** Let's Encrypt
> (защита от «too many failed authorizations»). После неудачи контейнер выжидает
> паузу (`LE_RETRY_WAIT`), чтобы рестарты не спамили ACME.

> **Контроль трафика.** Опубликованные Docker-порты **обходят UFW** — фильтруйте
> их через цепочку `iptables -I DOCKER-USER ...` и/или security group. Интерфейс
> туннеля `vpns` (192.168.100.1) и SOCKS5 остаются внутри сетевого namespace
> контейнера `ocserv` и наружу не выходят.
>
> Запасной вариант с host-сетью (проще, но меньше контроля):
> `docker compose -f docker-compose.host.yml up -d --build`.

### SOCKS5-выход через 3X-UI на VM-Server

SOCKS5 наружу в интернет отдаёт 3X-UI (как и раньше — настраивается вручную).

- Если 3X-UI на VM-Server **нет** — поднимите вместе со стеком:
  ```bash
  docker compose --profile with-3xui up -d
  ```
  Контейнер 3x-ui разделяет сетевой namespace с `ocserv` (`network_mode:
  "service:ocserv"`), поэтому слушает SOCKS5 прямо на 192.168.100.1 без host-сети.
  Панель наружу не публикуется: раскомментируйте `127.0.0.1:2053:2053` в `ports:`
  сервиса `ocserv` и заходите через SSH-туннель (`ssh -L 2053:127.0.0.1:2053 …`).
- Если 3X-UI на VM-Server у вас **уже есть** (свой контейнер/хост) — либо запустите
  его в namespace ocserv (`network_mode: "service:ocserv"`), либо используйте
  host-вариант (`docker-compose.host.yml`), иначе он не достанет до 192.168.100.1.

Inbound SOCKS5 (Protocol `socks`, слушает **только** на адресе туннеля):

```json
{
  "tag": "socks-in",
  "listen": "192.168.100.1",
  "port": 1080,
  "protocol": "socks",
  "settings": {
    "auth": "password",
    "accounts": [{ "user": "socksuser", "pass": "ВАШ_SOCKS_PASS" }],
    "udp": true,
    "ip": "192.168.100.1"
  }
}
```

`user`/`pass` — значения `SOCKS_USER`/`SOCKS_PASS` из `.env`. Не открывайте порт
1080 на публичном интерфейсе — он живёт только внутри туннеля.

Проверка bind:
```bash
sudo ss -tlnp | grep 1080     # LISTEN ... 192.168.100.1:1080
```

---

## Шаг 2. VM-Client (VM1)

Bridge-сеть `vpn-net` создаётся автоматически (subnet/gateway/IP берутся из `.env`),
вручную `docker network create` делать не нужно:

```bash
cd client
docker compose up -d --build
docker compose logs -f openconnect
```

Ждём `Established DTLS connection ...` и `Интерфейс tun-vpn поднят`.

> Альтернатива — сеть host: `docker compose -f docker-compose.host.yml up -d --build`.

Проверка туннеля из контейнера 3x-ui:

```bash
sudo docker exec 3x-ui ip route | grep 192.168.100
# 192.168.100.0/24 via 172.74.5.103

sudo docker exec 3x-ui curl --max-time 10 \
  --socks5-hostname socksuser:ВАШ_SOCKS_PASS@192.168.100.1:1080 \
  https://ifconfig.me
# должен вернуться IP VM-Server
```

### Outbound + Routing в 3X-UI на VM-Client

Outbound `socks-out`:

```json
{
  "tag": "socks-out",
  "protocol": "socks",
  "settings": {
    "servers": [
      {
        "address": "192.168.100.1",
        "port": 1080,
        "users": [{ "user": "socksuser", "pass": "ВАШ_SOCKS_PASS" }]
      }
    ]
  }
}
```

Routing rule — направить нужный inbound в этот outbound (правило должно стоять
**выше** дефолтных, иначе трафик уйдёт в `direct`):

```json
{
  "type": "field",
  "inboundTag": ["ВАШ_VLESS_INBOUND_TAG"],
  "outboundTag": "socks-out"
}
```

Сохраните и перезапустите Xray/3X-UI.

---

## Шаг 3. Финальная проверка

Подключитесь клиентом к VLESS-inbound VM-Client и проверьте внешний IP — он должен
совпадать с IP VM-Server.

---

## Деплой через Portainer

Альтернатива CLI-шагам 0–2. Используйте специальные файлы
`server/docker-compose.portainer.yml` и `client/docker-compose.portainer.yml`.
Их отличия от базовых:

- **нет `build:`** — образы только тянутся из GHCR (публикацию см. в разделе
  «Образы в GHCR»);
- **`environment:` вместо `env_file:`** — переменные берутся из поля
  *Environment variables* стека и подставляются интерполяцией. Это убирает
  типичную ошибку `env file ... /stack.env not found` (она возникает, когда
  относительный `env_file` не совпадает с местом, куда Portainer кладёт
  `stack.env`).

### Предусловия

1. Образы **опубликованы** в GHCR (`git push` → CI, либо `docker compose build && push`).
2. Если пакеты GHCR **приватные** — добавьте реестр в Portainer
   (**Registries → Add registry**, `ghcr.io`, логин + PAT c `read:packages`)
   либо сделайте пакеты Public.
3. На хосте загружен модуль tun: `sudo modprobe tun` (+ в автозагрузку).

### Шаги (на каждой ВМ — свой стек)

1. **Stacks → Add stack → Web editor.** Имя, например, `dtls-server` (или `dtls-client`).
2. Вставьте **содержимое** нужного `*.portainer.yml` (именно как корневой файл,
   не в подпапку `server/` — иначе относительные пути разъезжаются).
3. **Environment variables** — заполните значения (удобно кнопкой
   *Load variables from .env file*, взяв `.env` из `gen-env.sh`). Минимум:
   `IMAGE_PREFIX`, `SERVER_HOST`, `TUNNEL_USER`, `TUNNEL_PASS`, `CAMO_SECRET`,
   `CERT_MODE` (и `LE_EMAIL` при letsencrypt).
4. **Только для сервера** — добавьте переменную стека, чтобы поднялся SOCKS5-3x-ui:
   ```
   COMPOSE_PROFILES=with-3xui
   ```
5. **Deploy the stack.** При обновлении образа используйте на стеке опцию
   *Re-pull image and redeploy*.
6. Дальше настройте 3X-UI как в шагах выше: на сервере — SOCKS5 **inbound**
   (`socks-in`), на клиенте — **outbound** (`socks-out`) + routing rule.

> Если меняли сетевые адреса/порты — заводите их именно в *Environment variables*
> стека (для интерполяции). Значения по умолчанию подставятся сами, если поле пустое.

---

## Несколько туннелей из одного 3x-ui

Схема: **один `3x-ui` + несколько контейнеров `openconnect`**, каждый — отдельный
туннель к своему серверу. У каждого туннеля должны быть **свои** `TUN_SUBNET`,
`OPENCONNECT_IP` (в пределах `DOCKER_SUBNET`), `OC_INTERFACE` и `container_name`.
3x-ui получает по маршруту в каждую туннельную подсеть через список `TUN_ROUTES`.

Пример: добавить второй туннель в `client/docker-compose.yml`.

```yaml
services:
  # первый туннель — как в базовом compose (env из .env)
  openconnect:
    # ... без изменений, IP 172.74.5.103, TUN_SUBNET 192.168.100.0/24 ...

  # второй туннель — к другому серверу
  openconnect-2:
    image: ${IMAGE_PREFIX:-ghcr.io/spot94}/openconnect:${IMAGE_TAG:-latest}
    container_name: openconnect-2
    networks:
      vpn-net:
        ipv4_address: 172.74.5.113        # свой IP
    cap_add: [NET_ADMIN, NET_RAW]
    devices: ["/dev/net/tun:/dev/net/tun"]
    privileged: true
    environment:                          # свой сервер и свои значения
      - SERVER_HOST=vpn2.example.com
      - TUNNEL_USER=tunneluser
      - TUNNEL_PASS=...
      - CAMO_SECRET=...
      - CERT_MODE=selfsigned
      - OC_INTERFACE=tun-vpn2             # уникальное имя интерфейса
      - TUN_SUBNET=192.168.101.0/24       # своя туннельная подсеть
      - DOCKER_SUBNET=172.74.5.0/24
    restart: unless-stopped

  3x-ui:
    # ... + зависимость от обоих туннелей ...
    depends_on: [openconnect, openconnect-2]
```

В `.env` — перечислить маршруты (`подсеть via IP_соответствующего_openconnect`):

```bash
TUN_ROUTES=192.168.100.0/24 via 172.74.5.103;192.168.101.0/24 via 172.74.5.113
```

Дальше в 3x-ui заводите **по одному SOCKS-outbound на сервер** (`192.168.100.1:1080`,
`192.168.101.1:1080`, …) и routing-правилами направляете нужные inbound в нужный
outbound. Каждый outbound уходит в свой туннель, а значит — в интернет с IP своего
сервера.

> Тот же принцип для host-режима проще: там tun-интерфейсы появляются прямо на
> хосте, 3x-ui (host) достаёт до всех `192.168.10x.1` без `TUN_ROUTES` — нужны лишь
> уникальные `OC_INTERFACE` и `TUN_SUBNET` у каждого openconnect.

---

## Частые проблемы

### `The futex facility returned an unexpected error code`
ocserv-воркеры падают на хосте со **старым `libseccomp2`/Docker**: seccomp-профиль
по умолчанию режет новые syscalls, которые использует свежий glibc контейнера.
В серверных compose (bridge/portainer) уже стоит `security_opt: seccomp=unconfined`
— это снимает проблему. Правильное решение — **обновить на хосте `libseccomp2` и
Docker** (`apt install -y libseccomp2` из backports + свежий Docker), после чего
строку `seccomp=unconfined` можно убрать.

### `skipping unknown option 'camouflage'`
Старый ocserv (Ubuntu 22.04 = 1.1.3) не знает camouflage (добавлен в 1.2.0).
Образ теперь собирается на **ubuntu:24.04** (ocserv 1.2.4) — пересоберите/обновите
образ (`docker compose pull` или Re-pull в Portainer), и camouflage заработает.

### Let's Encrypt: `too many failed authorizations` / cert не выпускается
Почти всегда — **порт 80 не проброшен снаружи** (в серверном compose строка
`80:80/tcp` закомментирована) или неверная A-запись. Признак в логах: сначала не
проходит `--dry-run`. Исправьте порт 80 / DNS и передеплойте стек — боевые лимиты
при dry-run не тратятся. Если лимит уже словлен (5 неудач/час) — он снимается сам
примерно через час; после этого сертификат выпустится при следующем старте.
Для отладки без домена используйте `CERT_MODE=selfsigned`.

### DTLS не поднимается (`DTLS handshake failed`)
UDP-порт где-то режется. Туннель продолжит работать по TLS/TCP (медленнее).
Чтобы отключить DTLS явно — в `.env`: `OC_DTLS=no`, затем на VM-Client
`docker compose up -d`.

### `i/o timeout` к SOCKS5
На VM-Server: inbound должен быть Protocol `socks` (не `mixed`) и слушать на
`192.168.100.1:1080`. Проверьте `sudo ss -tlnp | grep 1080`. Убедитесь, что
контейнер `ocserv` жив и туннель поднят.

### Трафик идёт с IP VM-Client, а не VM-Server
Проверьте `inboundTag` в routing rule и поднимите правило `socks-out` выше
остальных. Перезапустите Xray.

### `Read-only file system` при старте контейнера
В compose уже стоит `privileged: true`. Если отказываетесь от него — включите
`net.ipv4.ip_forward=1` (и на VM-Server `net.ipv4.ip_nonlocal_bind=1`) на хосте.

### Клиент не принимает самоподписанный сертификат
Клиент определяет pin автоматически при `CERT_MODE=selfsigned`. Если сервер был
недоступен в момент старта — перезапустите клиент: `docker compose restart
openconnect`. Либо задайте `OC_PIN=pin-sha256:...` в `.env` вручную (строку
берёте из логов `ocserv`).

### 3x-ui контейнер не имеет маршрута к `192.168.100.0/24`
Проверьте, что бинарник в образе — `/app/x-ui`:
```bash
sudo docker inspect ghcr.io/mhsanaei/3x-ui:latest | grep -A5 Entrypoint
```
При необходимости поправьте `command` в `client/docker-compose.yml`.

### Portainer: `env file ... /stack.env not found`
Base-compose использует `env_file`, а его относительный путь не совпадает с
местом, куда Portainer кладёт `stack.env` (частый случай — compose в подпапке
`server/`). Используйте `*.portainer.yml` (там `environment:` вместо `env_file:`)
и вставляйте compose как **корневой** файл стека. Переменные задавайте в поле
*Environment variables* стека.

### Portainer: на сервере не поднялся 3x-ui
Профиль не активирован. Добавьте переменную стека `COMPOSE_PROFILES=with-3xui`.

### 3x-ui завис в статусе `created` (и деплой стека «провалился»)
Симптом устранён: 3x-ui зависит от ocserv по `condition: service_started`, а не
`service_healthy`. Раньше, пока ocserv не становился healthy (например, не мог
получить сертификат), `docker compose up` блокировался/падал на этом условии —
весь деплой считался неуспешным, а 3x-ui оставался `created`. Если всё ещё видите
`created` — обновите серверный compose до текущей версии.

### Portainer «откатывает» изменения стека / порт 80 не применяется
Две причины: (1) **деплой падал** из-за старого health-гейта (см. выше) — при
неуспешном обновлении Portainer не фиксирует новое состояние, и правки (напр.
раскомментированный `80:80/tcp`) не вступают в силу; (2) стек **привязан к Git** —
тогда Redeploy/GitOps перетягивает файл из репозитория поверх правок в редакторе.
Решение: используйте **локальный** стек (Web editor, не Git-backed) и обновлённый
compose (health-гейт убран, деплой больше не падает из-за неготового ocserv).

### Portainer: `pull access denied` / `unauthorized`
Пакеты GHCR приватные. Сделайте их Public или добавьте реестр `ghcr.io`
с PAT (`read:packages`) в **Registries**.

---

## Обфускация против DPI

Базовый уровень уже включён: TCP-канал на 443 маскируется под HTTPS, а
`CAMO_SECRET` защищает от активного зондирования (ocserv отвечает как обычный
сайт без секрета). Если этого мало, слои усиления по возрастанию сложности:

1. **Реальный домен + Let's Encrypt** (`CERT_MODE=letsencrypt`) — валидный
   сертификат вместо самоподписанного, меньше маркеров VPN.
2. **Убрать DTLS/UDP** (`OC_DTLS=no`) — весь трафик одним TLS-потоком по TCP/443,
   почти неотличим от HTTPS; платим скоростью.
3. **Обернуть DTLS в faketcp** (`udp2raw`/`phantun`) — UDP прячется под видом TCP,
   DPI не видит DTLS-рукопожатия.
4. **Внешний обфусцирующий слой** (Cloak / Trojan / Shadowsocks+plugin) поверх
   туннеля — максимум маскировки, но двойная инкапсуляция и оверхед.

Начинайте с уровня 1 и добавляйте следующие, только если туннель всё равно режут.
