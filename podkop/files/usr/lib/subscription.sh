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

# Prints alternative mirror URLs for a GitHub link (one per line). GitHub raw
# is often blocked or slow from Russian ISPs; the MIRRORS.md files of public
# config repositories list exactly these mirrors.
_subscription_mirror_urls() {
    local url="$1"
    local owner repo rest raw

    case "$url" in
    https://raw.githubusercontent.com/*)
        rest="${url#https://raw.githubusercontent.com/}"
        owner="${rest%%/*}"
        rest="${rest#*/}"
        case "$rest" in
        refs/heads/*) rest="${rest#refs/heads/}" ;;
        esac
        repo="${rest%%/*}"
        rest="${rest#*/}"
        printf '%s\n' \
            "https://raw.githack.com/$owner/$repo/$rest" \
            "https://cdn.jsdelivr.net/gh/$owner/$repo@$rest" \
            "https://gitlab.com/$owner/$repo/-/raw/$rest" \
            "https://codeberg.org/$owner/$repo/raw/branch/$rest"
        ;;
    https://github.com/*)
        rest="${url#https://github.com/}"
        owner="${rest%%/*}"
        rest="${rest#*/}"
        repo="${rest%%/*}"
        rest="${rest#*/}"
        case "$rest" in
        raw/* | blob/*)
            raw="${rest#*/}"
            case "$raw" in
            refs/heads/*) raw="${raw#refs/heads/}" ;;
            esac
            printf '%s\n' \
                "https://raw.githubusercontent.com/$owner/$repo/$raw" \
                "https://raw.githack.com/$owner/$repo/$raw" \
                "https://cdn.jsdelivr.net/gh/$owner/$repo@$raw" \
                "https://gitlab.com/$owner/$repo/-/raw/$raw" \
                "https://codeberg.org/$owner/$repo/raw/branch/$raw"
            ;;
        esac
        ;;
    esac
}

# Candidate URLs for a fetch: the original first, then its mirrors
_subscription_url_candidates() {
    printf '%s\n' "$1"
    _subscription_mirror_urls "$1"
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
  ((.settings.vnext[0] // .settings.servers[0] // .settings) // null) as $v |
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
    # Xray "hysteria" with version>=2 carries hysteria2 semantics (auth in
    # streamSettings.hysteriaSettings.auth, alpn h3): sing-box wants
    # type=hysteria2 + password. sing-box "hysteria" (v1) REQUIRES up/down
    # mbps, so always supply them (default 50) for the v1 shape.
    + (if .protocol == "hysteria" then
         ((.streamSettings.hysteriaSettings // {}) as $h |
          (($v.version // $h.version // 1)) as $ver |
          (if $ver >= 2 then {type: "hysteria2"} else {type: "hysteria"} end)
          + (if (($h.auth // $v.auth_str // "") != "") then
               (if $ver >= 2 then {password: ($h.auth // $v.auth_str)} else {auth_str: ($h.auth // $v.auth_str)} end)
             else {} end)
          + {up_mbps: ($v.up_mbps // $h.up_mbps // 50)}
          + {down_mbps: ($v.down_mbps // $h.down_mbps // 50)})
       else {} end)
    + (if .streamSettings.security == "tls" or .streamSettings.security == "reality" then {tls: _tls} else {} end)
    + (if .streamSettings.network == "ws" then {transport: ({type: "ws", path: (.streamSettings.wsSettings.path // "/")} + (if (.streamSettings.wsSettings.host // "") != "" then {headers: {Host: .streamSettings.wsSettings.host}} else {} end))}
       elif .streamSettings.network == "httpupgrade" then {transport: {type: "httpupgrade", path: (.streamSettings.httpupgradeSettings.path // "/"), host: (.streamSettings.httpupgradeSettings.host // "")}}
       elif .streamSettings.network == "http" then {transport: ({type: "http", path: (.streamSettings.httpSettings.path // "/")} + (if ((.streamSettings.httpSettings.host // []) | length) > 0 then {headers: {Host: (.streamSettings.httpSettings.host | if type == "array" then .[0] else . end)}} else {} end))}
       elif .streamSettings.network == "grpc" then {transport: {type: "grpc", service_name: (.streamSettings.grpcSettings.serviceName // "")}}
       elif (.streamSettings.network == "xhttp") or (.streamSettings.network == "splithttp") then {transport: {type: "xhttp", mode: (.streamSettings.xhttpSettings.mode // "auto"), path: (.streamSettings.xhttpSettings.path // "/"), host: (.streamSettings.xhttpSettings.host // "")}}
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
        vless | trojan | ss | socks4 | socks4a | socks5 | hysteria | hysteria2 | hy2 | vmess) ;;
        *)
            log "Link scheme '$scheme' is not supported, node skipped" "warn"
            continue
            ;;
        esac
        case "$line" in
        *"#"*) name="$(_subscription_url_decode "${line##*#}")" ;;
        *) name="" ;;
        esac
        # vmess keeps everything (including the display name) in the
        # base64-encoded JSON blob after the scheme
        if [ "$scheme" = "vmess" ] && [ -z "$name" ]; then
            local vmess_b64 vmess_pad vmess_payload
            vmess_b64="${line#*://}"
            # igareck appends "?fp=<fingerprint>" after the base64 blob —
            # split it off so only the pure base64 reaches the decoder
            case "$vmess_b64" in
            *\?*) vmess_b64="${vmess_b64%%\?*}" ;;
            esac
            # busybox tr reads [:space:] as the literal chars {[ : s p a c e ]}
            # and would eat the base64 letters e/s/p/a/c — list them explicitly
            vmess_b64="$(printf '%s' "$vmess_b64" | tr -d ' \t\n\r')"
            vmess_pad=$(( (4 - ${#vmess_b64} % 4) % 4 ))
            [ "$vmess_pad" -gt 0 ] && vmess_b64="$vmess_b64$(printf '=%.0s' $(seq 1 "$vmess_pad"))"
            vmess_payload="$(base64_decode "$vmess_b64")"
            name="$(printf '%s' "$vmess_payload" | jq -r '.ps // empty' 2> /dev/null)"
        fi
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

    # Public lists often repeat one server with different client fingerprints
    # (fp=chrome / qq / firefox ...) — identical decoded names would collapse
    # in the UI. Suffix every repeated name with a distinguishing marker:
    # the fingerprint, else host:port, else the node index.
    # NOTE: the router jq may lack the ONIGURUMA regex library — use only
    # split()/join()/ltrimstr() style functions here, no sub()/test()
    # Repeated names get a distinguishing suffix: the client fingerprint,
    # else host:port, else the node index — the first candidate that makes
    # the name unique among nodes sharing the base name
    jq -s '
        reduce .[] as $e ({out: [], used: {}};
            . as $st
            | ($st.used[$e.name] // []) as $used
            | ($e.link | split("?")) as $qp
            | (($qp[0] // "") | split("://") | .[1] // $qp[0]) as $head
            # vmess hides add/port inside the base64 blob — decode it so the
            # dedupe suffix is a clean host:port; other schemes carry it after "@"
            | (if ($e.link | startswith("vmess://"))
                 then (try ($head | @base64d | fromjson | "\(.add // ""):\(.port // "")")
                       catch ($head | split("@") | .[-1]))
                 else ($head | split("@") | .[-1])
                 end) as $hostport
            # a vmess link has no "?query", so join() yields "" and split("#")
            # on "" returns [] — coerce the empty head to "" before split("&")
            | ((($qp[1:] | join("?")) | split("#")) | .[0] // "") as $query
            | ($query | split("&") | map(select(startswith("fp="))) | .[0] // "" | ltrimstr("fp=")) as $fp
            | (if ($used | length) == 0 then $e.name
               else
                 ([ $fp, $hostport, ("#" + ($e.index | tostring)) ]
                    | map(select(. != null and . != ""))) as $cands
                 | ($cands
                      | map(select(. as $c
                          | ($used | index(($e.name + " (" + $c + ")"))) | not))
                      | .[0] // ($cands[-1] // "")) as $pick
                 | $e.name + " (" + $pick + ")"
               end
              ) as $newname
            | {out: (.out + [$e | .name = $newname]),
               used: ($st.used + {($e.name): ($used + [$newname])})}
        ) | .out
    ' "$tmp.nodes" > "$nodes_file"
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

    # The mantaray/singbox filters carry the provider's remark/tag verbatim, so
    # one server can appear several times under an identical name (e.g. Щука
    # ships two "🇪🇺 Автовыбор" bundles). Identical cache names make the re-wired
    # section references shadow each other — every reference resolves to the
    # first match, so the later bundles never reach the config. Disambiguate
    # repeated names with a #N suffix (the links format already dedupes itself).
    case "$fmt" in
    mantaray | singbox)
        local dedup_file
        dedup_file="$(mktemp)"
        jq '
            reduce .[] as $e ({out: [], counts: {}};
                . as $st
                | ($st.counts[$e.name] // 0) as $c
                | ($c + 1) as $n
                | (if $n == 1 then $e.name else $e.name + "#" + ($n | tostring) end) as $newname
                | {out: (.out + [$e | .name = $newname]),
                   counts: ($st.counts + {($e.name): $n})}
            ) | .out
        ' "$nodes_file" > "$dedup_file" 2> /dev/null && mv "$dedup_file" "$nodes_file"
        rm -f "$dedup_file"
        ;;
    esac

    # Cap a subscription at its first N nodes: public lists can carry thousands
    # of near-duplicate entries (the same server under many fingerprints), which
    # bloats the cache, the re-wired section list and the generated config past
    # the shell argument limits. 500 keeps the dashboard and the urltest pool
    # manageable; override with PODKOP_SUB_MAX_NODES.
    local max_nodes capped_file
    max_nodes="${PODKOP_SUB_MAX_NODES:-500}"
    capped_file="$(mktemp)"
    if jq --argjson max "$max_nodes" '.[0:$max]' "$nodes_file" > "$capped_file" 2> /dev/null; then
        mv "$capped_file" "$nodes_file"
    else
        rm -f "$capped_file"
    fi

    # Public config lists often carry a "# profile-update-interval: N" header
    # (the list refreshes itself every N hours)
    local upd_hours=""
    upd_hours="$(sed -n 's/^[[:space:]]*#[[:space:]]*profile-update-interval:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$body" 2>/dev/null | head -n1)"

    jq -n --slurpfile nodes "$nodes_file" --arg fmt "$fmt" --arg upd "$upd_hours" \
        '{format: $fmt, updated_at: (now | floor),
          update_interval_hours: (if $upd != "" then ($upd | tonumber) else null end),
          nodes: $nodes[0]}' > "$cache_out"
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
# Public config lists reshuffle their order and dedupe suffixes on every
# fetch, so a section's stored "<sid>:<node name>" references go stale and
# drop out of the config with "not found in subscription" warnings. After a
# subscription update, rebuild the references of every section that uses it
# so the section tracks the fresh cache: references of other subscriptions
# keep their order, the updated subscription's block is expanded in place to
# all current node names.
#######################################
_subscription_rewire_sections() {
    local sid="$1"
    local cache_file="$SUBSCRIPTION_CACHE_DIR/$sid.json"

    [ -s "$cache_file" ] || return 0

    local refs_file
    refs_file="$(mktemp)"
    # "<sid>:<node name>" for every node currently in the cache
    jq -r --arg sid "$sid" '.nodes[] | $sid + ":" + .name' "$cache_file" 2> /dev/null > "$refs_file"
    [ -s "$refs_file" ] || { rm -f "$refs_file"; return 0; }

    _SUB_REWIRE_SID="$sid"
    _SUB_REWIRE_REFS_FILE="$refs_file"
    config_foreach _subscription_rewire_one_section "section"
    rm -f "$refs_file"
    return 0
}

_subscription_rewire_one_section() {
    local section="$1"
    local sid="$_SUB_REWIRE_SID"

    # only sections that carry a subscription_nodes list and reference this sid
    local len i=1 item has_sid=0
    config_get len "$section" "subscription_nodes_LENGTH"
    [ -n "$len" ] && [ "$len" -gt 0 ] || return 0
    while [ "$i" -le "$len" ]; do
        config_get item "$section" "subscription_nodes_ITEM$i"
        case "$item" in
        "$sid":*) has_sid=1; break ;;
        esac
        i=$((i + 1))
    done
    [ "$has_sid" -eq 1 ] || return 0

    local keep_file
    keep_file="$(mktemp)"
    : > "$keep_file"
    _SUB_REWIRE_SID_BLOCK_ADDED=0
    config_list_foreach "$section" "subscription_nodes" _subscription_rewire_collect "$keep_file" "$sid"

    # rewrite the committed list: drop it, then re-add in order
    uci -q delete "podkop.${section}.subscription_nodes"
    local ref
    while IFS= read -r ref; do
        [ -n "$ref" ] && uci -q add_list "podkop.${section}.subscription_nodes=$ref"
    done < "$keep_file"
    rm -f "$keep_file"
    uci -q commit podkop
    # refresh the in-memory config so a following rewire of another sid (same
    # section) reads the list we just committed, not the stale one
    config_load "$PODKOP_CONFIG"
    log "Section '$section' re-wired to subscription '$sid'" "debug"
    return 0
}

_subscription_rewire_collect() {
    local item="$1"
    local keep_file="$2"
    local sid="$3"

    case "$item" in
    "$sid":*)
        # first reference of this subscription: expand to the full cache,
        # later references of the same sid are dropped as redundant
        if [ "$_SUB_REWIRE_SID_BLOCK_ADDED" -eq 0 ]; then
            _SUB_REWIRE_SID_BLOCK_ADDED=1
            cat "$_SUB_REWIRE_REFS_FILE" >> "$keep_file"
        fi
        ;;
    *)
        printf '%s\n' "$item" >> "$keep_file"
        ;;
    esac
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

    # The original URL first; GitHub links also get mirror candidates so a
    # blocked/slow raw.githubusercontent.com does not kill the update
    local url_list try_url
    url_list="$(_subscription_url_candidates "$url")"

    local fmt="" code="" try_ua try_proxy attempt
    for try_proxy in $(_subscription_fetch_order "$fetch_via" "$proxy"); do
        [ "$try_proxy" = "__direct__" ] && try_proxy=""
        for try_url in $url_list; do
            for attempt in 1 2; do
                for try_ua in $ua_list; do
                    rm -f "$body_file"
                    code="$(_subscription_fetch_once "$try_url" "$body_file" "$try_ua" "$hwid" "$try_proxy")"
                    case "$code" in
                    2??)
                        fmt="$(_subscription_parse "$sid" "$body_file" "$new_file")" && break 4
                        ;;
                    esac
                done
                [ -n "$fmt" ] && break 4
                log "Subscription '$sid': fetch failed (HTTP ${code:-none}, UA $try_ua, proxy '${try_proxy:-direct}', URL '$try_url', attempt $attempt/2)" "warn"
                [ "$attempt" = "1" ] && sleep 2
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

    # keep sections that use this subscription in sync with the fresh cache
    _subscription_rewire_sections "$sid"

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
    # -s slurps the per-subscription status objects into one array; without it
    # .[] would iterate each object's scalar fields and .status on a string
    # errors, leaving $updated malformed and the final reload skipped
    updated="$(jq -s '[ .[] | select(.status == "updated") ] | length' "$status_file")"
    [ -n "$updated" ] || updated=0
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
    local upd_hours="null"
    if [ -s "$cache_file" ]; then
        cached="true"
        nodes="$(jq -c '[.nodes[] | {index, name, is_auto}]' "$cache_file" 2> /dev/null)" || nodes="[]"
        upd_hours="$(jq -c '.update_interval_hours // null' "$cache_file" 2> /dev/null)" || upd_hours="null"
    fi

    jq -n --arg sid "$sid" --arg name "$name" --arg url "$url" --arg interval "$interval" \
        --argjson cached "$cached" --argjson nodes "$nodes" --argjson upd "$upd_hours" \
        '{sid: $sid, name: $name, url: $url, update_interval: $interval,
          update_interval_hours: $upd, cached: $cached, nodes: $nodes}' \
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

    local url_list try_url
    url_list="$(_subscription_url_candidates "$url")"

    local fmt="" code="" try_ua try_proxy attempt
    for try_proxy in $(_subscription_fetch_order "$fetch_via" "$proxy"); do
        [ "$try_proxy" = "__direct__" ] && try_proxy=""
        for try_url in $url_list; do
            for attempt in 1 2; do
                for try_ua in $ua_list; do
                    rm -f "$body_file"
                    code="$(_subscription_fetch_once "$try_url" "$body_file" "$try_ua" "$hwid" "$try_proxy")"
                    case "$code" in
                    2??)
                        fmt="$(_subscription_parse "check" "$body_file" "$cache_file")" && break 4
                        ;;
                    esac
                done
                [ -n "$fmt" ] && break 4
                [ "$attempt" = "1" ] && sleep 1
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
          update_interval_hours: ($c[0].update_interval_hours // null),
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
# NOTE: the result lands in $SUB_UNIQUE_TAG (not stdout) — command
# substitution would run this in a subshell and SUB_USED_TAGS would never
# accumulate across calls
_subscription_unique_tag() {
    local candidate="$1" n=2
    while true; do
        case ",$SUB_USED_TAGS," in
        *",${candidate},"*) candidate="$1#$n"; n=$((n + 1)) ;;
        *) break ;;
        esac
    done
    SUB_USED_TAGS="${SUB_USED_TAGS:+$SUB_USED_TAGS,}$candidate"
    SUB_UNIQUE_TAG="$candidate"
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
    _subscription_unique_tag "$name"
    node_tag="$SUB_UNIQUE_TAG"

    # a link the facade cannot build is skipped without a dangling tag
    if config="$(sing_box_cf_add_proxy_outbound "$config" "$base_tag" "$link" "" "$node_tag")"; then
        sub_node_tags="${sub_node_tags:+$sub_node_tags
}$node_tag"
    fi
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
        _subscription_unique_tag "$(_subscription_node_tag "$sub_display_name" "$node_name")"
        node_tag="$SUB_UNIQUE_TAG"
        # a link the facade cannot build is skipped without a dangling tag, so
        # the urltest/selector only reference outbounds that really exist
        if config="$(sing_box_cf_add_proxy_outbound "$config" "$base_tag" \
            "$(printf '%s' "$node_json" | jq -r '.link')" "" "$node_tag")"; then
            sub_node_tags="${sub_node_tags:+$sub_node_tags
}$node_tag"
        fi
        return 0
        ;;
    *)
        _subscription_unique_tag "$(_subscription_node_tag "$sub_display_name" "$node_name")"
        node_tag="$SUB_UNIQUE_TAG"
        ;;
    esac

    case "$node_type" in
    outbound)
        config="$(sing_box_cm_add_raw_outbound "$config" "$node_tag" \
            "$(printf '%s' "$node_json" | jq -c '.outbound')")"
        sub_node_tags="${sub_node_tags:+$sub_node_tags
}$node_tag"
        ;;
    servers)
        # Auto-select bundle: every server becomes its own named connection
        local count member_tag j out_json base
        count="$(printf '%s' "$node_json" | jq '.servers | length')"
        base="$(_subscription_node_tag "$sub_display_name" "$node_name")"
        for j in $(seq 0 $((count - 1))); do
            out_json="$(printf '%s' "$node_json" | jq -c ".servers[$j].outbound")"
            if [ "$count" -eq 1 ]; then
                # single server: reuse the tag already reserved by the first
                # case() above. Calling unique_tag again would find the base
                # taken and wrongly append "#2" to a first-occurrence node
                member_tag="$node_tag"
            else
                # distinguish the servers of one bundle by protocol instead of a
                # bare ordinal: "Италия 🔥 (hysteria2)" / "… (vless)"
                local stype
                stype="$(printf '%s' "$out_json" | jq -r '.type // "node"')"
                _subscription_unique_tag "$base ($stype)"
                member_tag="$SUB_UNIQUE_TAG"
            fi
            config="$(sing_box_cm_add_raw_outbound "$config" "$member_tag" "$out_json")"
            sub_node_tags="${sub_node_tags:+$sub_node_tags
}$member_tag"
        done
        ;;
    *)
        log "Node '$node_name' of subscription '$sid' has an unknown type. Skipped" "warn"
        ;;
    esac

    return 0
}
