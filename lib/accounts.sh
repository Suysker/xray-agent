#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_validate_account_set() (
    shopt -s dotglob
    xray_agent_xhttp_installed && ! xray_agent_has_retired_inbounds &&
        xray_agent_validate_inbound_source || return 1
    jq -ne --arg hy "$(xray_agent_hysteria2_inbound_file)" '
        [inputs | input_filename as $file | .inbounds[]? |
            (if $file == $hy then "hysteria"
             elif $file | endswith("_inbounds.json") then "vless"
             else "dokodemo-door" end) as $expected
            | if .protocol == $expected then .tag else error("入站协议与文件不符: " + $file) end]
        | all(type=="string" and length>0) and (unique|length)==length
    ' "${configPath}"*.json >/dev/null || return 1
    jq -e --arg pattern "${XRAY_AGENT_UUID_PATTERN}" '
        .inbounds[0].settings.clients | map(.id)
        | all(test($pattern) and length==36) and (unique_by(ascii_downcase)|length)==length
    ' "$(xray_agent_xhttp_inbound_file)" >/dev/null
)

xray_agent_stage_accounts() (
    local XRAY_AGENT_XRAY_CONF_DIR="$1" configPath="$1/"
    local action="$2" ids="$3" profile file clients flow
    flow="$(xray_agent_xhttp_vision_flow_for_share)" || return 1
    for profile in vless_tcp_tls vless_reality_tcp vless_xhttp hysteria2; do
        xray_agent_load_protocol_profile "${profile}" || return 1
        file="${configPath}${XRAY_AGENT_PROTOCOL_CONFIG_FILE}"
        [[ -f "${file}" ]] || continue
        if [[ "${action}" == add ]]; then
            clients="$(xray_agent_generate_clients_json "${XRAY_AGENT_PROTOCOL_CLIENT_KIND}" "${ids}" "${flow}")" || return 1
            xray_agent_json_update_file "${file}" '.inbounds[0].settings.clients += $clients' \
                --argjson clients "${clients}" || return 1
        else
            xray_agent_json_update_file "${file}" '
                .inbounds[0] |= (.protocol as $protocol | .settings.clients |=
                    map(select((if $protocol=="hysteria" then .auth else .id end) != $id)))
            ' --arg id "${ids}" || return 1
        fi
    done
    xray_agent_validate_account_set
)

xray_agent_require_account_set() {
    if ! xray_agent_validate_account_set; then
        echoContent red " ---> 入站布局或账号不一致，请先恢复有效配置" >&2
        return 1
    fi
}

xray_agent_account_source() {
    xray_agent_lock_inbound_config || return 1
    xray_agent_require_account_set
}

xray_agent_account_ids() (
    set -o pipefail
    jq -er '.inbounds[0].settings.clients[].id' "$(xray_agent_xhttp_inbound_file)" | sort
)

addUser() (
    local count uuid= ids= existing
    xray_agent_account_source || return 1
    read -r -p "请输入要添加的用户数量:" count || return 1
    if ! xray_agent_positive_integer "${count}"; then
        echoContent red " ---> 用户数量必须是大于 0 的整数"
        return 1
    fi
    if [[ "${count}" == 1 ]]; then
        existing="$(xray_agent_inbound_clients_csv "$(xray_agent_xhttp_inbound_file)")" || return 1
        while true; do
            IFS= read -r -p "请输入合法的UUID，[回车]随机UUID:" uuid || return 1
            [[ -n "${uuid}" ]] || break
            if xray_agent_validate_uuid "${uuid}" && [[ ",${existing,,}," != *",${uuid,,},"* ]]; then
                ids="${uuid}"
                break
            fi
            echoContent red " ---> UUID格式不合法或已存在，请重新输入"
        done
    fi
    if [[ -z "${ids}" ]]; then
        local remaining
        for ((remaining=count; remaining>0; remaining--)); do
            uuid="$("${ctlPath}" uuid)" && xray_agent_validate_uuid "${uuid}" || return 1
            ids+="${ids:+,}${uuid}"
        done
        [[ "${count}" != 1 ]] || echoContent yellow "uuid：${uuid}"
    fi
    xray_agent_apply_inbound_change accounts add "${ids}"
)

removeUser() (
    local users index selected
    local -a accounts
    xray_agent_account_source || return 1
    users="$(xray_agent_account_ids)" || return 1
    mapfile -t accounts <<<"${users}"
    if (( ${#accounts[@]} <= 1 )); then
        echoContent yellow " ---> 至少保留一个账号，请先添加新用户"
        return 1
    fi
    printf '%s\n' "${users}" | awk '{print NR ":" $0}'
    read -r -p "请选择要删除的用户编号[仅支持单个删除]:" index || return 1
    if ! xray_agent_positive_integer "${index}" || (( index > ${#accounts[@]} )); then
        echoContent red " ---> 选择错误"
        return 1
    fi
    selected="${accounts[index-1]}"
    xray_agent_account_removal_impact "${selected}"
    if ! xray_agent_confirm_danger "确认删除该用户？"; then
        echoContent yellow " ---> 已取消"
        return 0
    fi
    xray_agent_apply_inbound_change accounts remove "${selected}"
)

manageUser() {
    manageAccount "$@"
}

xray_agent_account_count_for_file() {
    local target_file="$1"
    [[ -f "${target_file}" ]] || {
        printf '未安装\n'
        return 0
    }
    jq -r '[.inbounds[0].settings.clients[]?] | length' "${target_file}" 2>/dev/null | tr -d '\r'
}

xray_agent_account_protocol_matrix() {
    echoContent skyBlue "-------------------------账号数量-----------------------------"
    echoContent yellow "VLESS TCP TLS: $(xray_agent_account_count_for_file "$(xray_agent_tls_inbound_file)")"
    echoContent yellow "VLESS TCP Reality: $(xray_agent_account_count_for_file "$(xray_agent_reality_inbound_file)")"
    echoContent yellow "VLESS XHTTP: $(xray_agent_account_count_for_file "$(xray_agent_xhttp_inbound_file)")"
    echoContent yellow "Hysteria2: $(xray_agent_account_count_for_file "$(xray_agent_hysteria2_inbound_file)")"
}

xray_agent_account_user_exists_in_file() {
    local target_file="$1"
    local user_id="$2"
    [[ -f "${target_file}" ]] || return 1
    jq -e --arg uid "${user_id}" 'any(.inbounds[0].settings.clients[]?; (.id? == $uid) or (.auth? == $uid))' "${target_file}" >/dev/null 2>&1
}

xray_agent_account_removal_impact() {
    local user_id="$1"
    local affected=()
    xray_agent_account_user_exists_in_file "$(xray_agent_tls_inbound_file)" "${user_id}" && affected+=("VLESS TCP TLS")
    xray_agent_account_user_exists_in_file "$(xray_agent_reality_inbound_file)" "${user_id}" && affected+=("VLESS TCP Reality")
    xray_agent_account_user_exists_in_file "$(xray_agent_xhttp_inbound_file)" "${user_id}" && affected+=("VLESS XHTTP")
    xray_agent_account_user_exists_in_file "$(xray_agent_hysteria2_inbound_file)" "${user_id}" && affected+=("Hysteria2")
    echoContent yellow "将删除用户: ${user_id}"
    if [[ "${#affected[@]}" -gt 0 ]]; then
        echoContent yellow "影响协议: $(xray_agent_join_by ', ' "${affected[@]}")"
    else
        echoContent yellow "影响协议: 未检测到"
    fi
}

xray_agent_accounts_include_reality_share() {
    [[ "${currentInstallProtocolType:-}" == *7* ||
        ( "${currentInstallProtocolType:-}" == *8* && "${coreInstallType:-}" == [23] ) ]]
}

xray_agent_prepare_reality_share_address() {
    xray_agent_accounts_include_reality_share || return 0
    [[ -n "${selectedRealityPublicIP:-}" ]] && return 0
    selectedRealityPublicIP="$(xray_agent_select_public_ip_for_reality)" || return 1
}

xray_agent_prepare_account_export() {
    readInstallType
    if [[ -z "$coreInstallType" ]]; then
        echoContent red " ---> 未安装，请先安装 TLS 或 Reality 套餐" >&2
        return 1
    fi
    xray_agent_require_account_set || return 1
    readInstallProtocolType
    readConfigHostPathUUID
}

showAccounts() {
    local users id
    xray_agent_prepare_account_export || return 1
    users="$(xray_agent_account_ids)" || return 1
    xray_agent_blank
    echoContent skyBlue "进度 $1/${totalProgress} : 账号"
    xray_agent_prepare_reality_share_address || return 1
    local flag title type
    for flag in 0 7 8 9; do
        [[ "$currentInstallProtocolType" == *"$flag"* ]] || continue
        case "$flag" in
            0) title="VLESS TCP TLS"; type=vlesstcp ;;
            7) title="VLESS TCP Reality"; type=vlesstcpreality ;;
            8) title="VLESS XHTTP"; type=vlessxhttp ;;
            9) title="Hysteria2"; type=hysteria2 ;;
        esac
        echoContent skyBlue "===================== $title ======================"
        while IFS= read -r id; do
            xray_agent_blank
            echoContent skyBlue " ---> 账号:$id"
            defaultBase64Code "$type" "$id" || return 1
        done <<<"$users"
    done
}

manageAccount() {
    if [[ -z "${coreInstallType}" ]]; then
        echoContent red " ---> 未安装，请使用脚本安装"
        menu
        exit 0
    fi
    xray_agent_tool_status_header "账号管理"
    xray_agent_account_protocol_matrix
    xray_agent_blank
    echoContent red "=============================================================="
    echoContent yellow "1.查看账号"
    echoContent yellow "2.添加用户"
    echoContent yellow "3.删除用户"
    echoContent red "=============================================================="
    read -r -p "请输入:" manageAccountStatus
    case "${manageAccountStatus}" in
        1)
            showAccounts 1
            ;;
        2)
            echoContent yellow "添加用户会同步写入所有已安装协议，包括 Hysteria2 auth。"
            if xray_agent_confirm_action "确认继续？" "y"; then
                addUser
            fi
            ;;
        3)
            removeUser
            ;;
    esac
}

xray_agent_render_share_template_text() {
    local template_name="$1"
    local template_path="${XRAY_AGENT_PROJECT_ROOT}/templates/share/${template_name}"
    xray_agent_render_template_stdout "${template_path}"
}

xray_agent_reality_share_params() {
    local public_key sid spider_x pqv
    public_key="$(xray_agent_reality_public_key_value || true)"
    [[ -n "${public_key}" ]] || return 1
    pqv="$(xray_agent_reality_mldsa65_verify_value)" || return 1
    spider_x="${RealitySpiderX:-/}"
    printf '&pbk=%s' "$(xray_agent_urlencode "${public_key}")"
    if [[ -n "${pqv}" ]]; then
        printf '&pqv=%s' "$(xray_agent_urlencode "${pqv}")"
    fi
    if [[ -n "${RealityShortID}" ]]; then
        sid="${RealityShortID//\"/}"
        sid="${sid%%,*}"
        printf '&sid=%s' "$(xray_agent_urlencode "${sid}")"
    fi
    printf '&spx=%s' "$(xray_agent_urlencode "${spider_x}")"
}

xray_agent_share_encryption_for_profile() {
    local profile_name="$1"
    case "${profile_name}" in
        vless_xhttp)
            if [[ -z "${VLESSEncryption:-}" && -n "${VLESSDecryption:-}" && "${VLESSDecryption}" != "none" ]]; then
                VLESSEncryption="$(xray_agent_vless_encryption_from_decryption "${VLESSDecryption}" || true)"
            fi
            printf '%s\n' "${VLESSEncryption:-none}"
            ;;
        *)
            printf 'none\n'
            ;;
    esac
}

xray_agent_tls_share_params() {
    local sni="$1"
    local ech_config_list cert_hash params=""
    ech_config_list="$(xray_agent_tls_ech_config_list_value || true)"
    if [[ -n "${ech_config_list}" ]]; then
        params="${params}&ech=$(xray_agent_urlencode "${ech_config_list}")"
    fi
    local name="${TLSDomain:-${domain:-}}"
    if xray_agent_acme_method "$name" >/dev/null &&
        xray_agent_cert_trusted "${XRAY_AGENT_TLS_DIR}/${name}.crt" "${sni}"; then
        printf '%s\n' "${params}"
        return 0
    fi
    if [[ -f "${XRAY_AGENT_TLS_DIR}/${name}.crt" ]]; then
        cert_hash="$(xray_agent_tls_leaf_sha256 "${name}")" || return 1
        params="${params}&pcs=$(xray_agent_urlencode "${cert_hash}")"
        params="${params}&vcn=$(xray_agent_urlencode "${sni}")"
    fi
    printf '%s\n' "${params}"
}

xray_agent_vless_profile_share_uri() {
    local profile_name="$1"
    local id="$2"
    local variant="${3:-}"
    xray_agent_load_protocol_profile "${profile_name}" || return 1

    local address port sni share_path security mode
    local encryption tls_params flow_value
    address="$(xray_agent_protocol_address_value "${variant}")" || return 1
    [[ -n "${address}" ]] || return 1
    port="$(xray_agent_protocol_port_value "${variant}")"
    sni="$(xray_agent_protocol_sni_value "${variant}")"
    share_path="$(xray_agent_protocol_path_value)"
    security="$(xray_agent_protocol_variant "${variant}")"
    mode="${XHTTPMode:-${XRAY_AGENT_PROTOCOL_MODE}}"
    if [[ "${security}" == tls && "${XRAY_AGENT_PROTOCOL_TRANSPORT}" == xhttp ]]; then
        mode="$(xray_agent_xhttp_tls_client_mode)" || return 1
    fi
    encryption="$(xray_agent_share_encryption_for_profile "${profile_name}")"

    local XRAY_SHARE_UUID
    local XRAY_SHARE_ADDRESS
    local XRAY_SHARE_PORT
    local XRAY_SHARE_SNI
    local XRAY_SHARE_ALPN
    local XRAY_SHARE_ALPN_PARAM=""
    local XRAY_SHARE_FP
    local XRAY_SHARE_HOST
    local XRAY_SHARE_PATH
    local XRAY_SHARE_MODE
    local XRAY_SHARE_SECURITY
    local XRAY_SHARE_REALITY_PARAMS=""
    local XRAY_SHARE_TLS_PARAMS=""
    local XRAY_SHARE_ENCRYPTION
    local XRAY_SHARE_FLOW_PARAM=""
    local XRAY_SHARE_NAME

    XRAY_SHARE_UUID="$(xray_agent_urlencode "${id}")"
    XRAY_SHARE_ADDRESS="$(xray_agent_uri_authority_host "${address}")"
    XRAY_SHARE_PORT="${port}"
    XRAY_SHARE_SNI="$(xray_agent_urlencode "${sni}")"
    XRAY_SHARE_ALPN="$(xray_agent_urlencode "${XRAY_AGENT_PROTOCOL_ALPN}")"
    XRAY_SHARE_FP="$(xray_agent_urlencode "${XRAY_AGENT_PROTOCOL_FP:-chrome}")"
    XRAY_SHARE_HOST="$(xray_agent_urlencode "${sni}")"
    XRAY_SHARE_PATH="$(xray_agent_urlencode "${share_path}")"
    XRAY_SHARE_MODE="$(xray_agent_urlencode "${mode}")"
    XRAY_SHARE_SECURITY="$(xray_agent_urlencode "${security}")"
    XRAY_SHARE_ENCRYPTION="$(xray_agent_urlencode "${encryption}")"
    XRAY_SHARE_NAME="$(xray_agent_urlencode "${id}")"

    if [[ "${profile_name}" == "vless_xhttp" ]]; then
        flow_value="$(xray_agent_xhttp_vision_flow_for_share)" || return 1
        if [[ -n "${flow_value}" ]]; then
            XRAY_SHARE_FLOW_PARAM="&flow=$(xray_agent_urlencode "${flow_value}")"
        fi
    fi

    if [[ "${security}" == tls && "${XRAY_AGENT_PROTOCOL_TRANSPORT}" == xhttp && -n "${XRAY_AGENT_PROTOCOL_ALPN}" ]]; then
        XRAY_SHARE_ALPN_PARAM="&alpn=${XRAY_SHARE_ALPN}"
    fi
    if [[ "${security}" == "reality" ]]; then
        XRAY_SHARE_REALITY_PARAMS="${4:-$(xray_agent_reality_share_params)}" || return 1
    elif [[ "${security}" == "tls" ]]; then
        tls_params="$(xray_agent_tls_share_params "${sni}")" || return 1
        XRAY_SHARE_TLS_PARAMS="${tls_params}"
    fi

    xray_agent_render_share_template_text "${XRAY_AGENT_PROTOCOL_SHARE_TEMPLATE}"
}

xray_agent_print_vless_profile_share() {
    local profile_name="$1"
    local id="$2"
    local variant="${3:-}"
    local rendered
    if ! rendered="$(xray_agent_vless_profile_share_uri "${profile_name}" "${id}" "${variant}")"; then
        echoContent red " ---> 分享链接生成失败，请检查 Reality key 或协议配置"
        return 1
    fi
    echoContent green "${rendered}"
    xray_agent_blank
}

xray_agent_build_vless_uri() {
    xray_agent_vless_profile_share_uri "$@"
}

defaultBase64Code() {
    local type="$1"
    local id="$2"
    case "${type}" in
        vlesstcp)
            echoContent yellow " ---> 通用格式 (VLESS+TCP+TLS)"
            xray_agent_print_vless_profile_share "vless_tcp_tls" "${id}"
            echoContent yellow " ---> 手动填写信息 (VLESS+TCP+TLS)"
            echoContent green "协议类型: VLESS，地址: ${domain}，端口: $(xray_agent_share_port_for_profile vless_tcp_tls)，用户ID: ${id}，安全: tls，传输方式: tcp，flow: xtls-rprx-vision，账户名: ${id}"
            ;;
        vlesstcpreality)
            echoContent yellow " ---> 通用格式 (VLESS+TCP+Reality)"
            if xray_agent_print_vless_profile_share "vless_reality_tcp" "${id}"; then
                local reality_address verify
                verify="$(xray_agent_reality_mldsa65_verify_value)" || return 1
                reality_address="$(xray_agent_select_public_ip_for_reality)" || return 1
                echoContent yellow " ---> 手动填写信息 (VLESS+TCP+Reality)"
                echoContent green "协议类型: VLESS Reality，地址: ${reality_address}，publicKey: ${RealityPublicKey}，pqv: ${verify:-无}，serverNames/SNI: ${RealityServerNames}，端口: $(xray_agent_share_port_for_profile vless_reality_tcp)，用户ID: ${id}，传输方式: tcp，账户名: ${id}"
            fi
            ;;
        vlessxhttp)
            if [[ "${coreInstallType}" == "1" || "${coreInstallType}" == "3" ]]; then
                echoContent yellow " ---> 通用格式 (VLESS+XHTTP+TLS)"
                xray_agent_print_vless_profile_share "vless_xhttp" "${id}" "tls"
                echoContent yellow " ---> 手动填写信息 (VLESS+XHTTP+TLS)"
                echoContent green "协议类型: VLESS，地址: ${domain}，端口: $(xray_agent_share_port_for_profile vless_xhttp tls)，用户ID: ${id}，安全: tls，传输方式: XHTTP，encryption: $(xray_agent_share_encryption_for_profile vless_xhttp)，账户名: ${id}"
            fi
            if [[ "${coreInstallType}" == "2" || "${coreInstallType}" == "3" ]]; then
                echoContent yellow " ---> 通用格式 (VLESS+XHTTP+Reality)"
                if xray_agent_print_vless_profile_share "vless_xhttp" "${id}" "reality"; then
                    local reality_address
                    reality_address="$(xray_agent_select_public_ip_for_reality)" || return 1
                    echoContent yellow " ---> 手动填写信息 (VLESS+XHTTP+Reality)"
                    echoContent green "协议类型: VLESS XHTTP，地址: ${reality_address}，publicKey: ${RealityPublicKey}，serverNames/SNI: ${RealityServerNames}，端口: $(xray_agent_share_port_for_profile vless_xhttp reality)，用户ID: ${id}，传输方式: XHTTP，client-fingerprint: chrome，encryption: $(xray_agent_share_encryption_for_profile vless_xhttp)，账户名: ${id}"
                fi
            fi
            ;;
        hysteria2)
            echoContent yellow " ---> 通用格式 (Hysteria2)"
            echoContent green "$(xray_agent_build_hysteria2_uri "${id}")"
            echoContent yellow " ---> 手动填写信息 (Hysteria2)"
            echoContent green "协议类型: Hysteria2，地址: ${Hysteria2Domain:-${domain}}，端口: $(xray_agent_hysteria2_display_ports)，SNI: ${Hysteria2Domain:-${domain}}，auth: ${id}，账户名: ${id}"
            ;;
    esac
}

xray_agent_share_port_for_profile() {
    local profile_name="$1"
    local variant="${2:-}"
    xray_agent_load_protocol_profile "${profile_name}" || return 1
    xray_agent_protocol_port_value "${variant}"
}

xray_agent_build_hysteria2_uri() {
    local auth="$1"
    local domain="${Hysteria2Domain:-${domain}}"
    xray_agent_load_protocol_profile "hysteria2" || return 1
    local address port sni XRAY_SHARE_AUTH XRAY_SHARE_ADDRESS XRAY_SHARE_PORT XRAY_SHARE_SNI XRAY_SHARE_MPORT_PARAM XRAY_SHARE_NAME
    address="$(xray_agent_protocol_address_value "tls")"
    port="$(xray_agent_protocol_port_value "tls")"
    sni="$(xray_agent_protocol_sni_value "tls")"
    XRAY_SHARE_AUTH="$(xray_agent_urlencode "${auth}")"
    XRAY_SHARE_ADDRESS="$(xray_agent_uri_authority_host "${address}")"
    XRAY_SHARE_PORT="${port}"
    XRAY_SHARE_SNI="$(xray_agent_urlencode "${sni}")"
    XRAY_SHARE_MPORT_PARAM="$(xray_agent_hysteria2_share_mport_param)"
    XRAY_SHARE_NAME="$(xray_agent_urlencode "${auth}")"
    xray_agent_render_share_template_text "${XRAY_AGENT_PROTOCOL_SHARE_TEMPLATE}"
}
