#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_reset_protocol_profile() {
    XRAY_AGENT_PROTOCOL_NAME=
    XRAY_AGENT_PROTOCOL_INBOUND_TEMPLATE=
    XRAY_AGENT_PROTOCOL_SHARE_TEMPLATE=
    XRAY_AGENT_PROTOCOL_PROTOCOL=
    XRAY_AGENT_PROTOCOL_TRANSPORT=
    XRAY_AGENT_PROTOCOL_SECURITY=
    XRAY_AGENT_PROTOCOL_ADDRESS_SOURCE=
    XRAY_AGENT_PROTOCOL_PORT_SOURCE=
    XRAY_AGENT_PROTOCOL_SNI_SOURCE=
    XRAY_AGENT_PROTOCOL_PATH_SOURCE=
    XRAY_AGENT_PROTOCOL_MODE=
    XRAY_AGENT_PROTOCOL_ALPN=
    XRAY_AGENT_PROTOCOL_FP=
    XRAY_AGENT_PROTOCOL_CLIENT_KIND=
    XRAY_AGENT_PROTOCOL_CONFIG_FILE=
}

xray_agent_load_protocol_profile() {
    local profile_path="${XRAY_AGENT_PROFILE_DIR}/protocol/$1.profile"
    local key value
    if [[ ! -r "${profile_path}" ]]; then
        return 1
    fi

    xray_agent_reset_protocol_profile
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line%$'\r'}"
        [[ -z "${line}" || "${line}" == \#* ]] && continue
        key="${line%%=*}"
        value="${line#*=}"
        case "${key}" in
            name) XRAY_AGENT_PROTOCOL_NAME="${value}" ;;
            inbound_template) XRAY_AGENT_PROTOCOL_INBOUND_TEMPLATE="${value}" ;;
            share_template) XRAY_AGENT_PROTOCOL_SHARE_TEMPLATE="${value}" ;;
            protocol) XRAY_AGENT_PROTOCOL_PROTOCOL="${value}" ;;
            transport) XRAY_AGENT_PROTOCOL_TRANSPORT="${value}" ;;
            security) XRAY_AGENT_PROTOCOL_SECURITY="${value}" ;;
            address_source) XRAY_AGENT_PROTOCOL_ADDRESS_SOURCE="${value}" ;;
            port_source) XRAY_AGENT_PROTOCOL_PORT_SOURCE="${value}" ;;
            sni_source) XRAY_AGENT_PROTOCOL_SNI_SOURCE="${value}" ;;
            path_source) XRAY_AGENT_PROTOCOL_PATH_SOURCE="${value}" ;;
            mode) XRAY_AGENT_PROTOCOL_MODE="${value}" ;;
            alpn) XRAY_AGENT_PROTOCOL_ALPN="${value}" ;;
            fp) XRAY_AGENT_PROTOCOL_FP="${value}" ;;
            client_kind) XRAY_AGENT_PROTOCOL_CLIENT_KIND="${value}" ;;
            config_file) XRAY_AGENT_PROTOCOL_CONFIG_FILE="${value}" ;;
        esac
    done <"${profile_path}"
}

xray_agent_generate_clients_json() {
    local protocol="$1"
    local uuid_csv="$2"
    local xhttp_flow=""
    if [[ "${protocol}" == "VLESS_XHTTP" ]]; then
        xhttp_flow="${3-$(xray_agent_xhttp_vision_flow_for_new_config)}"
    fi
    jq -nc --arg protocol "${protocol}" --arg uuidCsv "${uuid_csv}" --arg xhttpFlow "${xhttp_flow}" '
      ($uuidCsv | split(",") | map(select(length > 0))) as $uuids
      | $uuids
      | map(
          if $protocol == "VLESS_TCP" then
            {id: ., flow: "xtls-rprx-vision"}
          elif $protocol == "VLESS_XHTTP" then
            {id: .} + (if $xhttpFlow != "" then {flow: $xhttpFlow} else {} end)
          elif $protocol == "HYSTERIA2" then
            {auth: ., level: 0, email: .}
          else
            error("未知的客户端类型: " + $protocol)
          end
        )'
}

xray_agent_generate_vless_decryption() {
    local vlessenc_output
    vlessenc_output="$("${ctlPath}" vlessenc 2>/dev/null)" || return 1
    awk '
        /Authentication: ML-KEM-768/ {pq = 1; next}
        pq && /"decryption"/ {
            split($0, part, "\"")
            print part[4]
            exit
        }
    ' <<<"${vlessenc_output}"
}

xray_agent_vless_decryption_key_material() {
    local decryption="$1"
    printf '%s\n' "${decryption}" | awk -F '.' '{print $NF}'
}

xray_agent_vless_encryption_from_decryption() {
    local decryption="$1"
    local key_material generated_output client_key
    [[ -n "${decryption}" && "${decryption}" != "none" ]] || {
        printf 'none\n'
        return 0
    }
    key_material="$(xray_agent_vless_decryption_key_material "${decryption}")"
    case "${#key_material}" in
        43)
            generated_output="$("${ctlPath}" x25519 -i "${key_material}" 2>/dev/null)" || return 1
            client_key="$(xray_agent_parse_x25519_field "${generated_output}" "Public key")"
            ;;
        86)
            generated_output="$("${ctlPath}" mlkem768 -i "${key_material}" 2>/dev/null)" || return 1
            client_key="$(xray_agent_parse_x25519_field "${generated_output}" "Client")"
            ;;
        *)
            return 1
            ;;
    esac
    [[ -n "${client_key}" ]] || return 1
    printf 'mlkem768x25519plus.native.0rtt.%s\n' "${client_key}"
}

xray_agent_prepare_vless_encryption() {
    if [[ -z "${VLESSDecryption:-}" ]]; then
        VLESSDecryption="$(xray_agent_generate_vless_decryption)" && [[ -n "${VLESSDecryption}" ]] || return 1
    fi
    VLESSEncryption="$(xray_agent_vless_encryption_from_decryption "${VLESSDecryption}")" || {
        echoContent red " ---> 无法从现有 VLESS 密钥推导客户端参数，已停止生成" >&2
        return 1
    }
}

xray_agent_generate_ech_material() {
    local ech_domain="$1"
    local ech_output
    ech_output="$("${ctlPath}" tls ech --serverName "${ech_domain}" 2>/dev/null)" || return 1
    ECHConfigList="$(awk '/^ECH config list:/ {getline; gsub(/\r/, "", $0); print; exit}' <<<"${ech_output}")"
    ECHServerKeys="$(awk '/^ECH server keys:/ {getline; gsub(/\r/, "", $0); print; exit}' <<<"${ech_output}")"
    [[ -n "${ECHConfigList}" && -n "${ECHServerKeys}" ]]
}

xray_agent_prepare_tls_ech() {
    local ech_domain="${TLSDomain:-${domain:-}}"
    if [[ -n "${ECHServerKeys:-}" ]]; then
        ECHConfigList="$(xray_agent_tls_ech_config_list_value)" && [[ -n "${ECHConfigList}" ]]
        return
    fi
    [[ -n "${ech_domain}" ]] || return 0
    if ! xray_agent_generate_ech_material "${ech_domain}"; then
        echoContent red " ---> 无法生成 TLS ECH，已停止生成" >&2
        return 1
    fi
}

xray_agent_tls_ech_server_keys_json_entry() {
    if [[ -n "${ECHServerKeys:-}" ]]; then
        printf ',\n          "echServerKeys": %s' "$(xray_agent_json_string "${ECHServerKeys}")"
    fi
}

xray_agent_vless_decryption_for_inbound() {
    case "$1" in
        direct) printf '%s\n' "${VLESSDecryption:-none}" ;;
        *) printf 'none\n' ;;
    esac
}

xray_agent_protocol_variant() {
    local requested_variant="${1:-}"
    if [[ "${XRAY_AGENT_PROTOCOL_SECURITY}" != auto ]]; then
        echo "${XRAY_AGENT_PROTOCOL_SECURITY}"
    elif [[ -n "${requested_variant}" ]]; then
        echo "${requested_variant}"
    elif [[ "${coreInstallType}" == "2" ]]; then
        echo "reality"
    else
        echo "tls"
    fi
}

xray_agent_protocol_address_value() {
    local variant
    variant="$(xray_agent_protocol_variant "${1:-}")"
    case "${XRAY_AGENT_PROTOCOL_ADDRESS_SOURCE}" in
        domain)
            echo "${domain}"
            ;;
        public_ip)
            if [[ "${variant}" == "reality" ]]; then
                xray_agent_select_public_ip_for_reality
            else
                getPublicIP
            fi
            ;;
        auto)
            if [[ "${variant}" == "reality" ]]; then
                xray_agent_select_public_ip_for_reality
            else
                echo "${domain}"
            fi
            ;;
    esac
}

xray_agent_protocol_port_value() {
    local variant
    variant="$(xray_agent_protocol_variant "${1:-}")"

    if [[ "${reuse443}" == "y" ]]; then
        echo "443"
        return 0
    fi

    case "${XRAY_AGENT_PROTOCOL_PORT_SOURCE}" in
        Port)
            echo "${Port}"
            ;;
        RealityPort)
            echo "${RealityPort}"
            ;;
        hysteria2)
            xray_agent_hysteria2_listen_port_value
            ;;
        auto)
            if [[ "${variant}" == "reality" ]]; then
                echo "${RealityPort}"
            else
                echo "${Port}"
            fi
            ;;
    esac
}

xray_agent_primary_reality_server_name() {
    echo "${RealityServerNames}" | sed 's/"//g' | awk -F ',' '{print $1}'
}

xray_agent_protocol_sni_value() {
    local variant
    variant="$(xray_agent_protocol_variant "${1:-}")"
    case "${XRAY_AGENT_PROTOCOL_SNI_SOURCE}" in
        domain)
            echo "${domain}"
            ;;
        reality_server_name)
            xray_agent_primary_reality_server_name
            ;;
        auto)
            if [[ "${variant}" == "reality" ]]; then
                xray_agent_primary_reality_server_name
            else
                echo "${domain}"
            fi
            ;;
    esac
}

xray_agent_protocol_path_value() {
    if [[ "${XRAY_AGENT_PROTOCOL_PATH_SOURCE}" == path ]]; then
        printf '/%s\n' "${path}"
    fi
}

xray_agent_xhttp_tls_client_mode() {
    local mode="${XHTTPMode:-auto}" file
    file="$(xray_agent_nginx_conf_file alone.conf)"
    if [[ "${mode}" == auto && -n "${path:-}" && -f "${file}" ]] &&
        awk -v route="/${path}" '
            $1 == "location" { selected = ($2 == route) }
            selected && $1 == "grpc_pass" && $2 ~ /^grpc:\/\/(127\.0\.0\.1|\[::1\]):31305;$/ { found=1 }
            $1 == "}" { selected=0 }
            END { exit !found }
        ' "${file}"; then
        mode=stream-up
    fi
    printf '%s\n' "${mode}"
}

xray_agent_tls_fallbacks_json() {
    jq -nc --arg nginxDest "$(xray_agent_loopback_endpoint 31300)" '[{dest:$nginxDest,xver:1}]'
}

xray_agent_reality_fallbacks_json() {
    local xhttp_dest
    xhttp_dest="$(xray_agent_loopback_endpoint 31305)"
    jq -nc --arg xhttpDest "${xhttp_dest}" '[{dest:$xhttpDest,xver:0}]'
}

xray_agent_csv_json_array() {
    local csv_value="$1"
    csv_value="${csv_value//\"/}"
    jq -nc --arg csv "${csv_value}" '
      $csv
      | split(",")
      | map(gsub("^\\s+|\\s+$"; ""))
      | map(select(length > 0))'
}

xray_agent_prepare_reality_mldsa65() {
    local status_json summary reason material
    status_json="$(xray_agent_reality_target_pq_status_json "$RealityDestDomain")" || return 1
    summary="$(jq -er '.summary' <<<"$status_json")" || return 1
    reason="$(jq -r '.reason' <<<"$status_json")"
    case "$summary" in
        unsuitable)
            if [[ -n "${RealityMldsa65Seed:-}" ]]; then
                echoContent yellow " ---> 将移除 ML-DSA-65 签名，更新后请重新导入分享链接。"
            fi
            RealityMldsa65Seed=
            RealityMldsa65Verify=
            echoContent yellow " ---> $reason，本次不配置 pqv。"
            return 0 ;;
        complete | partial) ;;
        *) echoContent red " ---> $reason，停止更新，不更改 ML-DSA-65 配置。" >&2; return 1 ;;
    esac
    if [[ -z "${RealityMldsa65Seed:-}" ]]; then
        material="$("$ctlPath" mldsa65 2>/dev/null)" || return 1
        RealityMldsa65Seed="$(xray_agent_parse_x25519_field "$material" Seed)"
        [[ -n "$RealityMldsa65Seed" ]] || return 1
    fi
    RealityMldsa65Verify="$(xray_agent_reality_mldsa65_verify_value)" || return 1
    echoContent green " ---> $reason，将配置 ML-DSA-65 签名。"
}

xray_agent_reality_mldsa65_seed_json_entry() {
    if [[ -n "${RealityMldsa65Seed:-}" ]]; then
        printf ',\n          "mldsa65Seed": %s' "$(xray_agent_json_string "${RealityMldsa65Seed}")"
    fi
}

xray_agent_tls_certificate_json() {
    local base="${XRAY_AGENT_TLS_DIR}/${TLSDomain}" responder=
    if [[ -s "${base}.crt" ]]; then
        responder="$(openssl x509 -in "${base}.crt" -noout -ocsp_uri)" || return 1
    fi
    jq -nc --arg base "${base}" --arg responder "${responder}" '
        {certificateFile:($base+".crt"), keyFile:($base+".key")}
        + (if $responder != "" then {ocspStapling:3600} else {} end)'
}

xray_agent_render_vless_tcp_tls_inbound() {
    local clients_json="$1"
    local accept_proxy_protocol="$2"
    local sniffing_json="$3"
    local XRAY_SOCKOPT_JSON="$4"
    xray_agent_load_protocol_profile "vless_tcp_tls"
    xray_agent_export_xray_network_template_vars "$accept_proxy_protocol" "${reuse443:-n}"
    export XRAY_CLIENTS_JSON="${clients_json}"
    export XRAY_FALLBACKS_JSON
    export XRAY_SNIFFING_JSON="${sniffing_json}"
    export XRAY_INBOUND_PORT="${Port}"
    export XRAY_INBOUND_TAG="VLESSTCP"
    export XRAY_ACCEPT_PROXY_PROTOCOL="${accept_proxy_protocol}"
    local XRAY_TLS_CERTIFICATE_JSON
    XRAY_TLS_CERTIFICATE_JSON="$(xray_agent_tls_certificate_json)" || return 1
    export XRAY_VLESS_DECRYPTION
    export XRAY_TLS_ECH_SERVER_KEYS_JSON_ENTRY
    XRAY_FALLBACKS_JSON="$(xray_agent_tls_fallbacks_json)"
    XRAY_VLESS_DECRYPTION="$(xray_agent_vless_decryption_for_inbound fallback)"
    XRAY_TLS_ECH_SERVER_KEYS_JSON_ENTRY="$(xray_agent_tls_ech_server_keys_json_entry)"
    xray_agent_render_template "${XRAY_AGENT_TEMPLATE_DIR}/xray/inbounds/${XRAY_AGENT_PROTOCOL_INBOUND_TEMPLATE}" "${configPath}${XRAY_AGENT_PROTOCOL_CONFIG_FILE}"
}

xray_agent_render_vless_reality_tcp_inbound() {
    local clients_json="$1"
    local accept_proxy_protocol="$2"
    local sniffing_json="$3"
    local XRAY_SOCKOPT_JSON="$4"
    xray_agent_load_protocol_profile "vless_reality_tcp"
    xray_agent_export_xray_network_template_vars "$accept_proxy_protocol" "${reuse443:-n}"
    export XRAY_CLIENTS_JSON="${clients_json}"
    export XRAY_FALLBACKS_JSON
    export XRAY_SNIFFING_JSON="${sniffing_json}"
    export XRAY_INBOUND_PORT="${RealityPort}"
    export XRAY_INBOUND_TAG="VLESSReality"
    export XRAY_ACCEPT_PROXY_PROTOCOL="${accept_proxy_protocol}"
    export XRAY_REALITY_TARGET="${RealityDestDomain}"
    export XRAY_REALITY_SERVER_NAMES_JSON
    export XRAY_REALITY_PRIVATE_KEY="${RealityPrivateKey}"
    export XRAY_REALITY_SHORT_IDS_JSON
    export XRAY_REALITY_MLDSA65_SEED_JSON_ENTRY
    export XRAY_VLESS_DECRYPTION
    XRAY_FALLBACKS_JSON="$(xray_agent_reality_fallbacks_json)"
    XRAY_REALITY_SERVER_NAMES_JSON="$(xray_agent_csv_json_array "${RealityServerNames}")"
    local file="${configPath}${XRAY_AGENT_PROTOCOL_CONFIG_FILE}"
    if [[ -f "${file}" ]]; then
        XRAY_REALITY_SHORT_IDS_JSON="$(jq -ec '.inbounds[0].streamSettings.realitySettings.shortIds | select(type=="array" and length>0)' "${file}")" || return 1
    else
        XRAY_REALITY_SHORT_IDS_JSON="$(jq -nc --arg sid "${RealityShortID}" '[$sid]')" || return 1
    fi
    XRAY_REALITY_MLDSA65_SEED_JSON_ENTRY="$(xray_agent_reality_mldsa65_seed_json_entry)"
    XRAY_VLESS_DECRYPTION="$(xray_agent_vless_decryption_for_inbound fallback)"
    xray_agent_render_template "${XRAY_AGENT_TEMPLATE_DIR}/xray/inbounds/${XRAY_AGENT_PROTOCOL_INBOUND_TEMPLATE}" "${configPath}${XRAY_AGENT_PROTOCOL_CONFIG_FILE}"
}

xray_agent_render_vless_xhttp_inbound() {
    local clients_json="$1"
    local inbound_port="$2"
    local sniffing_json="$3"
    local XRAY_SOCKOPT_JSON="$4"
    xray_agent_load_protocol_profile "vless_xhttp"
    xray_agent_export_xray_network_template_vars
    export XRAY_CLIENTS_JSON="${clients_json}"
    export XRAY_INBOUND_PORT="${inbound_port}"
    export XRAY_INBOUND_TAG="VLESSXHTTP"
    export XRAY_XHTTP_PATH="/${path}"
    local mode
    mode="$(xray_agent_xhttp_mode_from_inbound "$(xray_agent_xhttp_inbound_file)")" || return 1
    XRAY_XHTTP_MODE_JSON="$(xray_agent_json_string "${mode:-${XRAY_AGENT_PROTOCOL_MODE}}")" || return 1
    export XRAY_SNIFFING_JSON="${sniffing_json}"
    export XRAY_VLESS_DECRYPTION
    XRAY_VLESS_DECRYPTION="$(xray_agent_vless_decryption_for_inbound direct)"
    xray_agent_render_template "${XRAY_AGENT_TEMPLATE_DIR}/xray/inbounds/${XRAY_AGENT_PROTOCOL_INBOUND_TEMPLATE}" "${configPath}${XRAY_AGENT_PROTOCOL_CONFIG_FILE}"
}

xray_agent_hysteria2_default_masquerade_url() {
    local include_existing="${1:-true}"
    xray_agent_hysteria2_default_masquerade_with_source "${include_existing}"
    printf '%s\n' "${XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_URL:-}"
}

xray_agent_hysteria2_default_masquerade_with_source() {
    local include_existing="${1:-true}"
    local candidate
    XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_URL=
    XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_SOURCE=

    if [[ "${include_existing}" == "true" && -n "${Hysteria2MasqueradeURL:-}" ]]; then
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_URL="${Hysteria2MasqueradeURL}"
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_SOURCE="已有配置"
        return 0
    fi

    candidate="$(xray_agent_nginx_real_site_masquerade_url)" || return 1
    if [[ -n "${candidate}" ]]; then
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_URL="${candidate}"
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_SOURCE="本机/自有站点"
        return 0
    fi

    candidate="$(xray_agent_hysteria2_nginx_masquerade_url)"
    if [[ -n "${candidate}" ]]; then
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_URL="${candidate}"
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_SOURCE="现有 Nginx 回落站点"
        return 0
    fi

    candidate="$(xray_agent_hysteria2_reality_masquerade_url)"
    if [[ -n "${candidate}" ]]; then
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_URL="${candidate}"
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_SOURCE="Reality 目标站点"
        return 0
    fi

    candidate="$(xray_agent_nginx_masquerade_context_json | jq -r 'select(.source != "real-site") | .masquerade_url // empty')"
    if [[ -n "${candidate}" ]]; then
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_URL="${candidate}"
        XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_SOURCE="外部兜底"
        return 0
    fi

    return 0
}

xray_agent_hysteria2_nginx_masquerade_url() {
    local nginx_file="${nginxConfigPath:-}/alone.conf"
    [[ -f "${nginx_file}" ]] || return 0
    awk '$1 == "proxy_pass" && $2 ~ /^https?:\/\// {gsub(";","",$2); print $2; exit}' "${nginx_file}"
}

xray_agent_hysteria2_reality_masquerade_url() {
    local target="${RealityDestDomain:-}"
    target="${target//\"/}"
    [[ -n "${target}" ]] || return 0
    target="${target%%,*}"
    target="${target#https://}"
    target="${target#http://}"
    target="${target%%/*}"
    target="${target%%:*}"
    [[ -n "${target}" ]] || return 0
    printf 'https://%s/\n' "${target}"
}

xray_agent_hysteria2_domain_candidates() {
    {
        if [[ -n "${Hysteria2Domain:-}" ]]; then
            printf '%s\n' "${Hysteria2Domain}"
        fi
        if [[ -n "${domain:-}" ]]; then
            xray_agent_cert_normalize_domain "${domain}"
        fi
        if [[ -n "${TLSDomain:-}" ]]; then
            xray_agent_cert_normalize_domain "${TLSDomain}"
        fi
        xray_agent_cert_inventory_domains
    } | sed '/^\*$/d;/^$/d' | awk '!seen[$0]++'
}

xray_agent_hysteria2_cert_pair_exists() {
    local cert_domain="$1"
    [[ -f "${XRAY_AGENT_TLS_DIR:-/etc/xray-agent/tls}/${cert_domain}.crt" &&
        -f "${XRAY_AGENT_TLS_DIR:-/etc/xray-agent/tls}/${cert_domain}.key" ]]
}

xray_agent_hysteria2_domain_candidate_status() {
    local candidate="$1"
    local current_tls="${TLSDomain:-}"
    local days_left match_status

    if xray_agent_hysteria2_cert_pair_exists "${candidate}"; then
        if days_left="$(xray_agent_cert_days_left "${XRAY_AGENT_TLS_DIR:-/etc/xray-agent/tls}/${candidate}.crt" 2>/dev/null)"; then
            match_status="$(xray_agent_cert_key_match_status "${XRAY_AGENT_TLS_DIR:-/etc/xray-agent/tls}/${candidate}.crt" "${XRAY_AGENT_TLS_DIR:-/etc/xray-agent/tls}/${candidate}.key")"
            printf '证书文件完整，到期剩余=%s天，私钥=%s\n' "${days_left}" "${match_status}"
        else
            printf '证书文件完整\n'
        fi
    elif [[ -n "${current_tls}" && "${candidate}" == "${domain:-}" ]] && xray_agent_hysteria2_cert_pair_exists "${current_tls}"; then
        printf '使用当前 TLS 证书: %s\n' "${current_tls}"
    elif xray_agent_acme_method "$candidate" >/dev/null; then
        printf 'acme 记录存在，可安装证书文件\n'
    else
        printf '需要申请或安装证书\n'
    fi
}

xray_agent_hysteria2_read_custom_domain() {
    local input_domain normalized_domain
    while true; do
        echoContent yellow "请输入 Hysteria2 使用的域名[必须是自己控制且可签发证书的真实域名]:"
        read -r -p "域名:" input_domain || return 1
        normalized_domain="$(xray_agent_cert_normalize_domain "${input_domain}")"
        if xray_agent_cert_domain_valid "${normalized_domain}"; then
            XRAY_AGENT_HYSTERIA2_SELECTED_DOMAIN="${normalized_domain}"
            return 0
        fi
        echoContent red " ---> 域名不合法，请输入真实域名，例如 example.com"
    done
}

xray_agent_hysteria2_select_tls_domain() {
    local candidates=()
    local selected_item candidate_index normalized_input
    XRAY_AGENT_HYSTERIA2_SELECTED_DOMAIN=
    mapfile -t candidates < <(xray_agent_hysteria2_domain_candidates)

    if [[ "${#candidates[@]}" -eq 0 ]]; then
        xray_agent_hysteria2_read_custom_domain
        return $?
    fi

    echoContent skyBlue "-------------------------Hysteria2证书域名---------------------"
    echoContent yellow "请选择 Hysteria2 使用的域名。回车使用推荐项，也可以输入 0 自定义。"
    for candidate_index in "${!candidates[@]}"; do
        echoContent yellow "$((candidate_index + 1)).${candidates[$candidate_index]} ($(xray_agent_hysteria2_domain_candidate_status "${candidates[$candidate_index]}"))"
    done
    echoContent yellow "0.自定义域名"
    read -r -p "请选择[回车=1]:" selected_item || return 1
    selected_item="${selected_item:-1}"

    if [[ "${selected_item}" == "0" ]]; then
        xray_agent_hysteria2_read_custom_domain
        return $?
    fi
    if xray_agent_positive_integer "${selected_item}" && ((selected_item <= ${#candidates[@]})); then
        XRAY_AGENT_HYSTERIA2_SELECTED_DOMAIN="${candidates[$((selected_item - 1))]}"
        return 0
    fi

    normalized_input="$(xray_agent_cert_normalize_domain "${selected_item}")"
    if xray_agent_cert_domain_valid "${normalized_input}"; then
        XRAY_AGENT_HYSTERIA2_SELECTED_DOMAIN="${normalized_input}"
        return 0
    fi

    echoContent red " ---> 选择错误"
    return 1
}

xray_agent_hysteria2_prompt_mbps() {
    local label="$1"
    local direction_hint="$2"
    local default_value="${3:-0}"
    local input_value
    while true; do
        read -r -p "${label}[Mbps，${direction_hint}，回车默认${default_value}，0=不写Brutal参数]:" input_value
        input_value="${input_value:-${default_value}}"
        if [[ "${input_value}" =~ ^[0-9]+$ ]]; then
            printf '%s\n' "${input_value}"
            return 0
        fi
        echoContent red " ---> 请输入整数 Mbps" >&2
    done
}

xray_agent_hysteria2_port_spec_valid() {
    local port_spec="$1"
    local item start end start_num end_num
    local -a items
    [[ -n "${port_spec}" && "${port_spec}" != *[[:space:]]* ]] || return 1
    [[ "${port_spec}" =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] || return 1

    IFS=',' read -r -a items <<<"${port_spec}"
    for item in "${items[@]}"; do
        if [[ "${item}" == *-* ]]; then
            start="${item%-*}"
            end="${item#*-}"
        else
            start="${item}"
            end="${item}"
        fi
        ((${#start} <= 5 && ${#end} <= 5)) || return 1
        start_num=$((10#${start}))
        end_num=$((10#${end}))
        ((start_num >= 1 && start_num <= 65535 && end_num >= 1 && end_num <= 65535 && start_num <= end_num)) || return 1
    done
}

xray_agent_hysteria2_hop_interval_valid() {
    [[ "$1" =~ ^[1-9][0-9]{0,3}$ ]] && (($1 >= 5 && $1 <= 3600))
}

xray_agent_hysteria2_prompt_hop_interval() {
    local default_value="${1:-30}"
    local input_value
    while true; do
        read -r -p "端口跳跃间隔[秒，回车默认${default_value}]:" input_value
        input_value="${input_value:-${default_value}}"
        if xray_agent_hysteria2_hop_interval_valid "${input_value}"; then
            printf '%s\n' "${input_value}"
            return 0
        fi
        echoContent red " ---> 请输入 5-3600 之间的整数秒" >&2
    done
}

xray_agent_hysteria2_prompt_hop_ports() {
    local default_ports="${1:-20000-50000}"
    local input_ports
    while true; do
        read -r -p "端口跳跃范围[例 20000-50000 或 20000-20010,30000，回车默认${default_ports}]:" input_ports
        input_ports="${input_ports:-${default_ports}}"
        if xray_agent_hysteria2_port_spec_valid "${input_ports}"; then
            printf '%s\n' "${input_ports}"
            return 0
        fi
        echoContent red " ---> 端口范围格式错误，请输入 1-65535 内的端口或端口段" >&2
    done
}

xray_agent_hysteria2_prompt_port_hopping() {
    local enable_hop default_ports
    echoContent yellow " ---> Hysteria2 支持端口跳跃；启用后客户端会在多个 UDP 端口之间切换。"
    echoContent yellow " ---> Xray 仍只监听 UDP/443；脚本会把跳跃端口 REDIRECT 到该监听端口。"
    echoContent yellow " ---> 这些 UDP 端口必须在云安全组放行。不想启用可输入 n。"
    if ! xray_agent_prompt_yes_no "是否启用 Hysteria2 端口跳跃？" "y"; then
        Hysteria2HopPorts=
        Hysteria2HopInterval=
        return 0
    fi

    default_ports="${Hysteria2HopPorts:-20000-50000}"
    Hysteria2HopPorts="$(xray_agent_hysteria2_prompt_hop_ports "${default_ports}")"
    Hysteria2HopInterval="$(xray_agent_hysteria2_prompt_hop_interval "${Hysteria2HopInterval:-30}")"
}

xray_agent_hysteria2_allow_hop_ports() {
    local port_spec="${Hysteria2HopPorts:-}"
    local item
    [[ -n "${port_spec}" ]] || return 0
    if ! xray_agent_hysteria2_port_spec_valid "${port_spec}"; then
        echoContent yellow " ---> Hysteria2 端口跳跃范围格式无效，已跳过本机防火墙放行: ${port_spec}"
        return 0
    fi
    while IFS= read -r item; do
        allowPort "$item" udp || echoContent red " ---> 已应用配置，但本机 UDP/$item 放行失败，请检查防火墙" >&2
    done < <(xray_agent_hysteria2_port_spec_items "$port_spec")
    echoContent yellow " ---> 请确认云厂商安全组/外部防火墙也已放行 UDP/${port_spec}；本机防火墙放行和 REDIRECT 都无法处理云侧丢包。"
}

xray_agent_hysteria2_hop_redirect_comment() {
    printf 'xray-agent hysteria2 udp-hop\n'
}

xray_agent_hysteria2_port_spec_items() {
    local port_spec="$1"
    local item
    local -a hop_items
    [[ -n "${port_spec}" ]] || return 0
    IFS=',' read -r -a hop_items <<<"${port_spec}"
    for item in "${hop_items[@]}"; do
        [[ -n "${item}" ]] && printf '%s\n' "${item}"
    done
}

xray_agent_hysteria2_hop_redirect_backend() {
    if command -v iptables >/dev/null 2>&1; then
        printf 'iptables\n'
        return 0
    fi
    if command -v nft >/dev/null 2>&1; then
        printf 'nft\n'
        return 0
    fi
    return 1
}

xray_agent_hysteria2_iptables_redirects() {
    local action="$1" tool="$2" ports="$3" listen_port="$4" comment item
    comment="$(xray_agent_hysteria2_hop_redirect_comment)"
    while IFS= read -r item; do
        [[ "$item" == "$listen_port" ]] && continue
        xray_agent_iptables_rule "$action" "$tool" nat PREROUTING -p udp --dport "${item/-/:}" \
            -m comment --comment "$comment" -j REDIRECT --to-ports "$listen_port" || return $?
    done < <(xray_agent_hysteria2_port_spec_items "$ports")
}

xray_agent_hysteria2_nft_redirect_item_present() {
    local item="$1"
    local listen_port="$2"
    local comment
    comment="$(xray_agent_hysteria2_hop_redirect_comment)"
    nft list chain inet xray_agent prerouting 2>/dev/null | awk -v item="${item}" -v listen_port="${listen_port}" -v comment="${comment}" '
        index($0, "udp dport " item) &&
        (index($0, "redirect to :" listen_port) || index($0, "redirect to " listen_port)) &&
        index($0, comment) {
            found = 1
        }
        END { exit(found ? 0 : 1) }
    '
}

xray_agent_hysteria2_nft_redirects_present() {
    local port_spec="$1"
    local listen_port="$2"
    local item
    command -v nft >/dev/null 2>&1 || return 1
    nft list chain inet xray_agent prerouting >/dev/null 2>&1 || return 1
    while IFS= read -r item; do
        [[ "${item}" == "${listen_port}" ]] && continue
        xray_agent_hysteria2_nft_redirect_item_present "${item}" "${listen_port}" || return 1
    done < <(xray_agent_hysteria2_port_spec_items "${port_spec}")
}

xray_agent_hysteria2_hop_redirect_state() {
    local ports="${1:-${Hysteria2HopPorts:-}}"
    local listen_port="${2:-${Hysteria2Port:-443}}"
    local backend
    [[ -n "${ports}" ]] || {
        printf 'disabled\n'
        return 0
    }
    if ! xray_agent_hysteria2_port_spec_valid "${ports}"; then
        printf 'invalid\n'
        return 1
    fi
    backend="$(xray_agent_hysteria2_hop_redirect_backend)" || {
        printf 'no_backend\n'
        return 1
    }
    case "${backend}" in
        iptables)
            if xray_agent_hysteria2_iptables_redirects check iptables "${ports}" "${listen_port}"; then
                printf 'normal\n'
                return 0
            fi
            ;;
        nft)
            if xray_agent_hysteria2_nft_redirects_present "${ports}" "${listen_port}"; then
                printf 'normal\n'
                return 0
            fi
            ;;
    esac
    printf 'missing\n'
    return 1
}

xray_agent_hysteria2_hop_redirect_state_label() {
    case "$1" in
        normal) printf '正常\n' ;;
        missing) printf '缺失\n' ;;
        invalid) printf '范围无效\n' ;;
        no_backend) printf '未检测到 iptables/nft\n' ;;
        disabled) printf '未启用\n' ;;
        *) printf '未知\n' ;;
    esac
}

xray_agent_hysteria2_hop_redirect_status() {
    local state
    state="$(xray_agent_hysteria2_hop_redirect_state "$@")"
    xray_agent_hysteria2_hop_redirect_state_label "${state}"
}

xray_agent_hysteria2_nft_ensure_chain() {
    command -v nft >/dev/null 2>&1 || return 1
    nft list table inet xray_agent >/dev/null 2>&1 || nft add table inet xray_agent >/dev/null 2>&1 || return 1
    nft list chain inet xray_agent prerouting >/dev/null 2>&1 ||
        nft add chain inet xray_agent prerouting '{ type nat hook prerouting priority dstnat; policy accept; }' >/dev/null 2>&1
}

xray_agent_hysteria2_nft_remove_redirects() {
    local comment handle
    command -v nft >/dev/null 2>&1 || return 0
    nft list chain inet xray_agent prerouting >/dev/null 2>&1 || return 0
    comment="$(xray_agent_hysteria2_hop_redirect_comment)"
    while IFS= read -r handle; do
        [[ -n "${handle}" ]] || continue
        nft delete rule inet xray_agent prerouting handle "${handle}" || return 1
    done < <(nft -a list chain inet xray_agent prerouting 2>/dev/null | awk -v comment="${comment}" '
        index($0, comment) {
            for (i = 1; i <= NF; i++) {
                if ($i == "handle") {
                    print $(i + 1)
                }
            }
        }
    ' | sort -rn)
}

xray_agent_hysteria2_nft_apply_redirects() {
    local port_spec="$1"
    local listen_port="$2"
    local comment item
    xray_agent_hysteria2_nft_ensure_chain || return 1
    comment="$(xray_agent_hysteria2_hop_redirect_comment)"
    while IFS= read -r item; do
        [[ "${item}" == "${listen_port}" ]] && continue
        nft add rule inet xray_agent prerouting udp dport "${item}" redirect to ":${listen_port}" comment "\"${comment}\"" || return 1
    done < <(xray_agent_hysteria2_port_spec_items "${port_spec}")
}

xray_agent_hysteria2_save_redirect_rules() {
    if systemctl status netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null || return 1
    elif command -v nft >/dev/null 2>&1 && systemctl status nftables >/dev/null 2>&1; then
        local temp_file
        temp_file="$(mktemp /etc/nftables.conf.XXXXXX)" || return 1
        if ! nft list ruleset >"${temp_file}" || ! mv -fT -- "${temp_file}" /etc/nftables.conf; then
            rm -f -- "${temp_file}"
            return 1
        fi
    fi
}

xray_agent_hysteria2_remove_hop_redirects() {
    local ports="$1"
    local listen_port="${2:-443}"
    [[ -n "${ports}" ]] || return 0
    if command -v iptables >/dev/null 2>&1; then
        xray_agent_hysteria2_iptables_redirects remove iptables "${ports}" "${listen_port}" || return 1
        if command -v ip6tables >/dev/null 2>&1; then
            xray_agent_hysteria2_iptables_redirects remove ip6tables "${ports}" "${listen_port}" || return 1
        fi
    fi
    if command -v nft >/dev/null 2>&1; then
        xray_agent_hysteria2_nft_remove_redirects || return 1
    fi
    xray_agent_hysteria2_save_redirect_rules
}

xray_agent_hysteria2_apply_hop_redirects() {
    local ports="$1"
    local listen_port="${2:-443}"
    [[ -n "${ports}" ]] || return 0
    if ! xray_agent_hysteria2_port_spec_valid "${ports}"; then
        echoContent red " ---> Hysteria2 端口跳跃范围格式无效，未写入本机 REDIRECT"
        return 1
    fi
    if command -v iptables >/dev/null 2>&1; then
        if ! xray_agent_hysteria2_iptables_redirects apply iptables "${ports}" "${listen_port}"; then
            xray_agent_hysteria2_iptables_redirects remove iptables "${ports}" "${listen_port}"
            return 1
        fi
        if command -v ip6tables >/dev/null 2>&1; then
            xray_agent_hysteria2_iptables_redirects apply ip6tables "${ports}" "${listen_port}" || echoContent yellow " ---> IPv6 UDP REDIRECT 写入失败，已保留 IPv4 规则。"
        fi
        xray_agent_hysteria2_save_redirect_rules
        return $?
    fi
    if command -v nft >/dev/null 2>&1; then
        xray_agent_hysteria2_nft_remove_redirects || return 1
        if ! xray_agent_hysteria2_nft_apply_redirects "${ports}" "${listen_port}"; then
            xray_agent_hysteria2_nft_remove_redirects
            return 1
        fi
        xray_agent_hysteria2_save_redirect_rules
        return $?
    fi
    echoContent red " ---> 未检测到 iptables/nft，无法创建 Hysteria2 UDP REDIRECT"
    return 1
}

xray_agent_hysteria2_repair_hop_redirects() {
    local ports="${1:-${Hysteria2HopPorts:-}}"
    local listen_port="${2:-${Hysteria2Port:-443}}"
    local state label
    state="$(xray_agent_hysteria2_hop_redirect_state "${ports}" "${listen_port}")"
    label="$(xray_agent_hysteria2_hop_redirect_state_label "${state}")"

    case "${state}" in
        disabled)
            echoContent yellow " ---> 当前未启用 Hysteria2 端口跳跃，无需检查 REDIRECT"
            return 0
            ;;
        normal)
            echoContent green " ---> Hysteria2 端口跳跃 REDIRECT 正常: UDP/${ports} -> UDP/${listen_port}"
            echoContent yellow " ---> 请确认云厂商安全组/外部防火墙已放行 UDP/${ports}；本机 REDIRECT 正常也无法处理云侧丢包。"
            return 0
            ;;
        invalid)
            echoContent red " ---> Hysteria2 端口跳跃范围无效: ${ports}"
            return 1
            ;;
        no_backend)
            echoContent red " ---> 未检测到 iptables/nft，无法检查或修复 Hysteria2 UDP REDIRECT"
            return 1
            ;;
    esac

    echoContent yellow " ---> Hysteria2 端口跳跃 REDIRECT ${label}，正在重建 UDP/${ports} -> UDP/${listen_port}"
    if ! xray_agent_hysteria2_apply_hop_redirects "${ports}" "${listen_port}"; then
        echoContent red " ---> Hysteria2 端口跳跃 REDIRECT 修复失败"
        return 1
    fi

    state="$(xray_agent_hysteria2_hop_redirect_state "${ports}" "${listen_port}")"
    if [[ "${state}" == "normal" ]]; then
        echoContent green " ---> Hysteria2 端口跳跃 REDIRECT 已修复: UDP/${ports} -> UDP/${listen_port}"
        echoContent yellow " ---> 请确认云厂商安全组/外部防火墙已放行 UDP/${ports}；本机 REDIRECT 正常也无法处理云侧丢包。"
        return 0
    fi

    label="$(xray_agent_hysteria2_hop_redirect_state_label "${state}")"
    echoContent red " ---> Hysteria2 端口跳跃 REDIRECT 修复后仍异常: ${label}"
    return 1
}

xray_agent_hysteria2_replace_hop_redirects() {
    local old_ports="${1:-}"
    local new_ports="${2:-}"
    local old_port="${3:-443}" new_port="${4:-443}"
    xray_agent_hysteria2_remove_hop_redirects "${old_ports}" "${old_port}" || return 1
    if [[ -n "${new_ports}" ]]; then
        xray_agent_hysteria2_apply_hop_redirects "${new_ports}" "${new_port}" || return 1
        xray_agent_hysteria2_hop_redirect_state "${new_ports}" "${new_port}" >/dev/null
    fi
}

xray_agent_hysteria2_listen_port_value() {
    printf '%s\n' "${Hysteria2Port:-443}"
}

xray_agent_hysteria2_hop_ports_value() {
    if [[ -n "${Hysteria2HopPorts:-}" ]]; then
        printf '%s\n' "${Hysteria2HopPorts}"
    fi
}

xray_agent_hysteria2_share_mport_param() {
    local hop_ports
    hop_ports="$(xray_agent_hysteria2_hop_ports_value)"
    [[ -n "${hop_ports}" ]] || return 0
    printf '&mport=%s' "$(xray_agent_urlencode "${hop_ports}")"
}

xray_agent_hysteria2_display_ports() {
    local listen_port hop_ports
    listen_port="$(xray_agent_hysteria2_listen_port_value)"
    hop_ports="$(xray_agent_hysteria2_hop_ports_value)"
    if [[ -n "${hop_ports}" ]]; then
        printf '%s/UDP，端口跳跃: %s/UDP\n' "${listen_port}" "${hop_ports}"
    else
        printf '%s/UDP\n' "${listen_port}"
    fi
}

xray_agent_hysteria2_prepare_tls_domain() {
    local previous_domain="${domain:-}" previous_tls_domain="${TLSDomain:-}" selected_domain
    xray_agent_runtime_lock -x || return 1
    xray_agent_cert_recovery_clear || return 1
    xray_agent_hysteria2_select_tls_domain || return 1
    selected_domain="${XRAY_AGENT_HYSTERIA2_SELECTED_DOMAIN}"
    [[ -n "${selected_domain:-}" ]] || xray_agent_error " ---> Hysteria2 域名不可为空"
    domain="${selected_domain}"
    if [[ "${selected_domain}" == "${previous_domain}" && -n "${previous_tls_domain}" ]]; then
        TLSDomain="${previous_tls_domain}"
    else
        TLSDomain="${selected_domain}"
    fi

    if [[ "${selected_domain}" != "${previous_domain}" || ! -v install_committed || "${install_committed}" == true ]]; then
        installTLS 1 hysteria2 || return 1
    fi
    Hysteria2Domain="${domain}"
    if [[ ! -v install_committed || "${install_committed}" == true ]]; then
        installCronTLS 1 || return 1
    fi
}

xray_agent_hysteria2_url_valid() {
    local candidate="$1"
    local url_host
    [[ "${candidate}" =~ ^https?:// ]] || return 1
    [[ "${candidate}" != *[[:space:]]* ]] || return 1
    url_host="${candidate#http://}"
    url_host="${url_host#https://}"
    url_host="${url_host%%/*}"
    url_host="${url_host%%:*}"
    [[ -n "${url_host}" ]] || return 1
    xray_agent_validate_domain "${url_host}" || [[ "${url_host}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

xray_agent_validate_reuse_hysteria2_config() {
    local masquerade_url="${1:-${Hysteria2MasqueradeURL:-}}"
    local up_mbps="${2:-${Hysteria2BrutalUpMbps:-}}"
    local down_mbps="${3:-${Hysteria2BrutalDownMbps:-}}"
    local hop_ports="${4:-${Hysteria2HopPorts:-}}"
    local hop_interval="${5:-${Hysteria2HopInterval:-}}"

    if [[ -z "${masquerade_url}" ]]; then
        xray_agent_reuse_result block "未检测到 Hysteria2 回落 URL"
        return 1
    fi
    if ! xray_agent_hysteria2_url_valid "${masquerade_url}"; then
        xray_agent_reuse_result block "Hysteria2 回落 URL 不合法: ${masquerade_url}"
        return 1
    fi
    if [[ -n "${up_mbps}" ]]; then
        if [[ ! "${up_mbps}" =~ ^[0-9]+$ ]]; then
            xray_agent_reuse_result block "Brutal 上行值不是整数 Mbps: ${up_mbps}"
            return 1
        fi
    fi
    if [[ -n "${down_mbps}" ]]; then
        if [[ ! "${down_mbps}" =~ ^[0-9]+$ ]]; then
            xray_agent_reuse_result block "Brutal 下行值不是整数 Mbps: ${down_mbps}"
            return 1
        fi
    fi
    if [[ -n "${hop_ports}" ]]; then
        if ! xray_agent_hysteria2_port_spec_valid "${hop_ports}"; then
            xray_agent_reuse_result block "端口跳跃范围不合法: ${hop_ports}"
            return 1
        fi
    fi
    if [[ -n "${hop_interval}" ]]; then
        if ! xray_agent_hysteria2_hop_interval_valid "${hop_interval}"; then
            xray_agent_reuse_result block "端口跳跃间隔不在 5-3600 秒范围: ${hop_interval}"
            return 1
        fi
    fi
    xray_agent_reuse_result ok "Hysteria2 回落 URL、带宽和端口跳跃配置格式可用"
}

xray_agent_hysteria2_reuse_summary() {
    printf 'URL=%s BrutalUp=%s BrutalDown=%s Hop=%s Interval=%s\n' \
        "${Hysteria2MasqueradeURL:-未检测}" \
        "${Hysteria2BrutalUpMbps:-0}" \
        "${Hysteria2BrutalDownMbps:-0}" \
        "${Hysteria2HopPorts:-未启用}" \
        "${Hysteria2HopInterval:-30}"
}

xray_agent_hysteria2_prepare_runtime() {
    local reuse_hysteria2_config="n"
    local default_masquerade_url default_masquerade_source input_masquerade_url
    xray_agent_hysteria2_prepare_tls_domain || return 1
    if [[ "$(xray_agent_public_ip_total_count)" -gt 1 ]]; then
        echoContent yellow " ---> 检测到多个公网 IP。Hysteria2/UDP 在多出口场景可能需要你确认系统路由和云防火墙，避免 UDP 回复源地址不一致。"
    fi
    checkUDPPort 443 || return 1
    allowPort 443 udp || return 1

    if [[ -n "${Hysteria2MasqueradeURL:-}" ]]; then
        xray_agent_validate_reuse_hysteria2_config || true
        xray_agent_print_reuse_check_result "Hysteria2 上次配置" "$(xray_agent_hysteria2_reuse_summary)" "$(xray_agent_reuse_status)" "$(xray_agent_reuse_reason)"
        if xray_agent_reuse_can_prompt && xray_agent_prompt_yes_no "是否继续使用上次 Hysteria2 配置？" "y"; then
            reuse_hysteria2_config="y"
        else
            echoContent yellow " ---> 下一步: 重新填写 Hysteria2 回落 URL、带宽和端口跳跃配置"
            reuse_hysteria2_config="n"
        fi
    fi

    if [[ "${reuse_hysteria2_config}" != "y" ]]; then
        xray_agent_hysteria2_default_masquerade_with_source false
        default_masquerade_url="${XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_URL:-}"
        default_masquerade_source="${XRAY_AGENT_HYSTERIA2_DEFAULT_MASQUERADE_SOURCE:-外部兜底}"
        if [[ -n "${default_masquerade_url}" ]]; then
            echoContent yellow "请输入 Hysteria2 回落 URL，[回车使用 ${default_masquerade_url}，默认来源: ${default_masquerade_source}]:"
        else
            echoContent yellow "请输入 Hysteria2 回落 URL[例如 https://www.example.com/]:"
        fi
        read -r -p "URL:" input_masquerade_url
        Hysteria2MasqueradeURL="${input_masquerade_url:-${default_masquerade_url}}"
        [[ -n "${Hysteria2MasqueradeURL}" ]] || xray_agent_error " ---> Hysteria2 回落 URL 不可为空"
        echoContent yellow " ---> Hysteria2 Brutal 带宽按服务端视角填写：服务端上行≈客户端下载，服务端下行≈客户端上传。"
        echoContent yellow " ---> 填 0 或直接回车表示不写 Brutal 参数，不是自动测速；不确定就保持 0。"
        Hysteria2BrutalUpMbps="$(xray_agent_hysteria2_prompt_mbps "服务端上行带宽" "约等于客户端下载" "${Hysteria2BrutalUpMbps:-0}")"
        Hysteria2BrutalDownMbps="$(xray_agent_hysteria2_prompt_mbps "服务端下行带宽" "约等于客户端上传" "${Hysteria2BrutalDownMbps:-0}")"
        xray_agent_hysteria2_prompt_port_hopping
    fi

    Hysteria2Port=443
}

xray_agent_hysteria2_finalmask_suffix() {
    local up_mbps="${Hysteria2BrutalUpMbps:-0}"
    local down_mbps="${Hysteria2BrutalDownMbps:-0}"
    local quic_params

    [[ "${up_mbps}" != 0 || "${down_mbps}" != 0 ]] || return 0
    quic_params="$(jq -nc --arg up "${up_mbps}" --arg down "${down_mbps}" '
        {quicParams: ({congestion:"brutal"}
          + (if $up != "0" then {brutalUp:($up + " mbps")} else {} end)
          + (if $down != "0" then {brutalDown:($down + " mbps")} else {} end))}
    ')" || return 1
    printf ',\n        "finalmask": %s' "${quic_params}"
}

xray_agent_render_hysteria2_inbound() {
    local clients_json="$1"
    local sniffing_json="$2"
    local XRAY_SOCKOPT_JSON="$3"
    xray_agent_load_protocol_profile "hysteria2" || return 1
    xray_agent_export_xray_network_template_vars
    export XRAY_HYSTERIA2_CLIENTS_JSON="${clients_json}"
    export XRAY_HYSTERIA2_MASQUERADE_URL_JSON
    export XRAY_HYSTERIA2_FINALMASK_SUFFIX
    export XRAY_SNIFFING_JSON="${sniffing_json}"
    local XRAY_TLS_CERTIFICATE_JSON
    XRAY_TLS_CERTIFICATE_JSON="$(xray_agent_tls_certificate_json)" || return 1
    export XRAY_TLS_ECH_SERVER_KEYS_JSON_ENTRY
    XRAY_HYSTERIA2_MASQUERADE_URL_JSON="$(xray_agent_json_string "${Hysteria2MasqueradeURL:-$(xray_agent_hysteria2_default_masquerade_url)}")"
    XRAY_HYSTERIA2_FINALMASK_SUFFIX="$(xray_agent_hysteria2_finalmask_suffix)" || return 1
    XRAY_TLS_ECH_SERVER_KEYS_JSON_ENTRY="$(xray_agent_tls_ech_server_keys_json_entry)"
    xray_agent_render_template "${XRAY_AGENT_TEMPLATE_DIR}/xray/inbounds/${XRAY_AGENT_PROTOCOL_INBOUND_TEMPLATE}" "${configPath}${XRAY_AGENT_PROTOCOL_CONFIG_FILE}"
}

xray_agent_hysteria2_render_from_current_users() {
    local domain="${domain:-}" TLSDomain="${TLSDomain:-}"
    if [[ -z "${UUID:-}" ]]; then
        xray_agent_prepare_uuid || return 1
    fi
    xray_agent_hysteria2_prepare_runtime || return 1
    xray_agent_render_install_profile_protocol hysteria2 false
}

xray_agent_hysteria2_enable_or_reconfigure() {
    readInstallType
    readInstallProtocolType
    readConfigHostPathUUID || return 1
    if [[ -z "${coreInstallType}" ]]; then
        echoContent red " ---> 未安装 Xray-core 套餐，请先安装 TLS 或 Reality 套餐"
        return 1
    fi
    xray_agent_hysteria2_change reconfigure || return 1
    readInstallType
    readInstallProtocolType
    readConfigHostPathUUID || return 1
    echoContent green " ---> Hysteria2 已启用，UDP/443"
}

xray_agent_hysteria2_uninstall() {
    local hysteria2_file
    hysteria2_file="$(xray_agent_hysteria2_inbound_file)"
    if [[ -f "${hysteria2_file}" ]]; then
        xray_agent_hysteria2_status_summary
        xray_agent_confirm_action "确认卸载 Hysteria2 协议入口？" "n" || return 0
        xray_agent_hysteria2_change uninstall || return 1
        echoContent green " ---> Hysteria2 已卸载"
    else
        echoContent yellow " ---> Hysteria2 未安装"
    fi
}

xray_agent_hysteria2_json_clear_udp_hop_file() {
    local hysteria2_file="$1"
    [[ -f "${hysteria2_file}" ]] || return 0
    xray_agent_json_update_file "${hysteria2_file}" '
      del(.inbounds[0].streamSettings.finalmask.quicParams.udpHop)
      | if ((.inbounds[0].streamSettings.finalmask.quicParams // {}) | length) == 0 then
          del(.inbounds[0].streamSettings.finalmask.quicParams)
        else . end
      | if ((.inbounds[0].streamSettings.finalmask // {}) | length) == 0 then
          del(.inbounds[0].streamSettings.finalmask)
        else . end
    '
}

xray_agent_hysteria2_save_hop_state() {
    local state_file="$1" ports="$2" interval="$3" temp_file
    if [[ -z "${ports}" ]]; then
        rm -f -- "${state_file}"
        return $?
    fi
    if ! xray_agent_hysteria2_port_spec_valid "${ports}" || ! xray_agent_hysteria2_hop_interval_valid "${interval}"; then
        echoContent red " ---> Hysteria2 跳跃端口或间隔无效" >&2
        return 1
    fi
    mkdir -p -- "${state_file%/*}" || return 1
    temp_file="$(mktemp "${state_file}.XXXXXX")" || return 1
    if ! jq -n --arg ports "${ports}" --argjson interval "${interval}" '{ports:$ports, interval:$interval}' >"${temp_file}" ||
        ! mv -fT -- "${temp_file}" "${state_file}"; then
        rm -f -- "${temp_file}"
        return 1
    fi
}

xray_agent_hysteria2_migrate_hop_state() (
    local inbound_file fields ports interval snapshot
    local Hysteria2HopPorts Hysteria2HopInterval Hysteria2Port
    xray_agent_hysteria2_load_hop_state || return 1
    inbound_file="$(xray_agent_hysteria2_inbound_file)"
    [[ -f "${inbound_file}" ]] || return 0
    if ! fields="$(jq -ers --arg current "${Hysteria2HopPorts}" '
        select(length == 1) | .[0].inbounds[0].streamSettings.finalmask.quicParams
        | if (has("udpHop") | not) then ""
          elif $current != "" then "discard"
          else .udpHop
            | if has("interval") then . else .interval = 30 end
            | select((.ports | type == "string") and (.interval | type == "number"))
            | [.ports,.interval] | @tsv
          end
    ' "${inbound_file}")"; then
        echoContent red " ---> 无法导入 Hysteria2 跳跃参数，请检查 ${inbound_file}" >&2
        return 1
    fi
    [[ -n "${fields}" ]] || return 0
    snapshot="$(mktemp -d)" || return 1
    if ! xray_agent_hysteria2_snapshot "${snapshot}"; then
        rm -rf -- "${snapshot}"
        return 1
    fi
    if [[ -z "${Hysteria2HopPorts}" ]]; then
        IFS=$'\t' read -r ports interval <<<"${fields}"
        if ! xray_agent_hysteria2_save_hop_state "$(xray_agent_hysteria2_hop_state_path)" "${ports}" "${interval}"; then
            rm -rf -- "${snapshot}"
            return 1
        fi
    fi
    if ! xray_agent_hysteria2_json_clear_udp_hop_file "${inbound_file}" ||
        { [[ "${1:-}" != staged ]] && ! xray_agent_xray_config_test; }; then
        xray_agent_hysteria2_rollback "${snapshot}"
        return 1
    fi
    rm -rf -- "${snapshot}"
)

xray_agent_hysteria2_snapshot() {
    local snapshot="$1" inbound_file state_file
    inbound_file="$(xray_agent_hysteria2_inbound_file)"
    state_file="$(xray_agent_hysteria2_hop_state_path)"
    [[ ! -e "${inbound_file}" ]] || cp -p -- "${inbound_file}" "${snapshot}/inbound" || return 1
    [[ ! -e "${state_file}" ]] || cp -p -- "${state_file}" "${snapshot}/state" || return 1
}

xray_agent_hysteria2_rollback() {
    local snapshot="$1" restart="${2:-false}"
    local inbound_file state_file new_ports="${Hysteria2HopPorts:-}" new_port="${Hysteria2Port:-443}" failed=false
    inbound_file="$(xray_agent_hysteria2_inbound_file)"
    state_file="$(xray_agent_hysteria2_hop_state_path)"
    if [[ -e "${snapshot}/inbound" ]]; then
        cp -p -- "${snapshot}/inbound" "${inbound_file}" || failed=true
    else
        rm -f -- "${inbound_file}" || failed=true
    fi
    if [[ -e "${snapshot}/state" ]]; then
        cp -p -- "${snapshot}/state" "${state_file}" || failed=true
    else
        rm -f -- "${state_file}" || failed=true
    fi
    xray_agent_hysteria2_load_hop_state || failed=true
    Hysteria2Port="$(xray_agent_inbound_port "${inbound_file}")"
    if [[ -f "${snapshot}/redirects" ]]; then
        xray_agent_hysteria2_remove_hop_redirects "${new_ports}" "${new_port}" || failed=true
        xray_agent_hysteria2_apply_hop_redirects "${Hysteria2HopPorts}" "${Hysteria2Port:-443}" || failed=true
        xray_agent_refresh_xray_service || failed=true
    fi
    if [[ "${restart}" == true ]]; then
        reloadCore || failed=true
    fi
    if [[ "${failed}" == true ]]; then
        echoContent red " ---> Hysteria2 回滚不完整，请检查 REDIRECT 和服务，原文件保留在 ${snapshot}" >&2
        return 1
    fi
    rm -rf -- "${snapshot}"
    echoContent red " ---> Hysteria2 操作失败，已还原原配置" >&2
}

xray_agent_hysteria2_change() {
    local action="$1" snapshot inbound_file old_ports old_port
    shift
    inbound_file="$(xray_agent_hysteria2_inbound_file)"
    xray_agent_hysteria2_load_hop_state || return 1
    old_ports="${Hysteria2HopPorts}"
    Hysteria2Port="$(xray_agent_inbound_port "${inbound_file}")"
    old_port="${Hysteria2Port:-443}"
    snapshot="$(mktemp -d)" || return 1
    if ! xray_agent_hysteria2_snapshot "${snapshot}"; then
        rm -rf -- "${snapshot}"
        return 1
    fi
    if ! xray_agent_hysteria2_stage_change "${action}" "$@"; then
        xray_agent_hysteria2_rollback "${snapshot}"
        return 1
    fi
    if ! touch "${snapshot}/redirects" ||
        ! xray_agent_hysteria2_replace_hop_redirects "${old_ports}" "${Hysteria2HopPorts}" "${old_port}" "${Hysteria2Port:-443}" ||
        ! xray_agent_refresh_xray_service; then
        xray_agent_hysteria2_rollback "${snapshot}"
        return 1
    fi
    if [[ "${action}" != install ]] && ! reloadCore; then
        xray_agent_hysteria2_rollback "${snapshot}" true
        return 1
    fi
    if [[ "${action}" == install && -v hysteria2_install_snapshot ]]; then
        hysteria2_install_snapshot="${snapshot}"
        return 0
    fi
    xray_agent_hysteria2_allow_hop_ports
    rm -rf -- "${snapshot}"
}

xray_agent_hysteria2_stage_change() {
    local action="$1" inbound_file state_file
    shift
    inbound_file="$(xray_agent_hysteria2_inbound_file)"
    state_file="$(xray_agent_hysteria2_hop_state_path)"
    case "${action}" in
        install)
            xray_agent_render_install_bundle_configs "$@" || return 1
            ;;
        reconfigure) xray_agent_hysteria2_render_from_current_users || return 1 ;;
        uninstall)
            rm -f -- "${inbound_file}" || return 1
            Hysteria2HopPorts=
            Hysteria2HopInterval=
            ;;
        enable|disable)
            [[ -f "${inbound_file}" ]] || return 1
            Hysteria2HopPorts="${1:-}"
            Hysteria2HopInterval="${2:-}"
            ;;
        *) return 1 ;;
    esac
    if [[ "${action}" != install ]]; then
        xray_agent_xray_config_test || return 1
    fi
    xray_agent_hysteria2_save_hop_state "${state_file}" "${Hysteria2HopPorts}" "${Hysteria2HopInterval:-30}"
}

xray_agent_hysteria2_apply_hop_config() {
    case "$1" in
        enable)
            [[ -n "${2:-}" ]] || return 1
            xray_agent_hysteria2_change enable "$2" "${3:-30}" || return 1
            ;;
        disable) xray_agent_hysteria2_change disable || return 1 ;;
        *) return 1 ;;
    esac
    readConfigHostPathUUID || return 1
    if [[ -n "${Hysteria2HopPorts}" ]]; then
        echoContent green " ---> Hysteria2 端口跳跃已启用: UDP/${Hysteria2HopPorts}，间隔 ${Hysteria2HopInterval} 秒；本机 REDIRECT 已验证"
    else
        echoContent green " ---> Hysteria2 端口跳跃已关闭，本机 REDIRECT 已清理"
    fi
}

xray_agent_hysteria2_manage_port_hopping() {
    local hysteria2_file
    hysteria2_file="$(xray_agent_hysteria2_inbound_file)"
    local selected_action default_ports selected_ports selected_interval

    readConfigHostPathUUID || return 1
    if [[ ! -f "${hysteria2_file}" ]]; then
        echoContent yellow " ---> Hysteria2 未安装，请先启用 Hysteria2"
        return 0
    fi
    xray_agent_hysteria2_status_summary
    echoContent red "=============================================================="
    echoContent yellow "1.开启或修改端口跳跃"
    echoContent yellow "2.关闭端口跳跃"
    echoContent yellow "3.检查/修复端口跳跃 REDIRECT"
    echoContent red "=============================================================="
    read -r -p "请选择[回车=1]:" selected_action
    selected_action="${selected_action:-1}"

    case "${selected_action}" in
        1)
            echoContent yellow " ---> 端口跳跃会改变 Hysteria2 分享链接和订阅里的 UDP 端口。"
            echoContent yellow " ---> Xray 仍只监听 UDP/443；脚本会把跳跃端口 REDIRECT 到该监听端口。"
            echoContent yellow " ---> 云安全组必须放行这些 UDP 端口；脚本不会自动修改云厂商防火墙。"
            default_ports="${Hysteria2HopPorts:-20000-50000}"
            selected_ports="$(xray_agent_hysteria2_prompt_hop_ports "${default_ports}")"
            selected_interval="$(xray_agent_hysteria2_prompt_hop_interval "${Hysteria2HopInterval:-30}")"
            xray_agent_prompt_yes_no "确认启用/修改为 UDP/${selected_ports}，间隔 ${selected_interval} 秒？" "y" || {
                echoContent yellow " ---> 已取消 Hysteria2 端口跳跃修改"
                return 0
            }
            xray_agent_hysteria2_apply_hop_config enable "${selected_ports}" "${selected_interval}"
            ;;
        2)
            if [[ -z "${Hysteria2HopPorts:-}" ]]; then
                echoContent yellow " ---> 当前未启用端口跳跃"
                return 0
            fi
            xray_agent_prompt_yes_no "确认关闭 Hysteria2 端口跳跃并恢复只使用 UDP/443？" "y" || {
                echoContent yellow " ---> 已取消关闭 Hysteria2 端口跳跃"
                return 0
            }
            xray_agent_hysteria2_apply_hop_config disable
            ;;
        3)
            xray_agent_hysteria2_repair_hop_redirects
            ;;
        *)
            echoContent red " ---> 选择错误"
            return 1
            ;;
    esac
}

xray_agent_hysteria2_client_count() {
    local hysteria2_file
    hysteria2_file="$(xray_agent_hysteria2_inbound_file)"
    [[ -f "${hysteria2_file}" ]] || {
        printf '0\n'
        return 0
    }
    jq -r '[.inbounds[0].settings.clients[]?] | length' "${hysteria2_file}" 2>/dev/null | tr -d '\r'
}

xray_agent_hysteria2_status_summary() {
    local hysteria2_file
    hysteria2_file="$(xray_agent_hysteria2_inbound_file)"
    echoContent skyBlue "-------------------------Hysteria2状态-----------------------------"
    if [[ ! -f "${hysteria2_file}" ]]; then
        echoContent yellow "状态: 未安装"
        echoContent yellow "默认端口: UDP/443，与 TCP/443 不冲突"
        return 0
    fi
    echoContent yellow "状态: 已安装"
    echoContent yellow "监听: UDP/${Hysteria2Port:-443}"
    if [[ -n "${Hysteria2HopPorts:-}" ]] && xray_agent_hysteria2_port_spec_valid "${Hysteria2HopPorts}"; then
        echoContent yellow "端口跳跃: 已启用 UDP/${Hysteria2HopPorts}  间隔=${Hysteria2HopInterval:-30}秒"
        echoContent yellow "端口跳跃 REDIRECT: $(xray_agent_hysteria2_hop_redirect_status "${Hysteria2HopPorts}" "${Hysteria2Port:-443}")"
    elif [[ -n "${Hysteria2HopPorts:-}" ]]; then
        echoContent yellow "端口跳跃: 配置无效 UDP/${Hysteria2HopPorts}"
        echoContent yellow "端口跳跃 REDIRECT: 范围无效"
    else
        echoContent yellow "端口跳跃: 未启用"
    fi
    echoContent yellow "证书域名: ${Hysteria2Domain:-未检测}"
    echoContent yellow "回落 URL: ${Hysteria2MasqueradeURL:-未检测}"
    echoContent yellow "Brutal上行: ${Hysteria2BrutalUpMbps:-0} Mbps"
    echoContent yellow "Brutal下行: ${Hysteria2BrutalDownMbps:-0} Mbps"
    echoContent yellow "账号数量: $(xray_agent_hysteria2_client_count)"
    echoContent yellow "UDP/443占用: $(xray_agent_port_owner UDP 443)"
}

xray_agent_hysteria2_show_accounts() {
    local hysteria2_file
    hysteria2_file="$(xray_agent_hysteria2_inbound_file)"
    readConfigHostPathUUID
    if [[ ! -f "${hysteria2_file}" ]]; then
        echoContent yellow " ---> Hysteria2 未安装"
        return 0
    fi
    jq -r '.inbounds[0].settings.clients[]?.auth' "${hysteria2_file}" | tr -d '\r' | while read -r auth; do
        [[ -n "${auth}" ]] || continue
        xray_agent_blank
        echoContent skyBlue " ---> 账号:${auth}"
        defaultBase64Code hysteria2 "${auth}"
    done
}

xray_agent_hysteria2_manage_menu() {
    local hysteria2_status hysteria2_action_label hysteria2_action_description
    readInstallType
    readInstallProtocolType
    readConfigHostPathUUID
    if xray_agent_hysteria2_installed; then
        hysteria2_action_label="重配 Hysteria2"
        hysteria2_action_description="重配会重写 Hysteria2 协议入口，账号将复用当前 UUID/auth 列表。"
    else
        hysteria2_action_label="启用 Hysteria2"
        hysteria2_action_description="启用会写入 Hysteria2 协议入口，账号将复用当前 UUID/auth 列表。"
    fi
    xray_agent_tool_status_header "Hysteria2管理"
    xray_agent_hysteria2_status_summary
    echoContent red "=============================================================="
    echoContent yellow "1.查看 Hysteria2 账号"
    echoContent yellow "2.${hysteria2_action_label}"
    echoContent yellow "3.管理 Hysteria2 端口跳跃"
    echoContent yellow "4.卸载 Hysteria2"
    echoContent yellow "5.检查/修复 Hysteria2 端口跳跃 REDIRECT"
    echoContent red "=============================================================="
    read -r -p "请输入:" hysteria2_status
    case "${hysteria2_status}" in
        1) xray_agent_hysteria2_show_accounts ;;
        2)
            echoContent yellow "${hysteria2_action_description}"
            xray_agent_confirm_action "确认继续？" "y" && xray_agent_hysteria2_enable_or_reconfigure
            ;;
        3) xray_agent_hysteria2_manage_port_hopping ;;
        4) xray_agent_hysteria2_uninstall ;;
        5) xray_agent_hysteria2_repair_hop_redirects ;;
    esac
}
