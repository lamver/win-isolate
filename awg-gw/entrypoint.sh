#!/usr/bin/env bash
# Kill-switch шлюз: весь исходящий трафик сетевого namespace (и контейнеров,
# подключённых через network_mode: service:awg-gw) идёт только через awg0.
# Наружу через eth0 разрешён только UDP до Endpoint сервера AmneziaWG
# и ответы на входящие соединения (проброшенные порты).
set -euo pipefail

SRC_CONF="${AWG_CONFIG:-/config/awg0.conf}"
IFACE=awg0
WORKDIR=/run/awg
CONF="$WORKDIR/$IFACE.conf"
RT_TABLE=51820

log() { echo "[awg-gw] $*"; }
die() { echo "[awg-gw] ERROR: $*" >&2; exit 1; }

[ -r "$SRC_CONF" ] || die "конфиг $SRC_CONF не найден"

mkdir -p "$WORKDIR"; chmod 700 "$WORKDIR"
umask 077

# --- разбор конфига -----------------------------------------------------------
tr -d '\r' < "$SRC_CONF" > "$WORKDIR/src.conf"

getval() { # getval <key> <file> -> значение первого вхождения, без пробелов
  awk -v k="$1" '{ kk=$0; sub(/=.*/,"",kk); gsub(/[ \t]/,"",kk) }
                 tolower(kk)==k { v=$0; sub(/^[^=]*=/,"",v); gsub(/[ \t]/,"",v); print v; exit }' "$2"
}

ENDPOINT="$(getval endpoint "$WORKDIR/src.conf")"
[ -n "$ENDPOINT" ] || die "в конфиге нет Endpoint"
EP_HOST="${ENDPOINT%:*}"
EP_PORT="${ENDPOINT##*:}"
[[ "$EP_PORT" =~ ^[0-9]+$ ]] || die "не удалось разобрать порт Endpoint: $ENDPOINT"

# Резолвим Endpoint ДО включения kill-switch (после него DNS вне туннеля закрыт)
if [[ "$EP_HOST" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
  EP_IP="$EP_HOST"
else
  EP_IP="$(dig +short A "$EP_HOST" | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n1 || true)"
  [ -n "$EP_IP" ] || die "не удалось разрезолвить $EP_HOST"
fi
log "endpoint: $EP_HOST -> $EP_IP:$EP_PORT/udp"

# DNS: из AWG_DNS, иначе из строки DNS= конфига, иначе 1.1.1.1
DNS_SERVERS="${AWG_DNS:-$(getval dns "$WORKDIR/src.conf")}"
DNS_SERVERS="${DNS_SERVERS:-1.1.1.1}"

# Рабочая копия конфига: без DNS (resolvconf в контейнере нет), Endpoint уже IP,
# Table = off — маршрутизацию настраиваем сами (см. ниже).
awk -v ep="$EP_IP:$EP_PORT" '
  { kk=$0; sub(/=.*/,"",kk); gsub(/[ \t]/,"",kk); kk=tolower(kk) }
  kk=="dns" || kk=="table" { next }
  kk=="endpoint"           { print "Endpoint = " ep; next }
  { print }
  tolower($0) ~ /^[ \t]*\[interface\][ \t]*$/ { print "Table = off" }
' "$WORKDIR/src.conf" > "$CONF"
rm -f "$WORKDIR/src.conf"

ETH="$(ip -4 route show default | awk '{print $5; exit}')"
GW="$(ip -4 route show default | awk '{print $3; exit}')"
[ -n "$ETH" ] && [ -n "$GW" ] || die "не найден default route"
log "uplink: $ETH via $GW"

# --- firewall (IPv4) ----------------------------------------------------------
iptables -F; iptables -X
iptables -P INPUT ACCEPT
iptables -P OUTPUT DROP
iptables -P FORWARD DROP

# Входящие: из туннеля новые соединения не принимаем, остальное (порты с хоста) — да
iptables -A INPUT -i "$IFACE" -m conntrack --ctstate NEW,INVALID -j DROP

# Исходящие из самого namespace (процессы контейнеров windows и awg-gw)
iptables -A OUTPUT -o lo -d 127.0.0.11 -j DROP          # встроенный DNS Docker = утечка мимо туннеля
iptables -A OUTPUT -o lo -j ACCEPT
iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -o "$IFACE" -j ACCEPT
iptables -A OUTPUT -o "$ETH" -d "$EP_IP" -p udp --dport "$EP_PORT" -j ACCEPT
iptables -A OUTPUT ! -o "$ETH" -j ACCEPT                  # мост/tap к VM внутри контейнера windows
# всё прочее через eth0 -> DROP (policy)

# Форвард (трафик VM из dockurr/windows)
iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A FORWARD -o "$IFACE" -j ACCEPT
iptables -A FORWARD -i "$ETH" ! -o "$ETH" -j ACCEPT      # входящие с хоста (RDP и т.п.) к VM
# VM -> eth0 и awg0 -> VM (новые) -> DROP (policy)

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
#  100: main без default-маршрутов (локальные сети, мост VM, /32 до endpoint)
#  200: таблица туннеля (default dev awg0)
#  300: unreachable — если awg0 упал, интернета нет вообще
ip route replace "$EP_IP/32" via "$GW" dev "$ETH"
for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do   # ответы на проброшенные порты
  ip route replace "$net" via "$GW" dev "$ETH" 2>/dev/null || true
done
ip rule del priority 100 2>/dev/null || true
ip rule del priority 200 2>/dev/null || true
ip rule del priority 300 2>/dev/null || true
ip rule add priority 100 lookup main suppress_prefixlength 0
ip rule add priority 200 lookup "$RT_TABLE"
ip rule add priority 300 unreachable

# --- поднять туннель ----------------------------------------------------------
tunnel_up() {
  awg-quick down "$CONF" >/dev/null 2>&1 || true
  awg-quick up "$CONF"
  ip route replace default dev "$IFACE" table "$RT_TABLE"
}

tunnel_up || die "awg-quick up не удался"

: > /etc/resolv.conf
IFS=',' read -ra dns_list <<< "$DNS_SERVERS"
for d in "${dns_list[@]}"; do
  [[ "$d" =~ ^[0-9]+(\.[0-9]+){3}$ ]] && echo "nameserver $d" >> /etc/resolv.conf
done
log "resolv.conf: $(tr '\n' ' ' < /etc/resolv.conf)"
log "tunnel up"

trap 'log "stopping"; awg-quick down "$CONF" || true; exit 0' TERM INT

# Сторож: если amneziawg-go умер — поднимаем заново в том же namespace
# (перезапуск контейнера сломал бы сеть у windows, см. README).
while true; do
  sleep 15 & wait $!
  if ! ip link show "$IFACE" >/dev/null 2>&1; then
    log "awg0 пропал, переподнимаю"
    tunnel_up || log "не удалось, повтор через 15с"
  fi
done
