#!/usr/bin/env bash
#
# Entrypoint openconnect-клиента в Docker на VM-Client (VM1).
# Читает те же переменные из общего .env, что и VM-Server, сам собирает URL
# подключения и (для self-signed) автоматически определяет pin-sha256 сервера,
# так что копировать pin руками не нужно.

set -euo pipefail

# --- Параметры из окружения (общий .env) ------------------------------------
SERVER_HOST="${SERVER_HOST:?Need SERVER_HOST}"
OC_PORT="${OC_PORT:-443}"
TUNNEL_USER="${TUNNEL_USER:?Need TUNNEL_USER}"
TUNNEL_PASS="${TUNNEL_PASS:?Need TUNNEL_PASS}"
CAMO_SECRET="${CAMO_SECRET:-}"
CERT_MODE="${CERT_MODE:-selfsigned}"
OC_INTERFACE="${OC_INTERFACE:-tun-vpn}"
OC_DTLS="${OC_DTLS:-yes}"
OC_PIN="${OC_PIN:-}"
DOCKER_SUBNET="${DOCKER_SUBNET:-172.74.5.0/24}"
TUN_SUBNET="${TUN_SUBNET:-192.168.100.0/24}"

# Собираем URL подключения (с camouflage-секретом, если задан).
if [[ -n "${CAMO_SECRET}" ]]; then
    OC_SERVER="https://${SERVER_HOST}:${OC_PORT}/?${CAMO_SECRET}"
else
    OC_SERVER="https://${SERVER_HOST}:${OC_PORT}/"
fi

echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true

# --- Автоопределение pin-sha256 (для self-signed) ---------------------------
derive_pin() {
    openssl s_client -connect "${SERVER_HOST}:${OC_PORT}" \
        -servername "${SERVER_HOST}" </dev/null 2>/dev/null \
      | openssl x509 -pubkey -noout 2>/dev/null \
      | openssl pkey -pubin -outform der 2>/dev/null \
      | openssl dgst -sha256 -binary 2>/dev/null \
      | openssl base64 2>/dev/null
}

if [[ -z "${OC_PIN}" && "${CERT_MODE}" == "selfsigned" ]]; then
    echo "==> CERT_MODE=selfsigned, OC_PIN не задан — определяю pin автоматически..."
    for i in $(seq 1 30); do
        p="$(derive_pin || true)"
        if [[ -n "${p}" ]]; then
            OC_PIN="pin-sha256:${p}"
            echo "    Определён ${OC_PIN}"
            break
        fi
        echo "    Сервер ${SERVER_HOST}:${OC_PORT} пока недоступен, попытка ${i}/30..."
        sleep 2
    done
    if [[ -z "${OC_PIN}" ]]; then
        echo "ПРЕДУПРЕЖДЕНИЕ: не удалось определить pin. Продолжаю без него" >&2
        echo "               (openconnect может отклонить самоподписанный cert)." >&2
    fi
fi

# --- Аргументы openconnect ---------------------------------------------------
args=(
    --protocol=anyconnect
    --user="${TUNNEL_USER}"
    --passwd-on-stdin
    --interface="${OC_INTERFACE}"
    --non-inter
)
[[ -n "${OC_PIN}" ]] && args+=(--servercert="${OC_PIN}")
[[ "${OC_DTLS}" =~ ^[Nn][Oo]$ ]] && args+=(--no-dtls)
args+=("${OC_SERVER}")

# --- NAT для трафика из Docker-сети в туннель -------------------------------
setup_iptables() {
    iptables -t nat -D POSTROUTING -s "${DOCKER_SUBNET}" -o "${OC_INTERFACE}" -j MASQUERADE 2>/dev/null || true
    iptables -D FORWARD -s "${DOCKER_SUBNET}" -d "${TUN_SUBNET}" -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -s "${TUN_SUBNET}" -d "${DOCKER_SUBNET}" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true

    iptables -t nat -A POSTROUTING -s "${DOCKER_SUBNET}" -o "${OC_INTERFACE}" -j MASQUERADE
    iptables -A FORWARD -s "${DOCKER_SUBNET}" -d "${TUN_SUBNET}" -j ACCEPT
    iptables -A FORWARD -s "${TUN_SUBNET}" -d "${DOCKER_SUBNET}" -m state --state RELATED,ESTABLISHED -j ACCEPT
}

echo "==> OpenConnect client"
echo "    Server:        ${OC_SERVER}"
echo "    User:          ${TUNNEL_USER}"
echo "    Interface:     ${OC_INTERFACE}"
echo "    DTLS:          ${OC_DTLS}"
echo "    Cert mode:     ${CERT_MODE}"
echo "    Docker subnet: ${DOCKER_SUBNET}"

while true; do
    echo "==> Подключение к серверу..."
    echo "${TUNNEL_PASS}" | openconnect "${args[@]}" &
    OC_PID=$!

    for i in $(seq 1 30); do
        if ip link show "${OC_INTERFACE}" >/dev/null 2>&1; then
            echo "==> Интерфейс ${OC_INTERFACE} поднят, настраиваю NAT..."
            setup_iptables
            break
        fi
        sleep 1
    done

    # if-форма нейтрализует set -e: иначе ненулевой код openconnect оборвал бы
    # весь скрипт, и внутренний reconnect-цикл не сработал бы.
    if wait "${OC_PID}"; then OC_EXIT=0; else OC_EXIT=$?; fi
    echo "==> OpenConnect завершился (код ${OC_EXIT}). Переподключение через 5 секунд..."
    sleep 5
done
