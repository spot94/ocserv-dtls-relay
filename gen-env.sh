#!/usr/bin/env bash
#
# Генерирует docker/.env со случайными секретами.
# Спрашивает только то, что нельзя придумать за вас: адрес сервера и режим cert.
# Полученный .env скопируйте на ОБЕ ВМ (в docker/server и docker/client).
#
# Использование:
#   ./gen-env.sh                       # интерактивно
#   SERVER_HOST=203.0.113.10 CERT_MODE=selfsigned ./gen-env.sh   # без вопросов

set -euo pipefail
cd "$(dirname "$0")"

OUT=".env"
if [[ -f "${OUT}" ]]; then
    read -rp ".env уже существует. Перезаписать? (y/N): " a
    [[ "${a}" =~ ^[Yy]$ ]] || { echo "Отменено."; exit 0; }
fi

SERVER_HOST="${SERVER_HOST:-}"
CERT_MODE="${CERT_MODE:-selfsigned}"
LE_EMAIL="${LE_EMAIL:-}"
IMAGE_PREFIX="${IMAGE_PREFIX:-ghcr.io/spot94}"
IMAGE_TAG="${IMAGE_TAG:-latest}"

if [[ -z "${SERVER_HOST}" ]]; then
    read -rp "Адрес VM-Server (домен или публичный IP): " SERVER_HOST
fi
if [[ -z "${SERVER_HOST}" ]]; then
    echo "Ошибка: SERVER_HOST обязателен." >&2
    exit 1
fi

read -rp "Режим сертификата [selfsigned/letsencrypt] (${CERT_MODE}): " m
CERT_MODE="${m:-${CERT_MODE}}"

read -rp "Префикс образов GHCR (${IMAGE_PREFIX}): " ip
IMAGE_PREFIX="${ip:-${IMAGE_PREFIX}}"

if [[ "${CERT_MODE}" == "letsencrypt" && -z "${LE_EMAIL}" ]]; then
    read -rp "E-mail для Let's Encrypt: " LE_EMAIL
fi
LE_EMAIL="${LE_EMAIL:-admin@${SERVER_HOST}}"

rnd() { openssl rand -base64 48 | tr -dc 'a-zA-Z0-9' | head -c "${1:-24}"; }

TUNNEL_PASS="$(rnd 24)"
CAMO_SECRET="$(rnd 48)"
SOCKS_PASS="$(rnd 24)"

cat > "${OUT}" <<EOF
# Сгенерировано gen-env.sh — скопируйте на ОБЕ ВМ (docker/server и docker/client).
SERVER_HOST=${SERVER_HOST}
OC_PORT=443
OC_UDP_PORT=443
CERT_MODE=${CERT_MODE}
LE_EMAIL=${LE_EMAIL}

IMAGE_PREFIX=${IMAGE_PREFIX}
IMAGE_TAG=${IMAGE_TAG}

TUNNEL_USER=tunneluser
TUNNEL_PASS=${TUNNEL_PASS}
CAMO_SECRET=${CAMO_SECRET}

SOCKS_USER=socksuser
SOCKS_PASS=${SOCKS_PASS}

TUN_SUBNET=192.168.100.0/24

OC_INTERFACE=tun-vpn
OC_DTLS=yes
OC_PIN=

DOCKER_SUBNET=172.74.5.0/24
DOCKER_GATEWAY=172.74.5.1
OPENCONNECT_IP=172.74.5.103
XUI_IP=172.74.5.101

TZ=Europe/Moscow
EOF
chmod 600 "${OUT}"

echo ""
echo "Готово: $(pwd)/${OUT}"
echo "  SERVER_HOST  = ${SERVER_HOST}"
echo "  CERT_MODE    = ${CERT_MODE}"
echo "  IMAGE_PREFIX = ${IMAGE_PREFIX}"
echo ""
echo "Дальше:"
echo "  1. Скопируйте этот .env на VM-Server → server/.env и на VM-Client → client/.env"
echo "  2. VM-Server:  cd server && docker compose up -d --build"
echo "  3. VM-Client:  cd client && docker compose up -d --build"
echo "  4. Настройте SOCKS5 inbound/outbound в 3X-UI (см. README)."
