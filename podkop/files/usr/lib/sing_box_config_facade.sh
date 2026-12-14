PODKOP_LIB="/usr/lib/podkop"
. "$PODKOP_LIB/helpers.sh"
. "$PODKOP_LIB/sing_box_config_manager.sh"

sing_box_cf_add_dns_server() {
    local config="$1"
    local type="$2"
    local tag="$3"
    local server="$4"
    local domain_resolver="$5"
    local detour="$6"

    local server_address server_port
    server_address=$(url_get_host "$server")
    server_port=$(url_get_port "$server")

    case "$type" in
    udp)
        [ -z "$server_port" ] && server_port=53
        config=$(sing_box_cm_add_udp_dns_server "$config" "$tag" "$server_address" "$server_port" "$domain_resolver" \
            "$detour")
        ;;
    dot)
        [ -z "$server_port" ] && server_port=853
        config=$(sing_box_cm_add_tls_dns_server "$config" "$tag" "$server_address" "$server_port" "$domain_resolver" \
            "$detour")
        ;;
    doh)
        [ -z "$server_port" ] && server_port=443
        local path headers
        path=$(url_get_path "$server")
        headers="" # TODO(ampetelin): implement it if necessary
        config=$(sing_box_cm_add_https_dns_server "$config" "$tag" "$server_address" "$server_port" "$path" "$headers" \
            "$domain_resolver" "$detour")
        ;;
    *)
        # unknown dns type: keep the config intact so the rest still builds
        log "Unsupported DNS server type: $type, no DNS server added for it" "warn"
        echo "$config"
        return 1
        ;;
    esac

    echo "$config"
}

sing_box_cf_add_mixed_inbound_and_route_rule() {
    local config="$1"
    local tag="$2"
    local listen_address="$3"
    local listen_port="$4"
    local outbound="$5"

    config=$(sing_box_cm_add_mixed_inbound "$config" "$tag" "$listen_address" "$listen_port")
    config=$(sing_box_cm_add_route_rule "$config" "" "$tag" "$outbound")

    echo "$config"
}

sing_box_cf_add_proxy_outbound() {
    local config="$1"
    local section="$2"
    local url="$3"
    local udp_over_tcp="$4"
    local custom_tag="$5"

    # A link with the xhttp transport is decoded by sing-box itself, before any
    # decoding here: its "extra" parameter is URL-encoded JSON
    case "$(url_get_scheme "$url")" in
    vless | trojan)
        case "$(url_get_query_param "$(url_strip_fragment "$url")" "type")" in
        xhttp | splithttp)
            _add_decoded_proxy_outbound "$config" "$section" "$url" "$custom_tag"
            return
            ;;
        esac
        ;;
    esac

    url=$(url_decode "$url")
    url=$(url_strip_fragment "$url")

    local scheme
    scheme="$(url_get_scheme "$url")"

    # subscription nodes pass a display tag; "${section}-out" stays the default
    local forced_tag="${custom_tag:-$(get_outbound_tag_by_section "$section")}"
    case "$scheme" in
    socks4 | socks4a | socks5)
        local tag host port version userinfo username password udp_over_tcp

        tag="$forced_tag"
        host=$(url_get_host "$url")
        port=$(url_get_port "$url")
        version="${scheme#socks}"
        if [ "$scheme" = "socks5" ]; then
            userinfo=$(url_get_userinfo "$url")
            if [ -n "$userinfo" ]; then
                username="${userinfo%%:*}"
                password="${userinfo#*:}"
            fi
        fi
        config="$(sing_box_cm_add_socks_outbound \
            "$config" \
            "$tag" \
            "$host" \
            "$port" \
            "$version" \
            "$username" \
            "$password" \
            "" \
            "$([ "$udp_over_tcp" == "1" ] && echo 2)" # if udp_over_tcp is enabled, enable version 2
        )"
        ;;
    vless)
        local tag host port uuid flow packet_encoding
        tag="$forced_tag"
        host=$(url_get_host "$url")
        port=$(url_get_port "$url")
        uuid=$(url_get_userinfo "$url")
        flow=$(url_get_query_param "$url" "flow")
        packet_encoding=$(url_get_query_param "$url" "packetEncoding")
        # Xray's "none" has no sing-box counterpart (the enum is packetaddr/xudp
        # and an empty value omits the field): omit it, like decode-link does
        [ "$packet_encoding" = "none" ] && packet_encoding=""

        config=$(sing_box_cm_add_vless_outbound "$config" "$tag" "$host" "$port" "$uuid" "$flow" "" "$packet_encoding")
        config=$(_add_outbound_security "$config" "$tag" "$url")
        config=$(_add_outbound_transport "$config" "$tag" "$url")
        ;;
    ss)
        local userinfo tag host port method password udp_over_tcp

        userinfo=$(url_get_userinfo "$url")
        if ! is_shadowsocks_userinfo_format "$userinfo"; then
            userinfo=$(base64_decode "$userinfo")
            if [ $? -ne 0 ]; then
                # one malformed ss link must not kill the whole config: keep the
                # config as-is and let the caller skip this node
                log "Cannot decode shadowsocks userinfo of $section, node skipped" "warn"
                echo "$config"
                return 1
            fi
        fi

        tag="$forced_tag"
        host=$(url_get_host "$url")
        port=$(url_get_port "$url")
        method="${userinfo%%:*}"
        password="${userinfo#*:}"

        config=$(
            sing_box_cm_add_shadowsocks_outbound \
                "$config" \
                "$tag" \
                "$host" \
                "$port" \
                "$method" \
                "$password" \
                "" \
                "$([ "$udp_over_tcp" == "1" ] && echo 2)" # if udp_over_tcp is enabled, enable version 2
        )
        ;;
    trojan)
        local tag host port password
        tag="$forced_tag"
        host=$(url_get_host "$url")
        port=$(url_get_port "$url")
        password=$(url_get_userinfo "$url")

        config=$(sing_box_cm_add_trojan_outbound "$config" "$tag" "$host" "$port" "$password")
        config=$(_add_outbound_security "$config" "$tag" "$url")
        config=$(_add_outbound_transport "$config" "$tag" "$url")
        ;;
    hysteria2 | hy2)
        local tag host port password obfuscator_type obfuscator_password upload_mbps download_mbps
        tag="$forced_tag"
        host=$(url_get_host "$url")
        port="$(url_get_port "$url")"
        password=$(url_get_userinfo "$url")
        obfuscator_type=$(url_get_query_param "$url" "obfs")
        obfuscator_password=$(url_get_query_param "$url" "obfs-password")
        upload_mbps=$(url_get_query_param "$url" "upmbps")
        download_mbps=$(url_get_query_param "$url" "downmbps")

        config=$(sing_box_cm_add_hysteria2_outbound "$config" "$tag" "$host" "$port" "$password" "$obfuscator_type" \
            "$obfuscator_password" "$upload_mbps" "$download_mbps")
        config=$(_add_outbound_security "$config" "$tag" "$url")
        ;;
    vmess)
        # A vmess link carries everything in a base64-encoded JSON blob.
        # igareck appends "?fp=<fingerprint>" after the blob, and url_decode
        # above turned the base64 "+" into spaces — base64 has no real spaces,
        # so turn them back into "+", split off the query, restore padding
        local tag host port uuid alter_id vmess_network vmess_path vmess_host
        local vmess_tls vmess_sni vmess_fp vmess_alpn vmess_b64 vmess_pad vmess_payload vmess_query
        tag="$forced_tag"

        vmess_b64="${url#*://}"
        vmess_query=""
        case "$vmess_b64" in
        *\?*)
            vmess_query="${vmess_b64#*\?}"
            vmess_b64="${vmess_b64%%\?*}"
            ;;
        esac
        vmess_b64="$(printf '%s' "$vmess_b64" | tr ' ' '+')"
        vmess_pad=$(( (4 - ${#vmess_b64} % 4) % 4 ))
        [ "$vmess_pad" -gt 0 ] && vmess_b64="$vmess_b64$(printf '=%.0s' $(seq 1 "$vmess_pad"))"
        vmess_payload="$(base64_decode "$vmess_b64")"

        host="$(printf '%s' "$vmess_payload" | jq -r '.add // ""')"
        port="$(printf '%s' "$vmess_payload" | jq -r '.port // "443"')"
        uuid="$(printf '%s' "$vmess_payload" | jq -r '.id // ""')"
        alter_id="$(printf '%s' "$vmess_payload" | jq -r '.aid // "0"')"
        vmess_network="$(printf '%s' "$vmess_payload" | jq -r '.net // "tcp"')"
        vmess_path="$(printf '%s' "$vmess_payload" | jq -r '.path // "/"')"
        vmess_host="$(printf '%s' "$vmess_payload" | jq -r '.host // ""')"
        vmess_tls="$(printf '%s' "$vmess_payload" | jq -r '.tls // ""')"
        vmess_sni="$(printf '%s' "$vmess_payload" | jq -r '.sni // .host // ""')"
        # the client fingerprint usually rides in the "?fp=" query, not the blob
        vmess_fp="$(url_get_query_param "?$vmess_query" "fp")"
        [ -z "$vmess_fp" ] && vmess_fp="$(printf '%s' "$vmess_payload" | jq -r '.fp // ""')"
        # Xray's "unsafe" = no browser fingerprint; sing-box's utls enum has no
        # such value, an empty one omits the utls block (like decode-link does)
        [ "$vmess_fp" = "unsafe" ] && vmess_fp=""
        vmess_alpn="$(printf '%s' "$vmess_payload" | jq -r '.alpn // ""')"

        config=$(sing_box_cm_add_vmess_outbound "$config" "$tag" "$host" "$port" "$uuid" "$alter_id")
        if [ "$vmess_tls" = "tls" ]; then
            config=$(sing_box_cm_set_tls_for_outbound "$config" "$tag" "$vmess_sni" "" \
                "$(comma_string_to_json_array "$vmess_alpn")" "$vmess_fp" "" "")
        fi
        case "$vmess_network" in
        tcp | raw) ;;
        ws) config=$(sing_box_cm_set_ws_transport_for_outbound "$config" "$tag" "$vmess_path" "$vmess_host" "") ;;
        grpc) config=$(sing_box_cm_set_grpc_transport_for_outbound "$config" "$tag" "") ;;
        kcp | h2 | quic)
            log "vmess transport '$vmess_network' is not mapped, the outbound will use the default transport" "warn"
            ;;
        *)
            log "Unknown vmess transport '$vmess_network' detected, default transport used" "warn"
            ;;
        esac
        ;;
    hysteria)
        # Legacy hysteria (v1): sing-box requires up_mbps + down_mbps;
        # the password lives in auth_str, sni/alpn come from the link params
        local tag host port auth_str up_mbps down_mbps hy_sni hy_alpn hy_insecure
        tag="$forced_tag"
        host=$(url_get_host "$url")
        port="$(url_get_port "$url")"
        auth_str=$(url_get_userinfo "$url")
        up_mbps=$(url_get_query_param "$url" "up")
        down_mbps=$(url_get_query_param "$url" "down")
        [ -z "$up_mbps" ] && up_mbps=30
        [ -z "$down_mbps" ] && down_mbps=100

        config=$(sing_box_cm_add_hysteria_outbound "$config" "$tag" "$host" "$port" "$auth_str" "$up_mbps" "$down_mbps")

        hy_sni=$(url_get_query_param "$url" "sni")
        hy_alpn="$(comma_string_to_json_array "$(url_get_query_param "$url" "alpn")")"
        hy_insecure=$(_get_insecure_query_param_from_url "$url")
        config=$(sing_box_cm_set_tls_for_outbound "$config" "$tag" "$hy_sni" \
            "$([ "$hy_insecure" == "1" ] && echo true)" \
            "$([ "$hy_alpn" == "[]" ] && echo null || echo "$hy_alpn")" "" "" "")
        ;;
    *)
        # unsupported scheme: skip this node, keep the rest of the config intact
        log "Unsupported proxy scheme '$scheme' of $section, node skipped" "warn"
        echo "$config"
        return 1
        ;;
    esac

    echo "$config"
}

#######################################
# Add a proxy outbound decoded from the link by "sing-box tools decode-link".
# Arguments:
#   config: string (JSON), sing-box configuration to modify
#   section: string, the section the outbound tag is derived from
#   url: string, the link as written in the configuration (not URL-decoded)
# Outputs:
#   Writes updated JSON configuration to stdout
#######################################
_add_decoded_proxy_outbound() {
    local config="$1"
    local section="$2"
    local url="$3"
    local custom_tag="$4"

    if ! sing_box_has_feature "tools.decode-link"; then
        log "The xhttp transport is not supported by the installed sing-box (podkop-engine r11 or later is required)" "warn"
        echo "$config"
        return 1
    fi

    local tag outbound status messages message
    tag="${custom_tag:-$(get_outbound_tag_by_section "$section")}"
    messages="/tmp/podkop-decode-link.$$"
    outbound=$(sing-box tools decode-link --compact "$url" 2> "$messages")
    status=$?

    if [ "$status" -ne 0 ]; then
        # a single undecodable link must not kill the whole config: keep the
        # config as-is and let the caller skip this node
        log "Cannot use the proxy link of $section: $(head -n 1 "$messages"), node skipped" "warn"
        rm -f "$messages"
        echo "$config"
        return 1
    fi

    while read -r message; do
        [ -n "$message" ] && log "Proxy link of $section: $message" "warn"
    done < "$messages"
    rm -f "$messages"

    sing_box_cm_add_raw_outbound "$config" "$tag" "$outbound"
}

_add_outbound_security() {
    local config="$1"
    local outbound_tag="$2"
    local url="$3"

    local security scheme
    security=$(url_get_query_param "$url" "security")
    scheme="$(url_get_scheme "$url")"

    if [ -z "$security" ]; then
        if [ "$scheme" = "hysteria2" ] || [ "$scheme" = "hy2" ]; then
            security="tls"
        else
            # an empty/absent security means no TLS: vless links often carry
            # "security=" blank or omit the parameter entirely
            security="none"
        fi
    fi

    case "$security" in
    tls | reality)
        local sni insecure alpn fingerprint public_key short_id
        sni=$(url_get_query_param "$url" "sni")
        insecure=$(_get_insecure_query_param_from_url "$url")
        alpn=$(comma_string_to_json_array "$(url_get_query_param "$url" "alpn")")
        fingerprint=$(url_get_query_param "$url" "fp")
        public_key=$(url_get_query_param "$url" "pbk")
        short_id=$(url_get_query_param "$url" "sid")

        # "unsafe" is Xray's way of saying "no browser fingerprint": on plain
        # TLS decode-link drops the utls block for it, so do the same here
        [ "$fingerprint" = "unsafe" ] && fingerprint=""

        # sing-box emits a daemon.err warning when a uTLS fingerprint's
        # ClientHello lacks the X25519MLKEM768 key share that REALITY servers
        # (Xray-core v26.9.8+) require; edge and ios are the common ones
        # missing it. Fold them into their Chromium/Apple counterparts, which
        # carry the key share, keeping the browser-family diversity intact.
        case "$fingerprint" in
        edge) fingerprint="chrome" ;;
        ios) fingerprint="safari" ;;
        esac

        if [ "$scheme" = "hysteria2" ] || [ "$scheme" = "hy2" ]; then
                fingerprint=""
        fi

        # a Reality client must present a uTLS fingerprint: links without fp=
        # would die at sing-box check with "uTLS is required by reality client"
        if [ "$security" = "reality" ] && [ -z "$fingerprint" ]; then
            fingerprint="chrome"
        fi

        config=$(
            sing_box_cm_set_tls_for_outbound \
                "$config" \
                "$outbound_tag" \
                "$sni" \
                "$([ "$insecure" == "1" ] && echo true)" \
                "$([ "$alpn" == "[]" ] && echo null || echo "$alpn")" \
                "$fingerprint" \
                "$public_key" \
                "$short_id"
        )
        ;;
    none) ;;
    *)
        log "Unknown security '$security' detected, outbound added without TLS block" "warn"
        ;;
    esac

    echo "$config"
}

_get_insecure_query_param_from_url() {
    local url="$1"

    local insecure
    insecure=$(url_get_query_param "$url" "allowInsecure")
    if [ -z "$insecure" ]; then
        insecure=$(url_get_query_param "$url" "insecure")
    fi

    echo "$insecure"
}

_add_outbound_transport() {
    local config="$1"
    local outbound_tag="$2"
    local url="$3"

    local transport
    transport=$(url_get_query_param "$url" "type")
    # an absent type means the default TCP transport, same as an explicit
    # type=tcp: normalize it so the case below stays silent instead of warning
    [ -z "$transport" ] && transport="tcp"
    case "$transport" in
    tcp | raw) ;;
    ws)
        local ws_path ws_host ws_early_data
        ws_path=$(url_get_query_param "$url" "path")
        ws_host=$(url_get_query_param "$url" "host")
        ws_early_data=$(url_get_query_param "$url" "ed")
        # public lists merge params into the path value ("ed=2560fp=chrome",
        # "ed=2048fp=chromefp=chrome"), so the raw ed can be non-numeric; keep
        # its leading digits so the ws transport tonumber() never aborts jq
        ws_early_data="$(printf '%s' "$ws_early_data" | sed -n 's/^\([0-9]\+\).*/\1/p')"

        config=$(
            sing_box_cm_set_ws_transport_for_outbound "$config" "$outbound_tag" "$ws_path" "$ws_host" "$ws_early_data"
        )
        ;;
    grpc)
        # TODO(ampetelin): Add handling of optional gRPC parameters; example links are needed.
        local grpc_service_name
        grpc_service_name=$(url_get_query_param "$url" "serviceName")

        config=$(
            sing_box_cm_set_grpc_transport_for_outbound "$config" "$outbound_tag" "$grpc_service_name"
        )
        ;;
    httpupgrade)
        # HTTP Upgrade: like WebSocket but over a plain HTTP upgrade request;
        # path and the Host header come from the link params
        local hu_path hu_host
        hu_path=$(url_get_query_param "$url" "path")
        hu_host=$(url_get_query_param "$url" "host")

        config=$(
            sing_box_cm_set_httpupgrade_transport_for_outbound "$config" "$outbound_tag" "$hu_path" "$hu_host"
        )
        ;;
    *)
        log "Unknown transport '$transport' detected, default transport used" "warn"
        ;;
    esac

    echo "$config"
}

sing_box_cf_add_json_outbound() {
    local config="$1"
    local section="$2"
    local json_outbound="$3"

    local tag
    tag=$(get_outbound_tag_by_section "$section")

    config=$(sing_box_cm_add_raw_outbound "$config" "$tag" "$json_outbound")

    echo "$config"
}

sing_box_cf_add_interface_outbound() {
    local config="$1"
    local section="$2"
    local interface_name="$3"

    local tag
    tag=$(get_outbound_tag_by_section "$section")

    config=$(sing_box_cm_add_interface_outbound "$config" "$tag" "$interface_name")

    echo "$config"
}

sing_box_cf_proxy_domain() {
    local config="$1"
    local inbound="$2"
    local domain="$3"
    local outbound="$4"

    tag="$(gen_id)"
    config=$(sing_box_cm_add_route_rule "$config" "$tag" "$inbound" "$outbound")
    config=$(sing_box_cm_patch_route_rule "$config" "$tag" "domain" "$domain")

    echo "$config"
}

sing_box_cf_override_domain_port() {
    local config="$1"
    local domain="$2"
    local port="$3"

    tag="$(gen_id)"
    config=$(sing_box_cm_add_options_route_rule "$config" "$tag")
    config=$(sing_box_cm_patch_route_rule "$config" "$tag" "domain" "$domain")
    config=$(sing_box_cm_patch_route_rule "$config" "$tag" "override_port" "$port")

    echo "$config"
}

sing_box_cf_add_single_key_reject_rule() {
    local config="$1"
    local inbound="$2"
    local key="$3"
    local value="$4"

    tag="$(gen_id)"
    config=$(sing_box_cm_add_reject_route_rule "$config" "$tag" "$inbound")
    config=$(sing_box_cm_patch_route_rule "$config" "$tag" "$key" "$value")

    echo "$config"
}
