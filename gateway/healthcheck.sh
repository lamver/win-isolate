#!/usr/bin/env bash
# healthy:
#   awg   — awg0 есть и был handshake за последние ~3 минуты
#   vless, cascade — tun0 есть и через него проходит HTTP-запрос (в каскаде — через оба хопа)
# Причина unhealthy: docker inspect --format "{{json .State.Health}}" vpn-gw
case "${GW_PROTOCOL:-awg}" in
  awg)
    ip link show awg0 >/dev/null 2>&1 || exit 1
    ping -c1 -W5 1.1.1.1 >/dev/null 2>&1 || true   # трафик, чтобы спровоцировать handshake
    hs="$(awg show awg0 latest-handshakes | awk '{print $2}' | sort -n | tail -n1)"
    [ -n "$hs" ] && [ "$hs" -gt 0 ] && [ $(( $(date +%s) - hs )) -lt 200 ]
    ;;
  vless|cascade)
    ip link show tun0 >/dev/null 2>&1 || { echo "нет tun0"; exit 1; }
    code="$(curl -s -o /dev/null -m 15 -w '%{http_code}' http://1.1.1.1/ || true)"
    [ -n "$code" ] && [ "$code" != "000" ] && exit 0
    if [ "$GW_PROTOCOL" = cascade ]; then
      hs="$(awg show hop1 latest-handshakes 2>/dev/null | awk '{print $2}' | sort -n | tail -n1)"
      if [ "${hs:-0}" -gt 0 ]; then echo "первый хоп работает, не отвечает VLESS"
      else echo "нет handshake с первым хопом (hop1.conf)"; fi
    else
      echo "VLESS не отвечает"
    fi
    exit 1
    ;;
  *) exit 1 ;;
esac
