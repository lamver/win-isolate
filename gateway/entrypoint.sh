#!/usr/bin/env bash
# Kill-switch шлюз: весь исходящий трафик сетевого namespace (и контейнеров,
# подключённых через network_mode: service:vpn-gw) идёт только через туннель.
# Наружу через eth0 разрешены только пакеты до VPN-сервера
# и ответы на входящие соединения (проброшенные порты).
#
# GW_PROTOCOL=awg   — AmneziaWG, конфиг /config/awg0.conf, интерфейс awg0
# GW_PROTOCOL=vless — VLESS через sing-box (TUN), ссылка в VLESS_URI
#                     или свой конфиг /config/sing-box.json, интерфейс tun0
# GW_PROTOCOL=cascade — AmneziaWG (/config/hop1.conf, интерфейс hop1), внутри него
#                     VLESS (настройки как у vless); трафик VM идёт через оба хопа
set -euo pipefail

PROTO="${GW_PROTOCOL:-awg}"
CASCADE=""
HOP1_IF=hop1
if [ "$PROTO" = cascade ]; then CASCADE=1; PROTO=vless; fi   # второй хоп — обычный vless
CONFIG_DIR="${CONFIG_DIR:-/config}"
WORKDIR=/run/gw
RT_TABLE=51820

log() { echo "[vpn-gw] $*"; }
die() { echo "[vpn-gw] ERROR: $*" >&2; exit 1; }

mkdir -p "$WORKDIR"; chmod 700 "$WORKDIR"
umask 077

getval() { # getval <key> <file> -> значение первого вхождения key = value, без пробелов
  awk -v k="$1" '{ kk=$0; sub(/=.*/,"",kk); gsub(/[ \t]/,"",kk) }
                 tolower(kk)==k { v=$0; sub(/^[^=]*=/,"",v); gsub(/[ \t]/,"",v); print v; exit }' "$2"
}

resolve4() { # resolve4 <host> -> IPv4
  if [[ "$1" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then echo "$1"; return; fi
  local ip
  ip="$(dig +short A "$1" | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n1 || true)"
  [ -n "$ip" ] || die "не удалось разрезолвить $1"
  echo "$ip"
}

# --- подготовка конфига протокола ----------------------------------------------
# Результат: IFACE, EP_IP, EP_PORT, EP_PROTO (udp/tcp), CONF_DNS
# Endpoint резолвится ДО включения kill-switch (после него DNS вне туннеля закрыт).
case "$PROTO" in
  awg)
    SRC_CONF="${AWG_CONFIG:-$CONFIG_DIR/awg0.conf}"
    [ -d "$SRC_CONF" ] && die "$SRC_CONF — папка, а не файл: Docker создал её, потому что конфига на хосте не было. Удали папку и положи awg0.conf"
    [ -r "$SRC_CONF" ] || die "конфиг $SRC_CONF не найден"
    IFACE=awg0
    CONF="$WORKDIR/$IFACE.conf"
    tr -d '\r' < "$SRC_CONF" > "$WORKDIR/src.conf"
    BOM=$'\xef\xbb\xbf'
    sed -i "1s/^$BOM//" "$WORKDIR/src.conf"   # BOM, если файл сохранён Блокнотом

    ENDPOINT="$(getval endpoint "$WORKDIR/src.conf")"
    [ -n "$ENDPOINT" ] || die "в конфиге нет Endpoint"
    EP_HOST="${ENDPOINT%:*}"
    EP_PORT="${ENDPOINT##*:}"
    [[ "$EP_PORT" =~ ^[0-9]+$ ]] || die "не удалось разобрать порт Endpoint: $ENDPOINT"
    EP_IP="$(resolve4 "$EP_HOST")"
    EP_PROTO=udp
    CONF_DNS="$(getval dns "$WORKDIR/src.conf")"
    # адрес шлюза внутри VPN (первый IPv4 из Address = 10.8.1.8/32, ...)
    AWG_ADDR="$(getval address "$WORKDIR/src.conf" | tr ',' '\n' \
                | grep -E '^[0-9]+(\.[0-9]+){3}' | head -n1 | cut -d/ -f1 || true)"

    # Рабочая копия: без DNS (resolvconf в контейнере нет), Endpoint уже IP,
    # Table = off — маршрутизацию настраиваем сами (см. ниже).
    awk -v ep="$EP_IP:$EP_PORT" '
      { kk=$0; sub(/=.*/,"",kk); gsub(/[ \t]/,"",kk); kk=tolower(kk) }
      kk=="dns" || kk=="table" { next }
      kk=="endpoint"           { print "Endpoint = " ep; next }
      { print }
      tolower($0) ~ /^[ \t]*\[interface\][ \t]*$/ { print "Table = off" }
    ' "$WORKDIR/src.conf" > "$CONF"
    rm -f "$WORKDIR/src.conf"
    ;;

  vless)
    # shellcheck source=vless-config.sh
    source /usr/local/bin/vless-config.sh
    IFACE=tun0
    CONF="$WORKDIR/sing-box.json"
    EP_PROTO=tcp
    CONF_DNS=""
    CUSTOM="$CONFIG_DIR/sing-box.json"

    if [ -n "${VLESS_URI:-}" ]; then
      vless_parse "$VLESS_URI"
      EP_HOST="$V_HOST"; EP_PORT="$V_PORT"
      EP_IP="$(resolve4 "$EP_HOST")"
      singbox_config "$(vless_outbound "$EP_IP")" "$IFACE" > "$CONF"
      log "vless: ${V_NAME:-без имени}, type=${Q[type]:-tcp}, security=${Q[security]:-none}"
    elif [ -r "$CUSTOM" ]; then
      # Свой конфиг: берём первый vless outbound, подменяем server на IP,
      # TUN-inbound принудительно без auto_route и с нашим именем интерфейса.
      EP_HOST="$(jq -r '[.outbounds[] | select(.type=="vless")][0].server // empty' "$CUSTOM")"
      EP_PORT="$(jq -r '[.outbounds[] | select(.type=="vless")][0].server_port // empty' "$CUSTOM")"
      [ -n "$EP_HOST" ] && [ -n "$EP_PORT" ] || die "в $CUSTOM нет vless outbound с server/server_port"
      jq -e '[.inbounds[]? | select(.type=="tun")] | length == 1' "$CUSTOM" >/dev/null \
        || die "в $CUSTOM должен быть ровно один inbound типа tun"
      EP_IP="$(resolve4 "$EP_HOST")"
      jq --arg ip "$EP_IP" --arg tun "$IFACE" '
        (.outbounds | map(.type == "vless") | index(true)) as $i
        | .outbounds[$i].server = $ip
        | (.inbounds[] | select(.type=="tun")) |= (.interface_name = $tun | .auto_route = false
                                                   | del(.auto_redirect, .strict_route))
      ' "$CUSTOM" > "$CONF"
      log "vless: свой конфиг $CUSTOM"
    else
      die "для GW_PROTOCOL=${GW_PROTOCOL} задай VLESS_URI или положи $CUSTOM"
    fi
    if [ -n "$CASCADE" ]; then   # соединение с VLESS-сервером — только через первый хоп
      jq --arg dev "$HOP1_IF" '
        (.outbounds | map(.type == "vless") | index(true)) as $i
        | .outbounds[$i].bind_interface = $dev
      ' "$CONF" > "$CONF.tmp"
      mv "$CONF.tmp" "$CONF"
    fi
    sing-box check -c "$CONF" || die "sing-box check: конфиг невалиден"
    ;;

  *) die "неизвестный GW_PROTOCOL=$PROTO (нужен awg, vless или cascade)" ;;
esac
log "protocol: ${GW_PROTOCOL:-awg}, endpoint: ${EP_HOST} -> $EP_IP:$EP_PORT/$EP_PROTO"

# --- каскад: первый хоп AmneziaWG (hop1.conf) ----------------------------------
if [ -n "$CASCADE" ]; then
  HOP1_SRC="$CONFIG_DIR/hop1.conf"
  HOP1_CONF="$WORKDIR/$HOP1_IF.conf"
  [ -f "$HOP1_SRC" ] && [ -r "$HOP1_SRC" ] || die "для GW_PROTOCOL=cascade нужен файл $HOP1_SRC (конфиг AmneziaWG первого хопа)"
  tr -d '\r' < "$HOP1_SRC" > "$WORKDIR/src.conf"
  BOM=$'\xef\xbb\xbf'
  sed -i "1s/^$BOM//" "$WORKDIR/src.conf"

  ENDPOINT="$(getval endpoint "$WORKDIR/src.conf")"
  [ -n "$ENDPOINT" ] || die "в hop1.conf нет Endpoint"
  HOP1_EP_PORT="${ENDPOINT##*:}"
  [[ "$HOP1_EP_PORT" =~ ^[0-9]+$ ]] || die "не удалось разобрать порт Endpoint в hop1.conf: $ENDPOINT"
  HOP1_EP_IP="$(resolve4 "${ENDPOINT%:*}")"
  # Маршрут к VLESS-серверу ведёт в hop1; при общем IP туда же ушли бы и пакеты самого hop1.
  [ "$HOP1_EP_IP" != "$EP_IP" ] || die "оба хопа каскада на одном сервере ($EP_IP): нужны разные"
  # только IPv4: IPv6 через первый хоп не используется
  HOP1_ADDR="$(sed -n 's/^[ \t]*[Aa]ddress[ \t]*=//p' "$WORKDIR/src.conf" | tr ',' '\n' | tr -d ' \t' \
                | grep -E '^[0-9]+(\.[0-9]+){3}(/[0-9]+)?$' | paste -sd, - || true)"
  [ -n "$HOP1_ADDR" ] || die "в hop1.conf нет IPv4 в Address"
  HOP1_MTU="$(getval mtu "$WORKDIR/src.conf")"

  awk -v ep="$HOP1_EP_IP:$HOP1_EP_PORT" -v addr="$HOP1_ADDR" -v mtu="${HOP1_MTU:-1280}" '
    { kk=$0; sub(/=.*/,"",kk); gsub(/[ \t]/,"",kk); kk=tolower(kk) }
    kk=="dns" || kk=="table" || kk=="address" || kk=="mtu" { next }
    kk=="endpoint"     { print "Endpoint = " ep; next }
    kk=="allowedips"   { print "AllowedIPs = 0.0.0.0/0"; next }
    { print }
    kk=="[interface]"  { print "Table = off"; print "Address = " addr; print "MTU = " mtu }
  ' "$WORKDIR/src.conf" > "$HOP1_CONF"
  rm -f "$WORKDIR/src.conf"
  log "каскад: AmneziaWG $HOP1_EP_IP:$HOP1_EP_PORT/udp -> VLESS $EP_IP:$EP_PORT/$EP_PROTO"
fi

# --- входящие из VPN (VPN_INBOUND_RDP, VPN_INBOUND_SSH) ----------------------
# Подсеть VPN (TUN_NET) маршрутизируется в туннель всегда — иначе адреса вида
# 10.8.1.x ушли бы в маршрут 10.0.0.0/8 via eth0 (см. policy routing ниже).
TUN_NET=""
if [ "$PROTO" = awg ] && [ -n "${AWG_ADDR:-}" ]; then
  TUN_NET="${VPN_INBOUND_SRC:-${AWG_ADDR%.*}.0/24}"
fi
is_on() { case "${1:-off}" in on|ON|On|true|1|yes) return 0 ;; *) return 1 ;; esac; }

# порты VM, открытые для подсети VPN: "proto:port"
INBOUND=()
is_on "${VPN_INBOUND_RDP:-}" && INBOUND+=(tcp:3389 udp:3389)
is_on "${VPN_INBOUND_SSH:-}" && INBOUND+=(tcp:22)
VM_IP="${VM_IP:-20.20.20.21}"
if [ "${#INBOUND[@]}" -gt 0 ]; then
  [ "$PROTO" = awg ] || die "VPN_INBOUND_RDP/VPN_INBOUND_SSH работают только с GW_PROTOCOL=awg"
  [ -n "$TUN_NET" ] || die "VPN_INBOUND_*: не найден Address в конфиге AmneziaWG"
  log "входящие из VPN $TUN_NET -> $AWG_ADDR -> VM $VM_IP: ${INBOUND[*]}"
fi

# DNS: из GW_DNS, иначе из DNS= конфига AmneziaWG, иначе 1.1.1.1
DNS_SERVERS="${GW_DNS:-${CONF_DNS:-1.1.1.1}}"

ETH="$(ip -4 route show default | awk '{print $5; exit}')"
GW="$(ip -4 route show default | awk '{print $3; exit}')"
[ -n "$ETH" ] && [ -n "$GW" ] || die "не найден default route"
log "uplink: $ETH via $GW"

# --- firewall (IPv4) ----------------------------------------------------------
iptables -F; iptables -X
iptables -P INPUT ACCEPT
iptables -P OUTPUT DROP
iptables -P FORWARD DROP

# Входящие: из туннеля AmneziaWG новые соединения не принимаем, остальное
# (проброшенные с хоста порты) — да. Для sing-box tun0 — его собственный стек.
if [ "${#INBOUND[@]}" -gt 0 ]; then   # ping шлюза из VPN — для проверки связи
  iptables -A INPUT -i "$IFACE" -s "$TUN_NET" -p icmp --icmp-type echo-request -j ACCEPT
fi
[ "$PROTO" = awg ] && iptables -A INPUT -i "$IFACE" -m conntrack --ctstate NEW,INVALID -j DROP

# Исходящие из самого namespace (процессы контейнеров windows и vpn-gw)
iptables -A OUTPUT -o lo -d 127.0.0.11 -j DROP          # встроенный DNS Docker = утечка мимо туннеля
iptables -A OUTPUT -o lo -j ACCEPT
iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -o "$IFACE" -j ACCEPT
if [ -n "$CASCADE" ]; then
  # наружу — только первый хоп; внутри него — только соединение с VLESS-сервером
  iptables -A OUTPUT -o "$ETH" -d "$HOP1_EP_IP" -p udp --dport "$HOP1_EP_PORT" -j ACCEPT
  iptables -A OUTPUT -o "$HOP1_IF" -d "$EP_IP" -p "$EP_PROTO" --dport "$EP_PORT" -j ACCEPT
  iptables -A OUTPUT -o "$HOP1_IF" -j DROP
  iptables -A FORWARD -o "$HOP1_IF" -j DROP
  iptables -A INPUT -i "$HOP1_IF" -m conntrack --ctstate NEW,INVALID -j DROP
else
  iptables -A OUTPUT -o "$ETH" -d "$EP_IP" -p "$EP_PROTO" --dport "$EP_PORT" -j ACCEPT
fi
iptables -A OUTPUT ! -o "$ETH" -j ACCEPT                  # мост/tap к VM внутри контейнера windows
# всё прочее через eth0 -> DROP (policy)

# Форвард (трафик VM из dockurr/windows)
iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A FORWARD -o "$IFACE" -j ACCEPT
iptables -A FORWARD -i "$ETH" ! -o "$ETH" -j ACCEPT      # входящие с хоста (RDP и т.п.) к VM
# Из подсети VPN к VM: адрес шлюза в VPN:порт -> VM:порт, только перечисленные порты
for pp in "${INBOUND[@]}"; do
  p="${pp%%:*}"; port="${pp##*:}"
  iptables -t nat -A PREROUTING -i "$IFACE" -s "$TUN_NET" -d "$AWG_ADDR" -p "$p" --dport "$port" \
    -j DNAT --to-destination "$VM_IP:$port"
  iptables -A FORWARD -i "$IFACE" -s "$TUN_NET" -d "$VM_IP" -p "$p" --dport "$port" \
    -m conntrack --ctstate NEW -j ACCEPT
done
# VM -> eth0 и туннель -> VM (прочие новые) -> DROP (policy)

iptables -t nat -A POSTROUTING -o "$IFACE" -j MASQUERADE

# --- firewall (IPv6): только lo и туннель ------------------------------------
ip6tables -F; ip6tables -X
ip6tables -P INPUT DROP
ip6tables -P OUTPUT DROP
ip6tables -P FORWARD DROP
ip6tables -A INPUT  -i lo -j ACCEPT
ip6tables -A OUTPUT -o lo -j ACCEPT
ip6tables -A INPUT  -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -A OUTPUT -o "$IFACE" -j ACCEPT

# --- policy routing (второй уровень kill-switch) ------------------------------
# main table: default via eth0 остаётся (его ищет dockurr), но в него ничего не попадает:
#  100: main без default-маршрутов (локальные сети, мост VM, /32 до сервера)
#  200: таблица туннеля (default dev $IFACE)
#  300: unreachable — если туннель упал, интернета нет вообще
if [ -n "$CASCADE" ]; then
  ip route replace "$HOP1_EP_IP/32" via "$GW" dev "$ETH"
  # запасной маршрут: пока hop1 не поднят, VLESS-сервер недоступен (а не через eth0/tun0)
  ip route replace unreachable "$EP_IP/32" metric 9999
else
  ip route replace "$EP_IP/32" via "$GW" dev "$ETH"
fi
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do   # ответы на проброшенные порты
  ip route replace "$net" via "$GW" dev "$ETH" 2>/dev/null || true
done
for prio in 100 200 300; do ip rule del priority "$prio" 2>/dev/null || true; done
ip rule add priority 100 lookup main suppress_prefixlength 0
ip rule add priority 200 lookup "$RT_TABLE"
ip rule add priority 300 unreachable

# --- поднять туннель ----------------------------------------------------------
SB_PID=""

tunnel_up() {
  case "$PROTO" in
    awg)
      awg-quick down "$CONF" >/dev/null 2>&1 || true
      awg-quick up "$CONF" || return 1
      ;;
    vless)
      if [ -n "$CASCADE" ]; then
        awg-quick down "$HOP1_CONF" >/dev/null 2>&1 || true
        awg-quick up "$HOP1_CONF" || { log "не поднялся первый хоп (hop1.conf)"; return 1; }
        ip route replace "$EP_IP/32" dev "$HOP1_IF" || return 1
      fi
      if [ -n "$SB_PID" ]; then kill "$SB_PID" 2>/dev/null || true; wait "$SB_PID" 2>/dev/null || true; fi
      sing-box run -c "$CONF" &
      SB_PID=$!
      local i
      for i in $(seq 1 20); do
        ip link show "$IFACE" >/dev/null 2>&1 && break
        kill -0 "$SB_PID" 2>/dev/null || return 1
        sleep 0.5
      done
      ip link show "$IFACE" >/dev/null 2>&1 || return 1
      ;;
  esac
  ip route replace default dev "$IFACE" table "$RT_TABLE"
  [ -z "$TUN_NET" ] || ip route replace "$TUN_NET" dev "$IFACE"   # подсеть VPN — в туннель
}

tunnel_down() {
  case "$PROTO" in
    awg)   awg-quick down "$CONF" || true ;;
    vless)
      [ -z "$SB_PID" ] || kill "$SB_PID" 2>/dev/null || true
      [ -z "$CASCADE" ] || awg-quick down "$HOP1_CONF" || true
      ;;
  esac
}

tunnel_up || die "не удалось поднять туннель (${GW_PROTOCOL:-awg})"

: > /etc/resolv.conf
IFS=',' read -ra dns_list <<< "$DNS_SERVERS"
for d in "${dns_list[@]}"; do
  d="${d// /}"
  [[ "$d" =~ ^[0-9]+(\.[0-9]+){3}$ ]] && echo "nameserver $d" >> /etc/resolv.conf
done
[ -s /etc/resolv.conf ] || echo "nameserver 1.1.1.1" > /etc/resolv.conf
log "resolv.conf: $(tr '\n' ' ' < /etc/resolv.conf)"
log "tunnel up ($IFACE)"

trap 'log "stopping"; tunnel_down; exit 0' TERM INT

# Сторож: если туннель пропал — поднимаем заново в том же namespace
# (перезапуск контейнера сломал бы сеть у windows, см. README).
while true; do
  sleep 15 & wait $!
  if ! ip link show "$IFACE" >/dev/null 2>&1 \
     || { [ "$PROTO" = vless ] && ! kill -0 "$SB_PID" 2>/dev/null; } \
     || { [ -n "$CASCADE" ] && ! ip link show "$HOP1_IF" >/dev/null 2>&1; }; then
    log "туннель пропал, переподнимаю"
    tunnel_up || log "не удалось, повтор через 15с"
  fi
done
