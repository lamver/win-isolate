#!/usr/bin/env bash
# healthy:
#   awg   — awg0 есть и был handshake за последние ~3 минуты
#   vless — tun0 есть и через него проходит HTTP-запрос
case "${GW_PROTOCOL:-awg}" in
  awg)
    ip link show awg0 >/dev/null 2>&1 || exit 1
    ping -c1 -W5 1.1.1.1 >/dev/null 2>&1 || true   # трафик, чтобы спровоцировать handshake
    hs="$(awg show awg0 latest-handshakes | awk '{print $2}' | sort -n | tail -n1)"
    [ -n "$hs" ] && [ "$hs" -gt 0 ] && [ $(( $(date +%s) - hs )) -lt 200 ]
    ;;
  vless)
    ip link show tun0 >/dev/null 2>&1 || exit 1
    code="$(curl -s -o /dev/null -m 15 -w '%{http_code}' http://1.1.1.1/ || true)"
    [ -n "$code" ] && [ "$code" != "000" ]
    ;;
  *) exit 1 ;;
esac
