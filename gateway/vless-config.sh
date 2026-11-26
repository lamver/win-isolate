#!/usr/bin/env bash
# Функции для VLESS: разбор ссылки vless:// и генерация конфига sing-box.
# Подключается из entrypoint.sh через `source`.

urldecode() { printf '%b' "${1//%/\\x}"; }

# vless_parse <uri> -> V_UUID, V_HOST, V_PORT, V_NAME, ассоциативный массив Q (параметры)
vless_parse() {
  local uri="$1" rest userinfo hostpart query="" p k v
  [[ "$uri" == vless://* ]] || die "VLESS_URI должен начинаться с vless://"
  rest="${uri#vless://}"
  V_NAME=""; [[ "$rest" == *#* ]] && V_NAME="$(urldecode "${rest#*#}")"
  rest="${rest%%#*}"
  userinfo="${rest%%@*}"
  hostpart="${rest#*@}"
  [[ "$hostpart" == *\?* ]] && query="${hostpart#*\?}"
  hostpart="${hostpart%%\?*}"; hostpart="${hostpart%/}"
  [[ "$hostpart" == \[* ]] && die "IPv6-адрес сервера в VLESS_URI не поддерживается"

  V_UUID="$(urldecode "$userinfo")"
  V_HOST="${hostpart%:*}"
  V_PORT="${hostpart##*:}"
  [[ "$V_PORT" =~ ^[0-9]+$ ]] || die "не удалось разобрать порт в VLESS_URI"

  declare -gA Q=()
  local -a pairs=()
  IFS='&' read -ra pairs <<< "$query"
  for p in "${pairs[@]}"; do
    [ -n "$p" ] || continue
    k="${p%%=*}"; v=""; [[ "$p" == *=* ]] && v="${p#*=}"
    Q["$k"]="$(urldecode "$v")"
  done
}

# vless_outbound <server_ip> -> JSON outbound sing-box (после vless_parse)
vless_outbound() {
  local ip="$1"
  local type="${Q[type]:-tcp}" sec="${Q[security]:-none}"
  local sni="${Q[sni]:-${Q[host]:-$V_HOST}}"
  local fp="${Q[fp]:-}"
  [ "$sec" = "reality" ] && fp="${fp:-chrome}"

  case "$type" in
    tcp|raw)
      [ "${Q[headerType]:-none}" = "none" ] || die "VLESS type=tcp с headerType=${Q[headerType]} не поддерживается"
      type=tcp ;;
    ws|grpc|httpupgrade) ;;
    xhttp|splithttp) die "транспорт $type есть только в Xray, sing-box его не поддерживает" ;;
    *) die "транспорт type=$type не поддерживается (нужен tcp, ws, grpc или httpupgrade)" ;;
  esac
  case "$sec" in none|tls|reality) ;; *) die "security=$sec не поддерживается" ;; esac
  [ "$sec" != "reality" ] || [ -n "${Q[pbk]:-}" ] || die "для security=reality нужен параметр pbk"

  jq -n \
    --arg ip "$ip" --arg port "$V_PORT" --arg uuid "$V_UUID" \
    --arg flow "${Q[flow]:-}" --arg type "$type" --arg sec "$sec" \
    --arg sni "$sni" --arg fp "$fp" --arg alpn "${Q[alpn]:-}" \
    --arg pbk "${Q[pbk]:-}" --arg sid "${Q[sid]:-}" \
    --arg path "${Q[path]:-/}" --arg host "${Q[host]:-}" --arg svc "${Q[serviceName]:-}" '
    {type: "vless", tag: "proxy", server: $ip, server_port: ($port | tonumber), uuid: $uuid}
    + (if $flow != "" then {flow: $flow} else {} end)
    + (if $sec == "none" then {} else
        {tls: (
          {enabled: true, server_name: $sni}
          + (if $fp   != "" then {utls: {enabled: true, fingerprint: $fp}} else {} end)
          + (if $alpn != "" then {alpn: ($alpn | split(","))} else {} end)
          + (if $sec == "reality" then {reality: {enabled: true, public_key: $pbk, short_id: $sid}} else {} end)
        )}
      end)
    + (if   $type == "ws" then {transport: ({type: "ws", path: $path}
                                  + (if $host != "" then {headers: {Host: $host}} else {} end))}
       elif $type == "httpupgrade" then {transport: ({type: "httpupgrade", path: $path}
                                  + (if $host != "" then {host: $host} else {} end))}
       elif $type == "grpc" then {transport: {type: "grpc", service_name: $svc}}
       else {} end)'
}

# singbox_config <outbound_json> <tun_iface> -> полный конфиг sing-box.
# TUN без auto_route: маршрутизацию и kill-switch настраивает entrypoint.sh.
singbox_config() {
  jq -n --argjson ob "$1" --arg tun "$2" --arg lvl "${SINGBOX_LOG_LEVEL:-warn}" '{
    log: {level: $lvl, timestamp: true},
    inbounds: [{
      type: "tun", tag: "tun-in", interface_name: $tun,
      address: ["172.19.0.1/30"], mtu: 1500,
      auto_route: false, stack: "gvisor"
    }],
    outbounds: [$ob],
    route: {final: "proxy"}
  }'
}
