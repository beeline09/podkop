# shellcheck disable=SC2034
#######################################
# VPN subscription support.
#
# A subscription is a UCI section of type "subscription" holding a link
# (option url) provided by the user. Nothing about a particular provider is
# hardcoded: the response format is auto-detected (Xray/MantaRay profile
# array, sing-box JSON, base64 or plain link list), redirects are followed
# by curl (-L), and User-Agent fallbacks are tried until the body parses.
#
# Protocol support matrix:
#   supported   -> converted to sing-box outbounds and kept
#   unsupported -> dropped with a warning, never fatal
# After parsing, every kept node is validated by the installed sing-box
# binary itself (sing-box check), so only outbounds this exact build accepts
# ever reach the generated configuration.
#
# If everything rots (fetch fails / all nodes unsupported), sections fall
# back to DIRECT — the router keeps working.
#
# Cache: $SUBSCRIPTION_CACHE_DIR/<sid>.json
#   {"format": "...", "updated_at": ..., "nodes": [
#     {"index": N, "name": "...", "is_auto": true|false,
#      "link": "vless://..."                                    (links)
#      | "outbound": {...}                                      (single server)
#      | "servers": [{"outbound": {...}}, ...], "probe_interval": "10s" }
#   ]}
#######################################

SUBSCRIPTION_DEFAULT_UA="MantaRay/2.36.14"
SUBSCRIPTION_FALLBACK_UA="v2rayN/7.10.0"

subscription_get_device_model() {
    local model=""
    if [ -r /tmp/sysinfo/model ]; then
        model="$(head -n 1 /tmp/sysinfo/model 2> /dev/null | sed -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//')"
    fi
    [ -z "$model" ] && model="$(uname -m 2> /dev/null || echo unknown)"
    printf '%s\n' "$model"
}

subscription_get_ver_os() {
    local ver=""
    if [ -r /etc/os-release ]; then
        ver="$(sed -n 's/^VERSION_ID=["'\'']*\([^"'\'']*\)["'\'']*$/\1/p' /etc/os-release | head -n 1)"
    fi
    [ -z "$ver" ] && ver="$(uname -r 2> /dev/null || echo unknown)"
    printf '%s\n' "$ver"
}

subscription_get_hwid() {
    local custom_hwid="$1"
    if [ -n "$custom_hwid" ]; then
        printf '%s\n' "$custom_hwid"
        return 0
    fi

    # A generated HWID is stored once and reused forever: providers count
    # every distinct HWID as a separate device, so it must never drift
    # (MAC changes, re-flashes, container recreation)
    local hwid_file="$SUBSCRIPTION_CACHE_DIR/hwid"
    if [ -s "$hwid_file" ]; then
        cat "$hwid_file"
        return 0
    fi

    local mac="" iface addr
    for iface in br-lan eth0 lan; do
        addr="/sys/class/net/$iface/address"
        if [ -r "$addr" ]; then
            mac="$(tr -d ":\015\012" < "$addr" 2> /dev/null | tr 'A-F' 'a-f')"
            [ -n "$mac" ] && [ "$mac" != "000000000000" ] && break
            mac=""
        fi
    done
    [ -z "$mac" ] && mac="$(hostname 2> /dev/null || echo openwrt)"

    local hwid
    hwid="$(printf '%s:%s' "$mac" "$(subscription_get_device_model)" | md5sum | cut -c1-16)"

    mkdir -p "$SUBSCRIPTION_CACHE_DIR" 2> /dev/null
    printf '%s\n' "$hwid" > "$hwid_file" 2> /dev/null

    printf '%s\n' "$hwid"
}

subscription_get_user_agent() {
    if [ -n "$1" ]; then
        printf '%s\n' "$1"
    else
        printf '%s\n' "$SUBSCRIPTION_DEFAULT_UA"
    fi
}

# Prints the proxy address for subscription updates (empty = direct).
# Used together with the service mixed inbound created when
# "subscription_update_via_vpn" (or "download_lists_via_proxy") is enabled.
subscription_get_update_proxy_address() {
    local via_vpn
    config_get_bool via_vpn "settings" "subscription_update_via_vpn" 0
    if [ "$via_vpn" -eq 1 ]; then
        printf '%s:%s\n' "$SB_SERVICE_MIXED_INBOUND_ADDRESS" "$SB_SERVICE_MIXED_INBOUND_PORT"
        return 0
    fi
    get_service_proxy_address
}

# Proxy attempt order for a fetch mode: __direct__ token = direct connection
#   auto   -> configured proxy first, then direct
#   direct -> direct only
#   vpn    -> configured proxy only
_subscription_fetch_order() {
    local fetch_via="$1" proxy="$2"

    case "$fetch_via" in
    direct)
        printf '%s\n' "__direct__"
        ;;
    vpn)
        if [ -n "$proxy" ]; then
            printf '%s\n' "$proxy"
        else
            log "fetch_via=vpn but no VPN proxy is configured, falling back to direct" "warn"
            printf '%s\n' "__direct__"
        fi
        ;;
    *)
        printf '%s\n' "$proxy"
        printf '%s\n' "__direct__"
        ;;
    esac
}

_subscription_fetch_once() {
    local url="$1" body="$2" ua="$3" hwid="$4" proxy="$5"
    local code

    if [ -n "$proxy" ]; then
        code="$(curl -sL --connect-timeout 10 --max-time 30 -x "http://$proxy" \
            -H "User-Agent: $ua" ${hwid:+-H "x-hwid: $hwid"} \
            -o "$body" -w '%{http_code}' "$url")"
    else
        code="$(curl -sL --connect-timeout 10 --max-time 30 \
            -H "User-Agent: $ua" ${hwid:+-H "x-hwid: $hwid"} \
            -o "$body" -w '%{http_code}' "$url")"
    fi

    printf '%s\n' "$code"
}

_subscription_is_auto_name() {
    echo "$1" | grep -qi "auto" || \
        echo "$1" | grep -q "автовыбор\|Автовыбор\|АВТОВЫБОР"
}

_subscription_url_decode() {
    printf '%b' "$(echo "$1" | sed 's/+/ /g; s/%/\\x/g')"
}

_subscription_detect_format() {
    local body="$1"

    if jq -e 'type == "array" and length > 0 and (.[0] | type == "object") and (.[0] | has("outbounds")) and (.[0] | has("remarks"))' "$body" > /dev/null 2>&1; then
        printf 'mantaray\n'
        return 0
    fi

    if jq -e 'type == "object" and (.outbounds | type == "array") and (.outbounds | length > 0) and (.outbounds[0] | has("type"))' "$body" > /dev/null 2>&1; then
        printf 'singbox\n'
        return 0
    fi

    if grep -q "://" "$body" 2> /dev/null; then
        printf 'links\n'
        return 0
    fi

    if base64 -d < "$body" 2> /dev/null | grep -q "://"; then
        printf 'base64\n'
        return 0
    fi

    return 1
}

# jq snippet: converts an Xray outbound into a sing-box outbound.
# The endpoint lives either in settings.vnext[0] (vless/vmess/trojan/
# hysteria2) or in settings.servers[0] (shadowsocks/hysteria1/socks/http).
# sing-box "hysteria" (v1) uses auth_str and REQUIRES up_mbps + down_mbps.
_SUB_X2SB_JQ='
def _tls:
  (.streamSettings.tlsSettings // {}) as $t |
  (.streamSettings.realitySettings // {}) as $r |
  {enabled: true}
  + (if ($t.serverName // $r.serverName // "") != "" then {server_name: ($t.serverName // $r.serverName)} else {} end)
  + (if ($t.allowInsecure // false) == true then {insecure: true} else {} end)
  + (if (($t.alpn // []) | length) > 0 then {alpn: $t.alpn} else {} end)
  + (if (($t.fingerprint // $r.fingerprint // "") != "") then {utls: {enabled: true, fingerprint: ($t.fingerprint // $r.fingerprint)}} else {} end)
  + (if .streamSettings.security == "reality" then {reality: {enabled: true, public_key: ($r.publicKey // ""), short_id: ($r.shortId // "")}} else {} end);
def _sb:
  ((.settings.vnext[0] // .settings.servers[0]) // null) as $v |
  if $v == null then
    empty
  else
    {type: .protocol, server: $v.address, server_port: $v.port}
    + (if (($v.users[0].id // "") != "") then {uuid: $v.users[0].id} else {} end)
    + (if (($v.users[0].flow // "") != "") then {flow: $v.users[0].flow} else {} end)
    + (if (($v.users[0].alterId // 0) != 0) then {alter_id: $v.users[0].alterId} else {} end)
    + (if (($v.users[0].security // "") != "") then {security: $v.users[0].security} else {} end)
    + (if (($v.users[0].user // "") != "") then {username: $v.users[0].user} else {} end)
    + (if (($v.users[0].pass // "") != "") then {password: $v.users[0].pass} else {} end)
    + (if (($v.password // "") != "") then {password: $v.password} else {} end)
    + (if (($v.auth_str // "") != "") then {auth_str: $v.auth_str} else {} end)
    + (if (($v.method // "") != "") then {method: $v.method} else {} end)
    + (if (($v.up_mbps // 0) != 0) then {up_mbps: $v.up_mbps} else {} end)
    + (if (($v.down_mbps // 0) != 0) then {down_mbps: $v.down_mbps} else {} end)
    + (if .protocol == "socks" then {version: "5"} else {} end)
    + (if .streamSettings.security == "tls" or .streamSettings.security == "reality" then {tls: _tls} else {} end)
    + (if .streamSettings.network == "ws" then {transport: ({type: "ws", path: (.streamSettings.wsSettings.path // "/")} + (if (.streamSettings.wsSettings.host // "") != "" then {headers: {Host: .streamSettings.wsSettings.host}} else {} end))}
       elif .streamSettings.network == "httpupgrade" then {transport: {type: "httpupgrade", path: (.streamSettings.httpupgradeSettings.path // "/"), host: (.streamSettings.httpupgradeSettings.host // "")}}
       elif .streamSettings.network == "http" then {transport: ({type: "http", path: (.streamSettings.httpSettings.path // "/")} + (if ((.streamSettings.httpSettings.host // []) | length) > 0 then {headers: {Host: (.streamSettings.httpSettings.host | if type == "array" then .[0] else . end)}} else {} end))}
       elif .streamSettings.network == "grpc" then {transport: {type: "grpc", service_name: (.streamSettings.grpcSettings.serviceName // "")}}
       else {} end)
  end;
'

# Protocols podkop can actually convert: everything else (freedom, blackhole,
# loopback, wireguard, tuic, ssr, naive, dns, ...) is dropped with a warning.
_SUB_MANTARAY_FILTER='
[ .[] | (.observatory.probeInterval // "") as $pi |
  ([ .outbounds[]?
     | select(.protocol as $p |
        ("vless|vmess|trojan|shadowsocks|socks|http|hysteria|hysteria2" | split("|") | index($p)))
     | select(((.streamSettings.network // "tcp") != "xhttp") and ((.streamSettings.network // "tcp") != "splithttp"))
     | _sb ]) as $srv |
  select(($srv | length) > 0) |
  { name: .remarks,
    is_auto: ((.remarks | contains("Автовыбор")) or (.remarks | contains("автовыбор")) or (.remarks | contains("АВТОВЫБОР")) or (.remarks | ascii_downcase | contains("auto"))),
    probe_interval: $pi,
    servers: [ $srv[] | {outbound: .} ] } ]
'

_SUB_SINGBOX_FILTER='
[ .outbounds[]?
  | select((.type != "direct") and (.type != "block") and (.type != "dns") and (.type != "urltest") and (.type != "selector"))
  | { name: (.tag // "node"), is_auto: ((.tag // "") | ascii_downcase | contains("auto")), outbound: . } ]
| to_entries | map(.value + {index: .key})
'

_subscription_parse_links() {
    local body="$1" was_b64="$2" nodes_file="$3"
    local tmp
    tmp="$(mktemp)"

    if [ "$was_b64" = "1" ]; then
        base64 -d < "$body" 2> /dev/null | tr -d "\015" > "$tmp.body"
    else
        tr -d "\015" < "$body" > "$tmp.body"
    fi

    grep "://" "$tmp.body" > "$tmp.links"

    local i=0 line scheme host frag name auto
    : > "$tmp.nodes"
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        scheme="${line%%://*}"
        host="$(echo "$line" | sed -e 's#^[^:/]*://##' -e 's#^[^@]*@##' -e 's#[/:?#].*##')"
        # placeholder links (e.g. "app.deprecated") are not real servers
        case "$host" in
        app.deprecated) continue ;;
        esac
        # only schemes the facade can convert without aborting
        case "$scheme" in
        vless | trojan | ss | socks4 | socks4a | socks5 | hysteria2 | hy2) ;;
        *)
            log "Link scheme '$scheme' is not supported, node skipped" "warn"
            continue
            ;;
        esac
        case "$line" in
        *"#"*) name="$(_subscription_url_decode "${line##*#}")" ;;
        *) name="" ;;
        esac
        [ -z "$name" ] && name="$scheme-node-$i"
        if _subscription_is_auto_name "$name"; then auto=1; else auto=0; fi
        jq -cn --arg name "$name" --arg link "$line" --argjson auto "$auto" --argjson i "$i" \
            '{index: $i, name: $name, is_auto: $auto, link: $link}' >> "$tmp.nodes"
        i=$((i + 1))
    done < "$tmp.links"

    if [ "$i" -eq 0 ]; then
        rm -f "$tmp" "$tmp.body" "$tmp.links" "$tmp.nodes"
        return 1
    fi

    jq -s '.' "$tmp.nodes" > "$nodes_file"
    rm -f "$tmp" "$tmp.body" "$tmp.links" "$tmp.nodes"
    return 0
}

# Parses the fetched body, writes the cache JSON to $3, prints the format.
_subscription_parse() {
    local sid="$1" body="$2" cache_out="$3"
    local fmt

    fmt="$(_subscription_detect_format "$body")" || {
        log "Subscription '$sid': cannot detect the response format" "warn"
        return 1
    }

    local nodes_file
    nodes_file="$(mktemp)"

    case "$fmt" in
    mantaray)
        jq -c "${_SUB_X2SB_JQ}${_SUB_MANTARAY_FILTER}" "$body" > "$nodes_file"
        ;;
    singbox)
        jq -c "${_SUB_SINGBOX_FILTER}" "$body" > "$nodes_file"
        ;;
    base64)
        _subscription_parse_links "$body" 1 "$nodes_file"
        ;;
    links)
        _subscription_parse_links "$body" 0 "$nodes_file"
        ;;
    esac

    if ! [ -s "$nodes_file" ]; then
        rm -f "$nodes_file"
        log "Subscription '$sid': no usable nodes found (format: $fmt)" "warn"
        return 1
    fi

    jq -n --slurpfile nodes "$nodes_file" --arg fmt "$fmt" \
        '{format: $fmt, updated_at: (now | floor), nodes: $nodes[0]}' > "$cache_out"
    rm -f "$nodes_file"

    # drop anything the installed sing-box binary rejects
    if ! _subscription_validate_cache "$cache_out" "$fmt"; then
        rm -f "$cache_out"
        log "Subscription '$sid': all nodes were rejected by the installed sing-box" "warn"
        return 1
    fi

    printf '%s\n' "$fmt"
}

# Returns "ok" if the installed sing-box accepts a single outbound object
_subscription_outbound_check() {
    local ob="$1" cf
    cf="$(mktemp)"
    if jq -n --argjson ob "$ob" \
        '{log:{level:"warn"},outbounds:[$ob + {tag:"validate"},{type:"direct",tag:"direct-out"}]}' > "$cf" 2> /dev/null; then
        if sing-box check -c "$cf" > /dev/null 2>&1; then
            rm -f "$cf"
            printf 'ok\n'
            return 0
        fi
    fi
    rm -f "$cf"
    printf 'bad\n'
    return 0
}

# Drops nodes whose outbounds are rejected by the installed sing-box
_subscription_validate_cache() {
    local cache="$1" fmt="$2"
    local list_file keep_file node ob all_ok valid=0 dropped=0 name

    list_file="$(mktemp)"
    keep_file="$(mktemp)"
    jq -c '.nodes[]' "$cache" > "$list_file" 2> /dev/null || {
        rm -f "$list_file" "$keep_file"
        return 1
    }

    while IFS= read -r node; do
        [ -z "$node" ] && continue
        name="$(printf '%s' "$node" | jq -r '.name // "?"' 2> /dev/null)"
        all_ok=1
        for ob in $(printf '%s' "$node" | jq -r '([.outbound // empty] + [.servers[]?.outbound // empty] | map(tojson)) | .[]' 2> /dev/null); do
            [ "$(_subscription_outbound_check "$ob")" = "ok" ] || {
                all_ok=0
                break
            }
        done
        if [ "$all_ok" -eq 1 ]; then
            printf '%s\n' "$node" >> "$keep_file"
            valid=$((valid + 1))
        else
            dropped=$((dropped + 1))
            log "Node '$name' dropped: the installed sing-box does not support it" "warn"
        fi
    done < "$list_file"
    rm -f "$list_file"

    if [ "$valid" -eq 0 ]; then
        rm -f "$keep_file"
        return 1
    fi

    if [ "$dropped" -gt 0 ]; then
        jq -s --arg fmt "$fmt" \
            '{format: $fmt, updated_at: (now | floor), nodes: .}' "$keep_file" > "$cache.new"
        mv "$cache.new" "$cache"
        log "Subscription: $dropped node(s) dropped as unsupported, $valid kept" "warn"
    fi
    rm -f "$keep_file"
    return 0
}

_subscription_maybe_reload() {
    if [ "$PODKOP_SUBSCRIPTION_NO_RELOAD" = "1" ]; then
        return 0
    fi
    if pgrep -f "sing-box" > /dev/null 2>&1 && [ -x /etc/init.d/podkop ]; then
        echolog "Reloading podkop to apply subscription changes"
        /etc/init.d/podkop reload > /dev/null 2>&1
    fi
    return 0
}

#######################################
# Updates a subscription (fetch -> parse -> cache -> reload on change).
# $1: subscription section id; empty: update all subscriptions.
# Prints a JSON status line. Return codes:
#   0 updated, 2 unchanged, 3 fetch failed (cache kept), 1 failed
#######################################
subscription_update() {
    local sid="$1"

    if [ -z "$sid" ]; then
        subscription_update_all
        return $?
    fi

    local url custom_hwid custom_ua interval fetch_via
    config_get url "$sid" "url"
    config_get interval "$sid" "update_interval" "1h"
    config_get custom_hwid "$sid" "hwid"
    config_get custom_ua "$sid" "user_agent"
    config_get fetch_via "$sid" "fetch_via" "auto"

    if [ -z "$url" ]; then
        _subscription_status "$sid" "failed" ""
        return 1
    fi

    local hwid ua proxy
    hwid="$(subscription_get_hwid "$custom_hwid")"
    ua="$(subscription_get_user_agent "$custom_ua")"
    proxy="$(subscription_get_update_proxy_address)"

    mkdir -p "$SUBSCRIPTION_CACHE_DIR"
    local cache_file="$SUBSCRIPTION_CACHE_DIR/$sid.json"
    local body_file new_file
    body_file="$(mktemp)"
    new_file="$(mktemp)"

    local ua_list="$ua"
    [ -z "$custom_ua" ] && ua_list="$ua $SUBSCRIPTION_FALLBACK_UA"

    local fmt="" code="" try_ua try_proxy attempt
    for try_proxy in $(_subscription_fetch_order "$fetch_via" "$proxy"); do
        [ "$try_proxy" = "__direct__" ] && try_proxy=""
        for try_ua in $ua_list; do
            for attempt in 1 2; do
                rm -f "$body_file"
                code="$(_subscription_fetch_once "$url" "$body_file" "$try_ua" "$hwid" "$try_proxy")"
                case "$code" in
                2??)
                    fmt="$(_subscription_parse "$sid" "$body_file" "$new_file")" && break 3
                    ;;
                esac
                log "Subscription '$sid': fetch failed (HTTP ${code:-none}, UA $try_ua, proxy '${try_proxy:-direct}', attempt $attempt/2)" "warn"
                sleep 2
            done
        done
    done
    rm -f "$body_file"

    if [ -z "$fmt" ]; then
        if [ -s "$cache_file" ]; then
            echolog "⚠️ Subscription '$sid': update failed, keeping the cached data"
            _subscription_status "$sid" "cache" "$(jq '.nodes | length' "$cache_file")"
            return 3
        fi
        echolog "❌ Subscription '$sid': update failed and no cache exists"
        _subscription_status "$sid" "failed" ""
        return 1
    fi

    if [ -s "$cache_file" ] && [ "$(jq -S '.nodes' "$new_file" | md5sum | awk '{print $1}')" = "$(jq -S '.nodes' "$cache_file" | md5sum | awk '{print $1}')" ]; then
        echolog "✅ Subscription '$sid': no changes"
        _subscription_status "$sid" "unchanged" "$(jq '.nodes | length' "$cache_file")"
        return 2
    fi

    mv "$new_file" "$cache_file"
    echolog "✅ Subscription '$sid': updated, $(jq '.nodes | length' "$cache_file") nodes (format: $fmt)"
    _subscription_status "$sid" "updated" "$(jq '.nodes | length' "$cache_file")"

    _subscription_maybe_reload
    return 0
}

_subscription_status() {
    local sid="$1" status="$2" nodes="$3"
    local name=""
    config_get name "$sid" "name"

    jq -n --arg sid "$sid" --arg name "$name" --arg status "$status" --argjson nodes "${nodes:-null}" \
        '{sid: $sid, name: (if $name == "" then $sid else $name end), status: $status}
         + (if $nodes == null then {} else {nodes: $nodes} end)'
}

_subscription_update_collect() {
    subscription_update "$1" >> "${PODKOP_SUB_STATUS_FILE:-/dev/null}" 2> /dev/null
}

subscription_update_all() {
    local status_file
    status_file="$(mktemp)"
    PODKOP_SUB_STATUS_FILE="$status_file"
    PODKOP_SUBSCRIPTION_NO_RELOAD=1

    config_foreach _subscription_update_collect "subscription"

    jq -s '{total: length,
            updated: [ .[] | select(.status == "updated") ] | length,
            unchanged: [ .[] | select(.status == "unchanged") ] | length,
            failed: [ .[] | select(.status != "updated" and .status != "unchanged") ] | length}' "$status_file"

    local updated
    updated="$(jq '[ .[] | select(.status == "updated") ] | length' "$status_file")"
    rm -f "$status_file"
    PODKOP_SUBSCRIPTION_NO_RELOAD=""

    if [ "$updated" -gt 0 ]; then
        _subscription_maybe_reload
    fi
    return 0
}

subscription_add_cron_job() {
    local sid="$1"
    local update_interval cron_time cron_job
    config_get update_interval "$sid" "update_interval" "1h"

    case "$update_interval" in
    "30m") cron_time="*/30 * * * *" ;;
    "1h") cron_time="27 * * * *" ;;
    "2h") cron_time="27 */2 * * *" ;;
    "3h") cron_time="27 */3 * * *" ;;
    "6h") cron_time="27 */6 * * *" ;;
    "12h") cron_time="27 */12 * * *" ;;
    "1d") cron_time="27 4 * * *" ;;
    *)
        log "Invalid subscription update_interval '$update_interval' for '$sid'" "warn"
        return 0
        ;;
    esac

    cron_job="$cron_time /usr/bin/podkop subscription_update $sid"
    mkdir -p /etc/crontabs 2> /dev/null
    touch /etc/crontabs/root 2> /dev/null
    (crontab -l 2> /dev/null | grep -v "podkop subscription_update $sid\$"; echo "$cron_job") | crontab -
    log "Subscription cron job created: $cron_job"
}

subscription_remove_cron_jobs() {
    mkdir -p /etc/crontabs 2> /dev/null
    touch /etc/crontabs/root 2> /dev/null
    (crontab -l 2> /dev/null | grep -v "podkop subscription_update" || true) | crontab -
    log "Subscription cron jobs removed" "debug"
}

_subscription_info_collect() {
    local sid="$1"
    local name url interval cached="false" nodes="[]"
    config_get name "$sid" "name"
    config_get url "$sid" "url"
    config_get interval "$sid" "update_interval" "1h"

    local cache_file="$SUBSCRIPTION_CACHE_DIR/$sid.json"
    if [ -s "$cache_file" ]; then
        cached="true"
        nodes="$(jq -c '[.nodes[] | {index, name, is_auto}]' "$cache_file" 2> /dev/null)" || nodes="[]"
    fi

    jq -n --arg sid "$sid" --arg name "$name" --arg url "$url" --arg interval "$interval" \
        --argjson cached "$cached" --argjson nodes "$nodes" \
        '{sid: $sid, name: $name, url: $url, update_interval: $interval, cached: $cached, nodes: $nodes}' \
        >> "${PODKOP_SUB_INFO_FILE:-/dev/null}"
}

get_subscription_info() {
    local info_file
    info_file="$(mktemp)"
    PODKOP_SUB_INFO_FILE="$info_file"

    config_foreach _subscription_info_collect "subscription"

    jq -n --arg hwid "$(subscription_get_hwid)" --arg ua "$SUBSCRIPTION_DEFAULT_UA" \
        --slurpfile subs "$info_file" \
        '{default_hwid: $hwid, default_user_agent: $ua, subscriptions: ($subs // [])}'
    rm -f "$info_file"
}

#######################################
# Dry-run check of a subscription URL: fetch + parse, touches nothing.
# subscription_check <url> [hwid] [user_agent] [fetch_via]
# Prints {"ok":true,"format":"...","count":N,"nodes":[...]} or
# {"ok":false,"error":"..."}.
#######################################
subscription_check() {
    local url="$1" custom_hwid="$2" custom_ua="$3" fetch_via="$4"

    if [ -z "$url" ]; then
        jq -n '{ok: false, error: "url is empty"}'
        return 1
    fi

    local hwid ua proxy
    hwid="$(subscription_get_hwid "$custom_hwid")"
    ua="$(subscription_get_user_agent "$custom_ua")"
    proxy="$(subscription_get_update_proxy_address)"

    local ua_list="$ua"
    [ -z "$custom_ua" ] && ua_list="$ua $SUBSCRIPTION_FALLBACK_UA"

    local body_file cache_file
    body_file="$(mktemp)"
    cache_file="$(mktemp)"

    local fmt="" code="" try_ua try_proxy attempt
    for try_proxy in $(_subscription_fetch_order "$fetch_via" "$proxy"); do
        [ "$try_proxy" = "__direct__" ] && try_proxy=""
        for try_ua in $ua_list; do
            for attempt in 1 2; do
                rm -f "$body_file"
                code="$(_subscription_fetch_once "$url" "$body_file" "$try_ua" "$hwid" "$try_proxy")"
                case "$code" in
                2??)
                    fmt="$(_subscription_parse "check" "$body_file" "$cache_file")" && break 3
                    ;;
                esac
                sleep 1
            done
        done
    done
    rm -f "$body_file"

    if [ -z "$fmt" ]; then
        rm -f "$cache_file"
        jq -n '{ok: false, error: "Cannot fetch or recognize the subscription response. Check the URL"}'
        return 1
    fi

    jq -n --slurpfile c "$cache_file" --arg fmt "$fmt" \
        '{ok: true, format: $fmt, count: ($c[0].nodes | length),
          nodes: [ $c[0].nodes[] | {index, name, is_auto} ]}'
    rm -f "$cache_file"
    return 0
}

#######################################
# Materializes one subscription node ("sid:node name") as one or more
# sing-box outbounds (auto-select bundles are flattened into separate
# connections). Appends the resulting tags to $sub_node_tags.
# Uses the surrounding scope variables $config, $sub_node_tags,
# $sub_node_index (ash dynamic scoping).
#######################################
_subscription_unique_tag() {
    local candidate="$1" n=2
    while true; do
        case ",$SUB_USED_TAGS," in
        *",${candidate},"*) candidate="$1#$n"; n=$((n + 1)) ;;
        *) break ;;
        esac
    done
    SUB_USED_TAGS="${SUB_USED_TAGS:+$SUB_USED_TAGS,}$candidate"
    printf '%s\n' "$candidate"
}

_subscription_node_tag() {
    printf '%s — %s' "$1" "$2"
}

# Own raw links ("extra_links" list): converted via the facade and added to
# the same urltest pool as subscription nodes. Display tag = link fragment
# (the #name part), uniqueness enforced.
subscription_extra_link_handler() {
    local link="$1"
    local section="$2"
    local scheme

    scheme="${link%%://*}"
    case "$scheme" in
    vless | trojan | ss | socks4 | socks4a | socks5 | hysteria2 | hy2) ;;
    *)
        log "Extra link scheme '$scheme' is not supported, skipped" "warn"
        return 0
        ;;
    esac

    sub_node_index=$((sub_node_index + 1))
    local base_tag="$section-x$sub_node_index"

    local name=""
    case "$link" in
    *"#"*) name="$(_subscription_url_decode "${link##*#}")" ;;
    esac
    [ -z "$name" ] && name="$scheme-link"

    local node_tag
    node_tag="$(_subscription_unique_tag "$name")"

    config="$(sing_box_cf_add_proxy_outbound "$config" "$base_tag" "$link" "" "$node_tag")"
    sub_node_tags="${sub_node_tags:+$sub_node_tags,}$node_tag"
}

subscription_node_outbound_handler() {
    local node="$1"
    local section="$2"

    local sid="${node%%:*}"
    local node_name="${node#*:}"
    local cache_file="$SUBSCRIPTION_CACHE_DIR/$sid.json"

    sub_node_index=$((sub_node_index + 1))
    local base_tag="$section-n$sub_node_index"

    if ! [ -s "$cache_file" ]; then
        log "Subscription '$sid' has no cached data (run: podkop subscription_update $sid). Node '$node_name' skipped" "warn"
        return 0
    fi

    local node_json
    node_json="$(jq -c --arg name "$node_name" '[.nodes[] | select(.name == $name)] | if length > 0 then .[0] else empty end' "$cache_file" 2> /dev/null)"
    if [ -z "$node_json" ]; then
        log "Node '$node_name' not found in subscription '$sid'. Skipped" "warn"
        return 0
    fi

    local sub_display_name
    config_get sub_display_name "$sid" "name"
    [ -z "$sub_display_name" ] && sub_display_name="$sid"

    local node_type
    node_type="$(printf '%s' "$node_json" | jq -r 'if has("link") then "link" elif has("servers") then "servers" elif has("outbound") then "outbound" else "unknown" end')"

    # Dashboard display tag: "<subscription name> — <node name>"
    local node_tag
    case "$node_type" in
    link)
        node_tag="$(_subscription_unique_tag "$(_subscription_node_tag "$sub_display_name" "$node_name")")"
        config="$(sing_box_cf_add_proxy_outbound "$config" "$base_tag" \
            "$(printf '%s' "$node_json" | jq -r '.link')" "" "$node_tag")"
        sub_node_tags="${sub_node_tags:+$sub_node_tags,}$node_tag"
        return 0
        ;;
    *)
        node_tag="$(_subscription_unique_tag "$(_subscription_node_tag "$sub_display_name" "$node_name")")"
        ;;
    esac

    case "$node_type" in
    outbound)
        config="$(sing_box_cm_add_raw_outbound "$config" "$node_tag" \
            "$(printf '%s' "$node_json" | jq -c '.outbound')")"
        sub_node_tags="${sub_node_tags:+$sub_node_tags,}$node_tag"
        ;;
    servers)
        # Auto-select bundle: every server becomes its own named connection
        local count member_tag j out_json base
        count="$(printf '%s' "$node_json" | jq '.servers | length')"
        base="$(_subscription_node_tag "$sub_display_name" "$node_name")"
        for j in $(seq 0 $((count - 1))); do
            out_json="$(printf '%s' "$node_json" | jq -c ".servers[$j].outbound")"
            if [ "$count" -eq 1 ]; then
                member_tag="$(_subscription_unique_tag "$base")"
            else
                member_tag="$(_subscription_unique_tag "$base ($((j + 1)))")"
            fi
            config="$(sing_box_cm_add_raw_outbound "$config" "$member_tag" "$out_json")"
            sub_node_tags="${sub_node_tags:+$sub_node_tags,}$member_tag"
        done
        ;;
    *)
        log "Node '$node_name' of subscription '$sid' has an unknown type. Skipped" "warn"
        ;;
    esac

    return 0
}
