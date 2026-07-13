# ocserv-dtls-relay

**«Под ключ» docker→docker DTLS-туннель OpenConnect (`ocserv`) между двумя ВМ:
трафик Xray/3X-UI выходит в интернет через SOCKS5 с IP второй ВМ.**

Полностью контейнеризованный деплой туннеля: **и сервер (ocserv на VM-Server), и
клиент (openconnect на VM-Client) работают в Docker**. Никакой установки пакетов
на хост и настройки systemd — только `docker compose up -d` на каждой ВМ.

Роли ВМ:

- **VM-Server (VM2)** — сервер OpenConnect (`ocserv`) и точка выхода в интернет.
- **VM-Client (VM1)** — клиент OpenConnect; 3X-UI заворачивает трафик в туннель.

## Что изменилось по сравнению со скриптами

| Было (нативная установка) | Стало (docker → docker) |
|----------------|--------------------------|
| Сервер: apt + certbot + systemd на хосте | контейнер `ocserv` (`server/`) |
| Клиент: apt + systemd на хосте | контейнер `openconnect` (`client/`) |
| Учётки генерятся на сервере, копируются в клиент вручную | **единый `.env`** на обе ВМ |
| pin-sha256 копируется вручную | клиент **определяет pin сам** (self-signed) |
| Сертификат — только Let's Encrypt (нужен домен) | `CERT_MODE=selfsigned` (без домена) **или** `letsencrypt` |

Ручным остаётся только одно — настройка SOCKS5 в панели 3X-UI (по готовому JSON ниже).

## Структура

Корень проекта:

```
.
├── .env.example      # единый шаблон секретов для ОБЕИХ ВМ
├── gen-env.sh        # генератор .env со случайными паролями
├── .github/workflows/build-images.yml  # CI: сборка и пуш образов в GHCR
├── server/           # VM-Server (VM2)
│   ├── docker-compose.yml         # bridge + проброс портов (рекомендуется)
│   ├── docker-compose.host.yml    # альтернатива: сеть host
│   └── ocserv/{Dockerfile,entrypoint.sh}
└── client/           # VM-Client (VM1)
    ├── docker-compose.yml         # bridge-сеть vpn-net (compose создаёт сам)
    ├── docker-compose.host.yml    # альтернатива: сеть host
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

Образы `ocserv` и `openconnect` берутся из GitHub Container Registry:
`ghcr.io/<owner>/ocserv` и `ghcr.io/<owner>/openconnect`. Задаётся в `.env`:

```bash
IMAGE_PREFIX=ghcr.io/<ваш-github-логин>   # в нижнем регистре
IMAGE_TAG=latest
```

Два способа получить образы:

- **Собрать локально** (дефолт в шагах ниже): `docker compose up -d --build` —
  compose соберёт образ и затегает его именем `IMAGE_PREFIX/...:IMAGE_TAG`.
- **Подтянуть готовые из GHCR** (без сборки на ВМ):
  ```bash
  docker compose pull && docker compose up -d
  ```

**Публикация вручную** (с машины сборки):
```bash
echo "$GHCR_PAT" | docker login ghcr.io -u <owner> --password-stdin   # PAT: write:packages
cd server  && docker compose build && docker compose push   # ocserv
cd ../client && docker compose build && docker compose push  # openconnect
```

**Публикация через CI:** workflow [.github/workflows/build-images.yml](.github/workflows/build-images.yml)
собирает и пушит оба образа в GHCR при push в `main` и по тегам `v*`
(на `GITHUB_TOKEN`, без секретов). Тег `latest` — для `main`, `vX.Y.Z` — для релизов.

> Пакеты GHCR по умолчанию **приватные**. Чтобы `docker compose pull` работал на
> ВМ: либо сделайте пакеты публичными (Packages → Package settings → Change
> visibility), либо выполните `docker login ghcr.io` на ВМ с PAT (`read:packages`).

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
это `443/tcp+udp`. Откройте его в облачном security group. Для
`CERT_MODE=letsencrypt` дополнительно раскомментируйте `80:80/tcp` в `ports:`
(нужен на время выпуска/продления сертификата) и заведите A-запись `SERVER_HOST`.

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

## Частые проблемы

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
