#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

XRAY_AGENT_SUBSCRIPTION_CUSTOM_RULES="${XRAY_AGENT_SUBSCRIPTION_CUSTOM_RULES:-}"
XRAY_AGENT_SUBSCRIPTION_REALITY_ADDRESS="${XRAY_AGENT_SUBSCRIPTION_REALITY_ADDRESS:-}"

xray_agent_subscription_profile_dir() {
    printf '%s/subscription\n' "${XRAY_AGENT_PROFILE_DIR:-${XRAY_AGENT_PROJECT_ROOT}/profiles}"
}

xray_agent_subscription_rules_file() {
    printf '%s/rules.json\n' "$(xray_agent_subscription_profile_dir)"
}

xray_agent_subscription_custom_rules_file() {
    printf '%s/state/custom_rules.json\n' "${XRAY_AGENT_ETC_DIR}"
}

xray_agent_subscription_users() {
    xray_agent_require_account_set || return 1
    xray_agent_account_ids
}

xray_agent_subscription_select_users() {
    local users=()
    local selected_user selected_index color
    mapfile -t users < <(xray_agent_account_ids)

    if [[ "${#users[@]}" -eq 0 ]]; then
        echoContent red " ---> 未检测到可订阅用户" >&2
        return 1
    fi

    echoContent skyBlue "-------------------------选择用户-----------------------------" >&2
    echoContent yellow "0.全部用户" >&2
    color="$(xray_agent_color_code yellow)"
    for selected_index in "${!users[@]}"; do
        printf '\033[%sm%s.%s\033[0m\n' "${color}" "$((selected_index + 1))" "${users[$selected_index]}" >&2
    done
    read -r -p "请选择[回车=全部]:" selected_user
    selected_user="${selected_user:-0}"

    if [[ "${selected_user}" == "0" ]]; then
        printf '%s\n' "${users[@]}"
        return 0
    fi
    if [[ "${selected_user}" =~ ^[0-9]+$ ]] && ((selected_user >= 1 && selected_user <= ${#users[@]})); then
        printf '%s\n' "${users[$((selected_user - 1))]}"
        return 0
    fi

    echoContent red " ---> 选择错误" >&2
    return 1
}

xray_agent_subscription_base64() {
    if base64 --help 2>&1 | grep -q -- "-w"; then
        base64 -w 0
    else
        base64 | tr -d '\r\n'
    fi
}

xray_agent_subscription_uri_list_for_user() {
    local user_id="$1"
    if [[ "$currentInstallProtocolType" == *0* ]]; then
        xray_agent_build_vless_uri "vless_tcp_tls" "${user_id}" || return 1
    fi
    if [[ "$currentInstallProtocolType" == *7* ]]; then
        xray_agent_build_vless_uri "vless_reality_tcp" "${user_id}" reality "${2:-}" || return 1
    fi
    if [[ "$currentInstallProtocolType" == *8* ]]; then
        if [[ "${coreInstallType}" == "1" || "${coreInstallType}" == "3" ]]; then
            xray_agent_build_vless_uri "vless_xhttp" "${user_id}" "tls" || return 1
        fi
        if [[ "${coreInstallType}" == "2" || "${coreInstallType}" == "3" ]]; then
            xray_agent_build_vless_uri "vless_xhttp" "${user_id}" reality "${2:-}" || return 1
        fi
    fi
    if [[ "$currentInstallProtocolType" == *9* ]]; then
        xray_agent_build_hysteria2_uri "${user_id}" || return 1
    fi
}

xray_agent_subscription_build_uri_list() {
    local user_id content subscription_reality_params=
    local selectedRealityPublicIP="${XRAY_AGENT_SUBSCRIPTION_REALITY_ADDRESS:-${selectedRealityPublicIP:-}}"
    if xray_agent_accounts_include_reality_share; then
        xray_agent_prepare_reality_share_address || return 1
        subscription_reality_params="$(xray_agent_reality_share_params)" || return 1
    fi
    if [[ "$#" -eq 0 ]]; then
        mapfile -t XRAY_AGENT_SUBSCRIPTION_ALL_USERS < <(xray_agent_subscription_users)
        set -- "${XRAY_AGENT_SUBSCRIPTION_ALL_USERS[@]}"
    fi
    (( $# > 0 )) || return 1
    for user_id in "$@"; do
        content="$(xray_agent_subscription_uri_list_for_user "$user_id" "$subscription_reality_params")" || return 1
        [[ -z "$content" ]] || printf '%s\n' "$content"
    done
}

xray_agent_subscription_print_universal() {
    local users=()
    local uri_content
    xray_agent_prepare_account_export || return 1
    mapfile -t users < <(xray_agent_subscription_select_users)
    [[ "${#users[@]}" -gt 0 ]] || return 1

    uri_content="$(xray_agent_subscription_build_uri_list "${users[@]}")" || return 1
    if [[ -z "${uri_content}" ]]; then
        echoContent red " ---> 未生成可用订阅内容"
        return 1
    fi

    xray_agent_blank
    echoContent skyBlue "-------------------------通用订阅 URI-------------------------"
    printf '%s\n' "${uri_content}"
    xray_agent_blank
    echoContent skyBlue "-------------------------Base64订阅---------------------------"
    printf '%s\n' "${uri_content}" | xray_agent_subscription_base64
    xray_agent_blank
}

xray_agent_subscription_validate_rules_file() {
    local source_file="$1"
    if [[ ! -f "${source_file}" || -L "${source_file}" ]] || ! jq -se '
        length == 1 and (.[0].rules |
            type == "array" and
            all(.[];
                (.id | type == "number" and . > 0 and floor == .) and
                (.name | test("^[A-Za-z0-9_-]+$")) and
                (.behavior | IN("domain", "ipcidr", "classical")) and
                (.format | IN("yaml", "text", "mrs")) and
                (.url | test("^https?://[^|[:space:]]+$")) and
                (.label == null or (.label | type == "string" and (test("[|\\r\\n]") | not))) and
                (.target == null or (.target | IN("PROXY", "DIRECT", "REJECT")))
            ) and (unique_by(.id) | length) == length
        )
    ' "${source_file}" >/dev/null; then
        printf '订阅规则文件不可用，请检查或从备份恢复：%s\n' "${source_file}" >&2
        return 1
    fi
}

xray_agent_subscription_rule_presets() {
    local rules_file custom_rules_file
    rules_file="$(xray_agent_subscription_rules_file)"
    custom_rules_file="$(xray_agent_subscription_custom_rules_file)"

    local sources=("${rules_file}")
    xray_agent_subscription_validate_rules_file "${rules_file}" || return 1
    if [[ -e "${custom_rules_file}" || -L "${custom_rules_file}" ]]; then
        xray_agent_subscription_validate_rules_file "${custom_rules_file}" || return 1
        sources+=("${custom_rules_file}")
    fi
    jq -r '.rules[] | [.id, (.label // ""), .name, .behavior, .format, .url, (.target // "PROXY")] | join("|")' \
        "${sources[@]}" || return 1
    if [[ -n "${XRAY_AGENT_SUBSCRIPTION_CUSTOM_RULES}" ]]; then
        printf '%s\n' "${XRAY_AGENT_SUBSCRIPTION_CUSTOM_RULES}" | sed '/^$/d'
    fi
}

xray_agent_subscription_default_rule_ids() {
    jq -er '.default_ids | map(tostring) | join(",") | select(length > 0)' "$(xray_agent_subscription_rules_file)"
}

xray_agent_subscription_default_rule_lines() {
    local default_ids presets
    presets="$(xray_agent_subscription_rule_presets)" || return 1
    default_ids="$(xray_agent_subscription_default_rule_ids)" || return 1
    awk -F '|' -v ids="${default_ids}" '
        BEGIN {
            split(ids, id_list, ",")
            for (idx in id_list) {
                wanted[id_list[idx]] = 1
            }
        }
        wanted[$1]
    ' <<<"${presets}"
}

xray_agent_subscription_select_rule_lines() {
    local presets=()
    local selected_rules token index line default_ids rule_lines
    rule_lines="$(xray_agent_subscription_rule_presets)" || return 1
    mapfile -t presets <<<"${rule_lines}"
    default_ids="$(xray_agent_subscription_default_rule_ids)" || return 1

    echoContent skyBlue "-------------------------规则源-------------------------------" >&2
    for index in "${!presets[@]}"; do
        IFS='|' read -r token line _ <<<"${presets[$index]}"
        echoContent yellow "${token}.${line}" >&2
    done
    echoContent yellow "默认: ${default_ids}" >&2
    read -r -p "请输入规则编号[逗号分隔]:" selected_rules
    selected_rules="${selected_rules:-${default_ids}}"

    selected_rules="${selected_rules//，/,}"
    IFS=',' read -r -a XRAY_AGENT_SELECTED_RULE_INDEXES <<<"${selected_rules}"
    for token in "${XRAY_AGENT_SELECTED_RULE_INDEXES[@]}"; do
        token="$(printf '%s' "${token}" | tr -d ' ')"
        line="$(printf '%s\n' "${presets[@]}" | awk -F '|' -v id="${token}" '$1 == id {print; exit}')"
        if [[ -n "${line}" ]]; then
            printf '%s\n' "${line}"
        else
            echoContent yellow " ---> 跳过未知规则编号: ${token}" >&2
        fi
    done
}

xray_agent_build_clash_subscription() {
    local rules="${XRAY_AGENT_SUBSCRIPTION_RULE_LINES:-}" flags="${currentInstallProtocolType}"
    local address="${XRAY_AGENT_SUBSCRIPTION_REALITY_ADDRESS}" public_key= short_id sni= flow=
    local tls_port= reality_port= tls_http= reality_http= tls_mode= encryption= users=()
    if (( $# == 0 )); then
        mapfile -t users < <(xray_agent_subscription_users)
        set -- "${users[@]}"
    fi
    (( $# )) || { echoContent red " ---> 未生成可用 Mihomo 节点" >&2; return 1; }
    [[ -n "${rules}" ]] || rules="$(xray_agent_subscription_default_rule_lines)" || return 1
    if [[ "${flags}" == *0* ]]; then
        tls_port="$(xray_agent_share_port_for_profile vless_tcp_tls tls)" || return 1
    fi
    if [[ "${flags}" == *8* ]]; then
        flow="$(xray_agent_xhttp_vision_flow_for_share)" || return 1
        encryption="$(xray_agent_share_encryption_for_profile vless_xhttp)" || return 1
        if [[ "${coreInstallType}" == [13] ]]; then
            tls_http="$(xray_agent_share_port_for_profile vless_xhttp tls)" || return 1
            tls_mode="$(xray_agent_xhttp_tls_client_mode)" || return 1
        fi
        if [[ "${coreInstallType}" == [23] ]]; then
            reality_http="$(xray_agent_share_port_for_profile vless_xhttp reality)" || return 1
        fi
    fi
    if xray_agent_accounts_include_reality_share; then
        public_key="$(xray_agent_reality_public_key_value)" || return 1
        if [[ -n "${public_key}" && -z "${address}" ]]; then
            address="$(xray_agent_select_public_ip_for_reality)" || address=
        fi
        if [[ -n "${public_key}" && -n "${address}" ]]; then
            sni="$(xray_agent_primary_reality_server_name)" || return 1
            if [[ "${flags}" == *7* ]]; then
                reality_port="$(xray_agent_share_port_for_profile vless_reality_tcp reality)" || return 1
            fi
        else
            echoContent yellow " ---> 缺少入站地址或公钥，Clash 订阅跳过 Reality 节点" >&2
            reality_http=
        fi
    fi
    short_id="${RealityShortID//\"/}"
    printf '%s\n' "$@" | jq -Rnre \
        --arg domain "${domain}" --arg address "${address}" --arg sni "${sni}" \
        --arg hyDomain "${Hysteria2Domain:-${domain}}" \
        --arg key "${public_key}" --arg sid "${short_id%%,*}" --rawfile rules <(printf '%s' "${rules}") \
        --arg tls "${tls_port}" --arg reality "${reality_port}" \
        --arg tlsHttp "${tls_http}" --arg realityHttp "${reality_http}" \
        --arg path "/${path}" --arg tlsMode "${tls_mode}" --arg mode "${XHTTPMode:-auto}" --arg flow "${flow}" \
        --arg encryption "${encryption}" --arg protocols "${flags}" \
        --arg ports "${Hysteria2HopPorts:-}" --arg interval "${Hysteria2HopInterval:-30}" \
        -f "${XRAY_AGENT_LIB_DIR}/clash.jq"
}

xray_agent_subscription_print_clash() {
    local users=()
    local rule_lines
    xray_agent_prepare_account_export || return 1
    mapfile -t users < <(xray_agent_subscription_select_users)
    [[ "${#users[@]}" -gt 0 ]] || return 1
    rule_lines="$(xray_agent_subscription_select_rule_lines)" || return 1
    [[ -n "${rule_lines}" ]] || return 1

    xray_agent_blank
    echoContent skyBlue "-------------------------Clash/Mihomo订阅---------------------"
    XRAY_AGENT_SUBSCRIPTION_RULE_LINES="${rule_lines}" xray_agent_build_clash_subscription "${users[@]}" || return 1
    xray_agent_blank
    echoContent yellow "提示: 规则来自第三方仓库，导入前请确认客户端支持 Mihomo 的 VLESS/Reality/XHTTP/Hysteria2 字段。"
}

xray_agent_subscription_print_supported_protocols() {
    xray_agent_prepare_account_export || return 1
    xray_agent_blank
    echoContent skyBlue "-------------------------订阅支持状态-------------------------"
    if [[ "$currentInstallProtocolType" == *0* ]]; then
        echoContent green "VLESS TCP TLS: 通用订阅 + Clash/Mihomo"
    fi
    if [[ "$currentInstallProtocolType" == *7* ]]; then
        echoContent green "VLESS TCP Reality: 通用订阅 + Clash/Mihomo"
    fi
    if [[ "$currentInstallProtocolType" == *8* ]]; then
        echoContent green "VLESS XHTTP: 通用订阅 + Mihomo"
    fi
    if [[ "$currentInstallProtocolType" == *9* ]]; then
        echoContent green "Hysteria2: 通用订阅 + Clash/Mihomo"
    fi
    echoContent yellow "订阅只在菜单中显示，不生成公网订阅 URL。"
}

xray_agent_subscription_next_custom_rule_id() {
    local presets
    presets="$(xray_agent_subscription_rule_presets)" || return 1
    awk -F '|' '
        $1 ~ /^[0-9]+$/ && $1 > max_id { max_id = $1 }
        END { print max_id + 1 }
    ' <<<"${presets}"
}

xray_agent_subscription_append_custom_rule() (
    local id="$1"
    local name="$2"
    local behavior="$3"
    local format="$4"
    local url="$5"
    local target="$6"
    local custom_rules_file temp_file source=/dev/null
    custom_rules_file="$(xray_agent_subscription_custom_rules_file)"
    mkdir -p -- "${custom_rules_file%/*}" || return 1
    exec 9<"${custom_rules_file%/*}" || return 1
    flock -x 9 || return 1
    if [[ -e "${custom_rules_file}" || -L "${custom_rules_file}" ]]; then
        xray_agent_subscription_validate_rules_file "${custom_rules_file}" || return 1
        source="${custom_rules_file}"
    fi
    temp_file="$(mktemp "${custom_rules_file}.XXXXXX")" || return 1
    if ! jq -s \
        --argjson id "${id}" \
        --arg label "自定义 ${name}" \
        --arg name "${name}" \
        --arg behavior "${behavior}" \
        --arg format "${format}" \
        --arg url "${url}" \
        --arg target "${target}" \
        '.[0] | .rules += [{
            id: $id,
            label: $label,
            name: $name,
            behavior: $behavior,
            format: $format,
            url: $url,
            target: $target
        }]' \
        "${source}" >"${temp_file}" ||
        ! xray_agent_subscription_validate_rules_file "${temp_file}" ||
        ! mv -fT -- "${temp_file}" "${custom_rules_file}"; then
        rm -f -- "${temp_file}"
        return 1
    fi
)

xray_agent_subscription_add_custom_rule() {
    local name behavior format url target next_id
    echoContent skyBlue "-------------------------自定义规则源-------------------------"
    read -r -p "规则源名称[英文/数字/_/-]:" name
    if [[ ! "${name}" =~ ^[A-Za-z0-9_-]+$ ]]; then
        echoContent red " ---> 名称不合法"
        return 1
    fi
    read -r -p "behavior[domain/ipcidr/classical]:" behavior
    if [[ ! "${behavior}" =~ ^(domain|ipcidr|classical)$ ]]; then
        echoContent red " ---> behavior 不合法"
        return 1
    fi
    read -r -p "format[yaml/text/mrs]:" format
    if [[ ! "${format}" =~ ^(yaml|text|mrs)$ ]]; then
        echoContent red " ---> format 不合法"
        return 1
    fi
    read -r -p "规则 raw URL:" url
    if [[ "${url}" != http://* && "${url}" != https://* ]]; then
        echoContent red " ---> URL 不合法"
        return 1
    fi
    read -r -p "策略[PROXY/DIRECT/REJECT，回车=PROXY]:" target
    target="${target:-PROXY}"
    if [[ ! "${target}" =~ ^(PROXY|DIRECT|REJECT)$ ]]; then
        echoContent red " ---> 策略不合法"
        return 1
    fi

    next_id="$(xray_agent_subscription_next_custom_rule_id)" || return 1
    xray_agent_subscription_append_custom_rule "${next_id}" "${name}" "${behavior}" "${format}" "${url}" "${target}" || return 1
    echoContent green " ---> 已保存自定义规则: ${name}"
    echoContent yellow " ---> 文件: $(xray_agent_subscription_custom_rules_file)"
    if xray_agent_prompt_yes_no "是否立即生成 Clash/Mihomo 订阅？" "y"; then
        xray_agent_subscription_print_clash
    fi
}

xray_agent_subscription_menu() {
    local selected_item
    xray_agent_tool_status_header "订阅管理"
    if [[ -z "${coreInstallType}" ]]; then
        echoContent red " ---> 未安装，请先安装 TLS 或 Reality 套餐"
        return 1
    fi
    echoContent yellow "1.查看通用订阅"
    echoContent yellow "2.查看 Clash/Mihomo 订阅"
    echoContent yellow "3.查看当前支持协议"
    echoContent yellow "4.自定义规则源"
    echoContent red "=============================================================="
    read -r -p "请输入:" selected_item
    case "${selected_item}" in
        1) xray_agent_subscription_print_universal ;;
        2) xray_agent_subscription_print_clash ;;
        3) xray_agent_subscription_print_supported_protocols ;;
        4) xray_agent_subscription_add_custom_rule ;;
        *) echoContent red " ---> 选择错误" ;;
    esac
}
            if [[ -n "${RealityMldsa65Seed:-}" ]]; then
                echoContent yellow " ---> Mihomo 订阅不含 ML-DSA-65 验证公钥，需要该校验时请使用支持 pqv 的通用链接。" >&2
            fi
