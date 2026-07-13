FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y \
    openconnect \
    vpnc-scripts \
    iproute2 \
    iptables \
    curl \
    openssl \
    net-tools \
    ca-certificates \
    iputils-ping \
    netcat-openbsd \
    dnsutils \
    && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
