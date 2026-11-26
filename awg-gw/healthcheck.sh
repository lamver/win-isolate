#!/usr/bin/env bash
# healthy = awg0 существует и был handshake за последние ~3 минуты
ip link show awg0 >/dev/null 2>&1 || exit 1
ping -c1 -W5 1.1.1.1 >/dev/null 2>&1 || true   # трафик, чтобы спровоцировать handshake
hs="$(awg show awg0 latest-handshakes | awk '{print $2}' | sort -n | tail -n1)"
[ -n "$hs" ] && [ "$hs" -gt 0 ] && [ $(( $(date +%s) - hs )) -lt 200 ]
