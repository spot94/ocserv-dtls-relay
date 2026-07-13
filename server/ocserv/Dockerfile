FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y \
    ocserv \
    gnutls-bin \
    certbot \
    iproute2 \
    iptables \
    openssl \
    curl \
    procps \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# TCP (контрольный канал) + UDP (DTLS) на одном порту, плюс 80 для Let's Encrypt.
EXPOSE 443/tcp 443/udp 80/tcp

ENTRYPOINT ["/entrypoint.sh"]
