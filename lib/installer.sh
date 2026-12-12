#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_prepare_uuid() {
    local input_uuid
    if [[ -n "${UUID:-}" ]]; then
        xray_agent_validate_reuse_uuid "${UUID}" || return 1
        echoContent green " ---> 保留现有账号；增删账号请使用菜单 3"
        return 0
    fi
    read -r -p '请输入 UUID（多个用逗号分隔，回车随机生成）:' input_uuid || return 1
    if [[ -z "${input_uuid}" ]]; then
        input_uuid="$("${ctlPath}" uuid)" || return 1
    fi
    if ! xray_agent_validate_reuse_uuid "${input_uuid}"; then
        echoContent red " ---> $(xray_agent_reuse_reason)" >&2
        return 1
    fi
    UUID="${input_uuid}"
}

xray_agent_validate_reuse_uuid() {
    local uuid_csv="$1"
    local uuid_item
    if [[ -z "${uuid_csv}" ]]; then
        xray_agent_reuse_result block "UUID 为空"
        return 1
    fi
    while IFS= read -r uuid_item; do
        if ! xray_agent_validate_uuid "${uuid_item}"; then
            xray_agent_reuse_result block "UUID 格式无效: ${uuid_item}"
            return 1
        fi
    done < <(xray_agent_csv_to_lines "${uuid_csv}")
    xray_agent_reuse_result ok "UUID 格式正确"
}

xray_agent_reality_private_key_summary() {
    local private_key="$1"
    if [[ -z "${private_key}" ]]; then
        printf '未生成\n'
        return 0
    fi
    xray_agent_mask_secret "${private_key}"
}

xray_agent_reality_mldsa65_summary() {
    local verify_value="$1"
    local length hash_value
    if [[ -z "${verify_value}" ]]; then
        printf '未生成\n'
        return 0
    fi
    length="${#verify_value}"
    if command -v sha256sum >/dev/null 2>&1; then
        hash_value="$(printf '%s' "${verify_value}" | sha256sum | awk '{print substr($1,1,12)}')"
        printf '已生成，长度=%s，sha256=%s\n' "${length}" "${hash_value}"
    else
        printf '已生成，长度=%s\n' "${length}"
    fi
}

xray_agent_prepare_reality_keys() {
    echoContent skyBlue "========================== 生成key =========================="
    if [[ -z "${RealityPrivateKey:-}" ]]; then
        read -r -p '请输入 PrivateKey（回车随机生成）:' RealityPrivateKey || return 1
    fi
    if [[ -n "${RealityPrivateKey}" ]]; then
        RealityPublicKey="$(xray_agent_reality_public_key_from_private "${RealityPrivateKey}")" || return 1
        if [[ -z "${RealityPublicKey}" ]]; then
            echoContent red " ---> 无法从 Reality 私钥推导公钥，已停止生成" >&2
            return 1
        fi
    else
        xray_agent_generate_reality_keypair || return 1
    fi
    if ! xray_agent_reality_suite_installed; then
        RealityShortID="$(openssl rand -hex 4)" || return 1
    fi
    xray_agent_prepare_reality_mldsa65 || return 1
    echoContent green " privateKey:$(xray_agent_reality_private_key_summary "${RealityPrivateKey}")"
    echoContent green " publicKey:${RealityPublicKey}"
    if [[ -n "${RealityMldsa65Verify:-}" ]]; then
        echoContent green " mldsa65Verify:$(xray_agent_reality_mldsa65_summary "${RealityMldsa65Verify}")"
    fi
    echoContent skyBlue "========================== 生成UUID =========================="
}

xray_agent_reset_install_profile() {
    XRAY_AGENT_INSTALL_PROFILE_NAME=
    XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=
    XRAY_AGENT_INSTALL_PROFILE_STEPS=
}

xray_agent_validate_install_profile() {
    local profile_name="$1"
    local missing_fields=()
    [[ -n "${XRAY_AGENT_INSTALL_PROFILE_NAME}" ]] || missing_fields+=("name")
    [[ -n "${XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS}" ]] || missing_fields+=("protocols")
    [[ -n "${XRAY_AGENT_INSTALL_PROFILE_STEPS}" ]] || missing_fields+=("steps")

    if ((${#missing_fields[@]} > 0)); then
        echoContent red " ---> install profile [${profile_name}] 缺少字段: $(xray_agent_join_by "," "${missing_fields[@]}")"
        return 1
    fi
}

xray_agent_load_install_profile() {
    local profile_name="$1"
    local profile_path="${XRAY_AGENT_PROFILE_DIR}/install/${profile_name}.profile"
    local key value
    if [[ ! -r "${profile_path}" ]]; then
        return 1
    fi

    xray_agent_reset_install_profile
    while IFS= read -r line || [[ -n "${line}" ]]; do
        line="${line%$'\r'}"
        [[ -z "${line}" || "${line}" == \#* ]] && continue
        key="${line%%=*}"
        value="${line#*=}"
        case "${key}" in
            name) XRAY_AGENT_INSTALL_PROFILE_NAME="${value}" ;;
            protocols) XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS="${value}" ;;
            steps) XRAY_AGENT_INSTALL_PROFILE_STEPS="${value}" ;;
        esac
    done <"${profile_path}"

    xray_agent_validate_install_profile "${profile_name}"
}

xray_agent_dispatch_install_profile_step() {
    local step_name="$1"
    local progress_index="$2"
    xray_agent_print_install_step_progress "${step_name}" "${progress_index}"
    case "${step_name}" in
        install_tools) installTools "${progress_index}" ;;
        init_tls_nginx) initTLSNginxConfig "${progress_index}" ;;
        stop_xray) handleXray stop ;;
        install_tls) installTLS "${progress_index}" 0 ;;
        install_xray) installXray "${progress_index}" ;;
        install_service) installXrayService "${progress_index}" ;;
        init_reality) initTLSRealityConfig "${progress_index}" ;;
        warning_reality_target) xray_agent_tls_warning_for_target "${RealityDestDomain}" ;;
        random_path) randomPathFunction "${progress_index}" ;;
        custom_port_vision) customPortFunction "Vision" ;;
        custom_port_reality) customPortFunction "Reality" ;;
        warning_xhttp_port) xray_agent_tls_warning_for_xhttp_port "${RealityPort}" ;;
        update_nginx_vision) updateRedirectNginxConf "${progress_index}" ;;
        update_nginx_stream_if_requested) xray_agent_nginx_update_stream_if_requested "${progress_index}" ;;
        optional_hysteria2) xray_agent_offer_optional_hysteria2 "${progress_index}" ;;
        render_tls_bundle) xray_agent_render_tls_bundle ;;
        render_reality_bundle) xray_agent_render_reality_bundle ;;
        install_cron_tls) installCronTLS "${progress_index}" ;;
        reload_core)
            if [[ -n "${runtime_lock_fd:-}" ]]; then
                reloadCore {runtime_lock_fd}<&-
            else
                reloadCore
            fi ;;
        update_geodata) auto_update_geodata ;;
        check_gfw) checkGFWStatue "${progress_index}" ;;
        show_accounts) showAccounts "${progress_index}" ;;
        *)
            echoContent red " ---> 未知安装步骤: ${step_name}"
            return 1
            ;;
    esac
}

xray_agent_install_step_title() {
    local step_name="$1"
    case "${step_name}" in
        stop_xray) printf '停止Xray服务\n' ;;
        warning_reality_target) printf '检查 Reality 目标站点兼容性\n' ;;
        custom_port_vision) printf '检查TLS监听端口\n' ;;
        custom_port_reality) printf '检查Reality监听端口\n' ;;
        warning_xhttp_port) printf '检查XHTTP/Reality端口兼容性\n' ;;
        update_nginx_stream_if_requested)
            if xray_agent_tls_suite_installed; then
                return 1
            fi
            printf '检查443前置分流\n'
            ;;
        render_tls_bundle) printf '生成TLS套餐配置\n' ;;
        render_reality_bundle) printf '生成Reality套餐配置\n' ;;
        install_cron_tls) printf '配置TLS证书续签任务\n' ;;
        reload_core) printf '验证并重载Xray服务\n' ;;
        update_geodata) printf '配置Geo数据自动更新\n' ;;
        *) return 1 ;;
    esac
}

xray_agent_print_install_step_progress() {
    local step_name="$1"
    local progress_index="$2"
    local title
    title="$(xray_agent_install_step_title "${step_name}" || true)"
    [[ -n "${title}" ]] || return 0
    xray_agent_blank
    echoContent skyBlue "进度  ${progress_index}/${totalProgress} : ${title}"
}

xray_agent_offer_optional_hysteria2() {
    local progress_index="$1"
    local prompt
    xray_agent_blank
    echoContent skyBlue "进度 ${progress_index}/${totalProgress} : Reality完成后可选安装Hysteria2"
    echoContent yellow " ---> Reality TCP/XHTTP 主配置已完成并 reload 成功。"
    echoContent yellow " ---> Hysteria2 使用 Xray-core 内置 UDP 协议，需要你自己的 TLS 域名和证书；不使用 Reality 目标站点。"
    if xray_agent_hysteria2_installed; then
        prompt="检测到已有 Hysteria2 配置，是否进入 Hysteria2 重配流程？"
    else
        prompt="是否继续安装 Hysteria2？"
    fi
    if xray_agent_prompt_yes_no "${prompt}" "y"; then
        xray_agent_hysteria2_enable_or_reconfigure
    else
        echoContent yellow " ---> 已跳过 Hysteria2；未安装 acme 或申请证书"
    fi
}

xray_agent_run_install_profile_steps() {
    local progress_index=0
    local hysteria2_install_snapshot=
    local step_name
    local install_profile_steps="${XRAY_AGENT_INSTALL_PROFILE_STEPS:-}"
    local install_profile_step_list=()

    [[ -n "${install_profile_steps}" ]] || return 1

    IFS=',' read -r -a install_profile_step_list <<<"${install_profile_steps}"
    totalProgress="${#install_profile_step_list[@]}"

    for step_name in "${install_profile_step_list[@]}"; do
        progress_index=$((progress_index + 1))
        if ! xray_agent_dispatch_install_profile_step "${step_name}" "${progress_index}"; then
            if [[ -n "${hysteria2_install_snapshot}" ]]; then
                xray_agent_hysteria2_rollback "${hysteria2_install_snapshot}"
            fi
            if [[ "${install_committed:-false}" == true ]]; then
                echoContent red " ---> 配置已生效，后续步骤 ${step_name} 失败，请单独检查该步骤" >&2
            fi
            return 1
        fi
        if [[ "${step_name}" == reload_core ]]; then
            install_committed=true
        fi
        if [[ -n "${hysteria2_install_snapshot}" && "${step_name}" == reload_core ]]; then
            rm -rf -- "${hysteria2_install_snapshot}"
            hysteria2_install_snapshot=
            xray_agent_hysteria2_allow_hop_ports
        fi
    done
    if [[ -n "${hysteria2_install_snapshot}" ]]; then
        echoContent red " ---> Hysteria2 安装缺少 reload_core 步骤" >&2
        xray_agent_hysteria2_rollback "${hysteria2_install_snapshot}"
        return 1
    fi
}

xray_agent_run_install_profile() (
    xray_agent_runtime_lock -x || return 1
    xray_agent_cert_recovery_clear || return 1
    xray_agent_require_account_recovery_clear "${XRAY_AGENT_XRAY_DIR}" || return 1
    xray_agent_load_install_profile "$1" || return 1
    if xray_agent_install_profile_has_protocol vless_tcp_tls || xray_agent_tls_suite_installed; then
        xray_agent_nginx_require_control || return 1
    fi
    if [[ -e "${ctlPath}" ]] || xray_agent_xray_has_config; then
        xray_agent_require_supported_core || return 1
    fi
    if xray_agent_tls_suite_installed && ! xray_agent_hysteria2_installed; then
        XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS="${XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS%,hysteria2}"
    fi
    xray_agent_install_transaction
)

xray_agent_install_profile_has_protocol() {
    local protocol_name="$1"
    case ",${XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS:-}," in
        *",${protocol_name},"*) return 0 ;;
        *) return 1 ;;
    esac
}

xray_agent_render_install_profile_protocol() (
    local protocol_name="$1" accept_proxy_protocol="$2"
    local inbound_file settings sniffing_json clients_json sockopt
    xray_agent_load_protocol_profile "${protocol_name}" || return 1
    inbound_file="${configPath}${XRAY_AGENT_PROTOCOL_CONFIG_FILE}"
    settings="$(xray_agent_inbound_settings_json "${inbound_file}")" || return 1
    sniffing_json="$(jq -ec '.sniffing' <<<"${settings}")" || return 1
    sockopt="$(xray_agent_sockopt_with_proxy_protocol "${settings}" "${accept_proxy_protocol}" "${XRAY_AGENT_PROTOCOL_TRANSPORT}")" || return 1
    clients_json="$(xray_agent_generate_clients_json "${XRAY_AGENT_PROTOCOL_CLIENT_KIND}" "${UUID}")" || return 1
    if [[ -f "${inbound_file}" ]]; then
        clients_json="$(jq -ec --argjson clients "${clients_json}" '
            INDEX(.inbounds[0].settings.clients[]; .id // .auth) as $previous
            | $clients | map(. + ($previous[.id // .auth] // {} | with_entries(select(.key == "email" or .key == "level"))))
        ' "${inbound_file}")" || return 1
    fi
    case "${protocol_name}" in
        vless_tcp_tls)
            xray_agent_render_vless_tcp_tls_inbound "${clients_json}" "${accept_proxy_protocol}" "${sniffing_json}" "${sockopt}"
            ;;
        vless_reality_tcp)
            xray_agent_render_vless_reality_tcp_inbound "${clients_json}" "${accept_proxy_protocol}" "${sniffing_json}" "${sockopt}"
            ;;
        vless_xhttp)
            xray_agent_render_vless_xhttp_inbound "${clients_json}" "31305" "${sniffing_json}" "${sockopt}"
            ;;
        hysteria2)
            xray_agent_render_hysteria2_inbound "${clients_json}" "${sniffing_json}" "${sockopt}"
            ;;
        *)
            echoContent red " ---> 未知协议 profile: ${protocol_name}"
            return 1
            ;;
    esac
)

xray_agent_render_common_xray_configs() {
    local base
    local XRAY_LOG_ERROR_PATH="${XRAY_AGENT_XRAY_DIR}/error.log" XRAY_LOG_LEVEL=warning
    local XRAY_POLICY_HANDSHAKE=4 XRAY_POLICY_CONN_IDLE=300
    for base in 00_log 01_policy; do
        [[ -f "${configPath}${base}.json" ]] && continue
        xray_agent_render_template "${XRAY_AGENT_TEMPLATE_DIR}/xray/base/${base}.json.tpl" "${configPath}${base}.json" || return 1
    done
    xray_agent_egress_ensure_policy
}

xray_agent_render_install_bundle() {
    if xray_agent_install_profile_has_protocol hysteria2; then
        xray_agent_hysteria2_change install "$1"
    else
        xray_agent_render_install_bundle_configs "$1"
    fi
}

xray_agent_render_install_bundle_configs() {
    local key_prepare_fn="$1"
    local accept_proxy_protocol="false"
    local protocol_name

    if [[ -n "${key_prepare_fn}" ]]; then
        "${key_prepare_fn}" || return 1
    fi
    xray_agent_retire_inbounds || return 1
    xray_agent_prepare_uuid || return 1
    xray_agent_prepare_vless_encryption || return 1
    if xray_agent_install_profile_has_protocol vless_tcp_tls; then
        xray_agent_prepare_tls_ech || return 1
    fi
    if [[ "${reuse443}" == "y" ]]; then
        if [[ -n "${XRAY_AGENT_FRONTDOOR_PROXY_PROTOCOL:-}" ]]; then
            accept_proxy_protocol="${XRAY_AGENT_FRONTDOOR_PROXY_PROTOCOL}"
        else
            accept_proxy_protocol="$(xray_agent_nginx_resolved_proxy_protocol_bool)" || return 1
        fi
    fi

    IFS=',' read -r -a XRAY_AGENT_INSTALL_PROFILE_PROTOCOL_LIST <<<"${XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS}"
    for protocol_name in "${XRAY_AGENT_INSTALL_PROFILE_PROTOCOL_LIST[@]}"; do
        if [[ "${protocol_name}" == "hysteria2" ]]; then
            xray_agent_hysteria2_render_from_current_users || return 1
        else
            xray_agent_render_install_profile_protocol "${protocol_name}" "${accept_proxy_protocol}" || return 1
        fi
    done
    local file mptcp
    for file in "${configPath}"*_inbounds.json; do
        [[ -f "${file}" ]] || continue
        mptcp="$(jq -r '.inbounds[0].streamSettings.sockopt.tcpMptcp' "${file}")" || return 1
        if [[ "${mptcp}" == true ]]; then
            xray_agent_stage_settings "${configPath%/}" tcpMptcp false "${file}" || return 1
        fi
    done
    if [[ "${reuse443}" == y ]] && xray_agent_tls_suite_installed && xray_agent_reality_suite_installed; then
        xray_agent_nginx_sync_xray_proxy_protocol "${accept_proxy_protocol}" || return 1
    fi

    xray_agent_validate_inbound_source || return 1
    xray_agent_render_common_xray_configs || return 1
    if ! xray_agent_xray_config_test; then
        echoContent red " ---> Xray 配置测试失败，请检查 /tmp/xray-agent-xray-test.log"
        [[ -f /tmp/xray-agent-xray-test.log ]] && tail -n 30 /tmp/xray-agent-xray-test.log
        return 1
    fi
}

xray_agent_render_tls_bundle() {
    xray_agent_render_install_bundle ""
}

xray_agent_render_reality_bundle() {
    xray_agent_render_install_bundle "xray_agent_prepare_reality_keys"
}
