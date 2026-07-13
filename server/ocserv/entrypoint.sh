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
# Нужно для работы туннеля и чтобы 3X-UI мог слушать SOCKS5 на адресе туннеля.
if [[ ! -e /dev/net/tun ]]; then
    mkdir -p /dev/net
    mknod /dev/net/tun c 10 200 2>/dev/null || true
fi
echo 1 > /proc/sys/net/ipv4/ip_forward           2>/dev/null || true
echo 1 > /proc/sys/net/ipv4/ip_nonlocal_bind     2>/dev/null || true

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
    echo "==> CERT_MODE=letsencrypt: получение сертификата для ${SERVER_HOST}..."
    echo "    (нужна A-запись ${SERVER_HOST} на этот сервер и свободный порт 80)"
    LE_LIVE="/etc/letsencrypt/live/${SERVER_HOST}"
    if [[ ! -d "${LE_LIVE}" ]]; then
        certbot certonly --standalone \
            -d "${SERVER_HOST}" \
            --agree-tos --non-interactive \
            --preferred-challenges http \
            -m "${LE_EMAIL}" || {
                echo "ОШИБКА: не удалось получить сертификат Let's Encrypt." >&2
                echo "        Проверьте DNS и что порт 80 свободен/проброшен." >&2
                exit 1
            }
    else
        certbot renew --quiet || true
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
