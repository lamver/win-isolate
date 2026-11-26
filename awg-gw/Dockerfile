# AmneziaWG gateway: userspace amneziawg-go + awg/awg-quick.
# Модуль ядра в WSL2/Docker Desktop недоступен, поэтому используется userspace-реализация.

ARG GO_VERSION=1.25
ARG ALPINE_VERSION=3.22

FROM golang:${GO_VERSION}-alpine AS build
RUN apk add --no-cache git make bash build-base linux-headers

# Лучше закрепить на конкретные теги/коммиты, когда всё заработает.
ARG AWG_GO_REF=master
ARG AWG_TOOLS_REF=master

RUN git clone --depth 1 -b "${AWG_GO_REF}" https://github.com/amnezia-vpn/amneziawg-go /src/amneziawg-go \
 && make -C /src/amneziawg-go \
 && install -Dm755 /src/amneziawg-go/amneziawg-go /out/usr/bin/amneziawg-go

RUN git clone --depth 1 -b "${AWG_TOOLS_REF}" https://github.com/amnezia-vpn/amneziawg-tools /src/amneziawg-tools \
 && make -C /src/amneziawg-tools/src \
 && make -C /src/amneziawg-tools/src install DESTDIR=/out PREFIX=/usr \
      WITH_WGQUICK=yes WITH_SYSTEMDUNITS=no WITH_BASHCOMPLETION=no

FROM alpine:${ALPINE_VERSION}
RUN apk add --no-cache bash iproute2 iptables ip6tables bind-tools
COPY --from=build /out/usr/bin/ /usr/bin/
COPY entrypoint.sh healthcheck.sh /usr/local/bin/
# на случай, если файлы сохранены в Windows с CRLF
RUN sed -i 's/\r$//' /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh \
 && chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh

ENV WG_QUICK_USERSPACE_IMPLEMENTATION=amneziawg-go
HEALTHCHECK --interval=30s --timeout=15s --start-period=20s --retries=3 CMD ["/usr/local/bin/healthcheck.sh"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
