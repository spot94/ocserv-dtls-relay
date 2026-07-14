#!/usr/bin/env bash
#
# Entrypoint сервера OpenConnect (ocserv) в Docker на VM-Server (VM2).
# Всё, что раньше делал install-server.sh, теперь происходит при старте
# контейнера: генерация сертификата, ocpasswd, ocserv.conf и запуск ocserv.
#
# Состояние (сертификаты, ocpasswd, конфиг) сохраняется в /etc/ocserv,
# который смонтирован как volume — pin-sha256 стабилен между перезапусками.

set -euo pipefail

# --- Параметры из окружения (общий .env) ------------------------------------
SERVER_HOST="${SERVER_HOST:?Need SERVER_HOST (домен или IP VM-Server)}"
OC_PORT="${OC_PORT:-443}"
OC_UDP_PORT="${OC_UDP_PORT:-443}"
CERT_MODE="${CERT_MODE:-selfsigned}"
LE_EMAIL="${LE_EMAIL:-admin@${SERVER_HOST}}"
LE_SKIP_DRYRUN="${LE_SKIP_DRYRUN:-no}"   # yes = пропустить проверочный dry-run
LE_RETRY_WAIT="${LE_RETRY_WAIT:-600}"    # пауза (сек) перед рестартом после неудачи
TUNNEL_USER="${TUNNEL_USER:?Need TUNNEL_USER}"
TUNNEL_PASS="${TUNNEL_PASS:?Need TUNNEL_PASS}"
CAMO_SECRET="${CAMO_SECRET:-}"
SOCKS_PORT="${SOCKS_PORT:-1080}"

# CIDR-префикс → маска (0..32). Для TUN_SUBNET вида 192.168.100.0/24.
cidr_to_netmask() {
    local p="$1" m="" i octet
    for i in 1 2 3 4; do
        if [[ "$p" -ge 8 ]]; then octet=255; p=$((p - 8))
        elif [[ "$p" -le 0 ]]; then octet=0
        else octet=$((256 - 2 ** (8 - p))); p=0; fi
        m+="${octet}"; [[ $i -lt 4 ]] && m+="."
    done
    echo "$m"
}

# Единый источник истины — TUN_SUBNET (CIDR). Если задан, из него выводим
# сеть и маску для ocserv; иначе используем TUN_NET/TUN_MASK с дефолтами.
TUN_SUBNET="${TUN_SUBNET:-192.168.100.0/24}"
TUN_NET="${TUN_NET:-${TUN_SUBNET%/*}}"
TUN_MASK="${TUN_MASK:-$(cidr_to_netmask "${TUN_SUBNET#*/}")}"
# Первый хост подсети (сервер/SOCKS5) — .1 сети, если SERVER_IP не задан явно.
SERVER_IP="${SERVER_IP:-${TUN_NET%.*}.1}"

STATE_DIR="/etc/ocserv"
CERT_DIR="${STATE_DIR}/certs"
CONF="${STATE_DIR}/ocserv.conf"
OCPASSWD="${STATE_DIR}/ocpasswd"

mkdir -p "${CERT_DIR}" /run/ocserv

# --- 1. Ядро/устройства: tun, forwarding, nonlocal bind ---------------------
# sysctl пишем ТОЛЬКО если /proc/sys доступен на запись. В непривилегированном
# bridge-контейнере он read-only — и это нормально: ip_nonlocal_bind туда уже
# проставлен через `sysctls:` в compose. Проверка -w убирает шум "Read-only fs".
set_sysctl() {
    local path="/proc/sys/${1//.//}"
    if [[ -w "$path" ]]; then echo "$2" > "$path" 2>/dev/null || true; fi
}
if [[ ! -e /dev/net/tun ]]; then
    mkdir -p /dev/net
    mknod /dev/net/tun c 10 200 2>/dev/null || true
fi
set_sysctl net.ipv4.ip_forward 1
set_sysctl net.ipv4.ip_nonlocal_bind 1

is_ip() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

# --- 2. Вспомогательный CA (ocserv требует ca-cert в конфиге) ----------------
if [[ ! -f "${CERT_DIR}/ca-cert.pem" ]]; then
    echo "==> Генерация вспомогательного CA..."
    certtool --generate-privkey --outfile "${CERT_DIR}/ca-key.pem"
    cat > /tmp/ca.tmpl <<EOF
cn = "VPN CA ${SERVER_HOST}"
organization = "MyTunnel"
serial = 1
expiration_days = 3650
ca
signing_key
cert_signing_key
crl_signing_key
EOF
    certtool --generate-self-signed \
        --load-privkey "${CERT_DIR}/ca-key.pem" \
        --template /tmp/ca.tmpl \
        --outfile "${CERT_DIR}/ca-cert.pem"
    rm -f /tmp/ca.tmpl
    chmod 600 "${CERT_DIR}/ca-key.pem"
fi

# --- 3. Серверный сертификат по CERT_MODE -----------------------------------
if [[ "${CERT_MODE}" == "letsencrypt" ]]; then
    echo "==> CERT_MODE=letsencrypt для ${SERVER_HOST}"
    LE_LIVE="/etc/letsencrypt/live/${SERVER_HOST}"

    # Единая обработка неудачи: сообщение + пауза (чтобы рестарты контейнера НЕ
    # спамили ACME) + выход. Боевые лимиты Let's Encrypt тратятся только на шаге
    # реального выпуска, который выполняется лишь ПОСЛЕ успешного dry-run.
    le_fail() {
        echo "ОШИБКА (letsencrypt): $1" >&2
        echo "        Пауза ${LE_RETRY_WAIT}s перед перезапуском (чтобы не спамить ACME)." >&2
        echo "        Исправьте причину и передеплойте стек — ждать паузу не обязательно." >&2
        sleep "${LE_RETRY_WAIT}"
        exit 1
    }

    if [[ -d "${LE_LIVE}" ]]; then
        echo "    Сертификат уже есть в volume — обновляю при необходимости."
        certbot renew --quiet || true
    else
        # (1) Пред-проверка DNS. Let's Encrypt не выдаёт сертификаты на IP.
        if is_ip "${SERVER_HOST}"; then
            le_fail "SERVER_HOST=${SERVER_HOST} — это IP, а не домен. Для IP используйте CERT_MODE=selfsigned."
        fi
        if ! getent hosts "${SERVER_HOST}" >/dev/null 2>&1; then
            le_fail "домен ${SERVER_HOST} не резолвится. Проверьте A-запись на этот сервер."
        fi

        LE_ARGS=(certbot certonly --standalone --non-interactive --agree-tos
                 --preferred-challenges http -m "${LE_EMAIL}" -d "${SERVER_HOST}")

        # (2) Проверочный DRY-RUN против staging. Он реально дёргает ACME-challenge
        #     (проверяет DNS + доступность порта 80 СНАРУЖИ), но НЕ расходует боевые
        #     лимиты. Именно отсутствие этой проверки раньше выжигало лимит
        #     "5 неудачных авторизаций/час", когда порт 80 не был проброшен.
        if [[ "${LE_SKIP_DRYRUN}" != "yes" ]]; then
            echo "    Проверка через --dry-run (staging), боевые лимиты не тратятся..."
            if ! "${LE_ARGS[@]}" --dry-run; then
                le_fail "dry-run не прошёл. Обычно причина — порт 80/tcp НЕ проброшен снаружи (в compose раскомментируйте строку \"80:80/tcp\") либо неверная A-запись ${SERVER_HOST}. Боевые лимиты НЕ затронуты."
            fi
            echo "    dry-run OK → запрашиваю боевой сертификат."
        fi

        # (3) Боевой выпуск. Сюда попадаем только когда dry-run подтвердил
        #     доступность — значит любой отказ здесь это, как правило, rate-limit.
        if ! "${LE_ARGS[@]}"; then
            le_fail "боевой выпуск не удался — вероятно, действует rate-limit Let's Encrypt. Он снимется сам; после рестарта сертификат выпустится."
        fi
    fi
    SERVER_CERT="${LE_LIVE}/fullchain.pem"
    SERVER_KEY="${LE_LIVE}/privkey.pem"
else
    echo "==> CERT_MODE=selfsigned: самоподписанный сертификат для ${SERVER_HOST}..."
    SERVER_CERT="${CERT_DIR}/server-cert.pem"
    SERVER_KEY="${CERT_DIR}/server-key.pem"
    if [[ ! -f "${SERVER_CERT}" ]]; then
        if is_ip "${SERVER_HOST}"; then
            SAN_LINE="ip_address = \"${SERVER_HOST}\""
        else
            SAN_LINE="dns_name = \"${SERVER_HOST}\""
        fi
        cat > /tmp/server.tmpl <<EOF
cn = "${SERVER_HOST}"
organization = "MyTunnel"
serial = 2
expiration_days = 3650
signing_key
encryption_key
tls_www_server
${SAN_LINE}
EOF
        certtool --generate-privkey --outfile "${SERVER_KEY}"
        certtool --generate-certificate \
            --load-privkey "${SERVER_KEY}" \
            --load-ca-certificate "${CERT_DIR}/ca-cert.pem" \
            --load-ca-privkey "${CERT_DIR}/ca-key.pem" \
            --template /tmp/server.tmpl \
            --outfile "${SERVER_CERT}"
        rm -f /tmp/server.tmpl
        chmod 600 "${SERVER_KEY}"
    fi
fi

# --- 4. Вычисление pin-sha256 (для клиента при selfsigned) ------------------
PIN="$(openssl x509 -in "${SERVER_CERT}" -noout -pubkey 2>/dev/null \
    | openssl pkey -pubin -outform der 2>/dev/null \
    | openssl dgst -sha256 -binary 2>/dev/null \
    | openssl base64 2>/dev/null || true)"
echo "${PIN}" > "${CERT_DIR}/pin.txt"

# --- 5. Учётная запись туннеля ----------------------------------------------
echo "==> Создание/обновление пользователя туннеля ${TUNNEL_USER}..."
ocpasswd -c "${OCPASSWD}" "${TUNNEL_USER}" <<EOF
${TUNNEL_PASS}
${TUNNEL_PASS}
EOF
chmod 640 "${OCPASSWD}"

# --- 6. Генерация ocserv.conf -----------------------------------------------
echo "==> Генерация ${CONF}..."
cat > "${CONF}" <<EOF
# ocserv config for ${SERVER_HOST} — сгенерировано entrypoint.sh
auth = "plain[passwd=${OCPASSWD}]"

tcp-port = ${OC_PORT}
udp-port = ${OC_UDP_PORT}

run-as-user = nobody
run-as-group = daemon
socket-file = /run/ocserv/ocserv.sock

server-cert = ${SERVER_CERT}
server-key  = ${SERVER_KEY}
ca-cert     = ${CERT_DIR}/ca-cert.pem

isolate-workers = true
max-clients = 16
max-same-clients = 8

keepalive = 20
dpd = 40
mobile-dpd = 60
switch-to-tcp-timeout = 25

try-mtu-discovery = true
cisco-client-compat = true
dtls-legacy = true

ipv4-network = ${TUN_NET}
ipv4-netmask = ${TUN_MASK}
predictable-ips = true

# Сплит-туннель: пушим клиенту только маршрут к VPN-подсети.
route = ${TUN_NET}/${TUN_MASK}

tunnel-all-dns = false
device = vpns
rekey-time = 172800
rekey-method = ssl
cert-user-oid = 0.9.2342.19200300.100.1.1

cookie-timeout = 300
EOF

# Обфускация — только если задан секрет.
if [[ -n "${CAMO_SECRET}" ]]; then
    cat >> "${CONF}" <<EOF

# Обфускация: без секрета отвечаем как обычный веб-сервер.
camouflage = true
camouflage_secret = "${CAMO_SECRET}"
camouflage_realm = "Restricted Content"
EOF
fi

# --- 7. Фоновое обновление Let's Encrypt (если нужно) ------------------------
if [[ "${CERT_MODE}" == "letsencrypt" ]]; then
    (
        while true; do
            sleep 43200   # каждые 12 часов
            if certbot renew --quiet; then
                # ocserv перечитывает сертификаты по SIGHUP
                pkill -HUP ocserv 2>/dev/null || true
            fi
        done
    ) &
fi

# --- 8. Итоговая сводка ------------------------------------------------------
cat <<EOF

==================================================================
  Сервер OpenConnect (ocserv) готов
==================================================================
  Хост:            ${SERVER_HOST}
  Порт TCP/UDP:    ${OC_PORT}/${OC_UDP_PORT}
  Режим cert:      ${CERT_MODE}
  Пользователь:    ${TUNNEL_USER}
  Camouflage:      $( [[ -n "${CAMO_SECRET}" ]] && echo "вкл" || echo "выкл" )
  SOCKS5 (3X-UI):  ${SERVER_IP}:${SOCKS_PORT}  (настраивается в панели вручную)

  pin-sha256 (для VM-Client при selfsigned; можно не копировать —
  клиент определит его сам):
      pin-sha256:${PIN}
==================================================================

EOF

# --- 9. Запуск ocserv на переднем плане -------------------------------------
echo "==> Запуск ocserv..."
exec ocserv --foreground --config "${CONF}"
