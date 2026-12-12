#!/usr/bin/env bash

xray_agent_has_retired_inbounds() {
    [[ -f "${configPath}03_VLESS_WS_inbounds.json" || -f "${configPath}05_VMess_WS_inbounds.json" ]]
}

xray_agent_validate_inbound_source() {
    local file tls reality xhttp hysteria2
    tls="$(xray_agent_tls_inbound_file)"
    reality="$(xray_agent_reality_inbound_file)"
    xhttp="$(xray_agent_xhttp_inbound_file)"
    hysteria2="$(xray_agent_hysteria2_inbound_file)"
    local -a inbounds=()
    for file in "${configPath}"*.{jsonc,yaml,yml,toml}; do
        [[ ! -e "${file}" ]] || return 1
    done
    for file in "${configPath}"*.json; do
        [[ -e "${file}" || -L "${file}" ]] || continue
        if [[ -L "${file}" || ! -f "${file}" ]] || ! jq -es 'length == 1 and (.[0] | type == "object")' "${file}" >/dev/null; then
            echoContent red " ---> 无效的配置文件: ${file}" >&2
            return 1
        fi
        case "$file" in
            "$tls"|"$reality"|"$xhttp"|"$hysteria2"|"${configPath}03_VLESS_WS_inbounds.json"|"${configPath}05_VMess_WS_inbounds.json")
                if [[ -e "${file}.tmp" || -L "${file}.tmp" ]]; then
                    echoContent red " ---> 检测到未完成的写入，请先检查 ${file##*/}.tmp" >&2
                    return 1
                fi
                inbounds+=("${file}") ;;
            *_inbounds.json) return 1 ;;
        esac
    done
    if (( ${#inbounds[@]} == 0 )); then
        ! xray_agent_xray_has_config
        return
    fi
    if xray_agent_tls_suite_installed; then
        jq -e '.inbounds[0] | .protocol=="vless" and .streamSettings.security=="tls"
            and (.settings.fallbacks | type=="array")' "$tls" >/dev/null || return 1
    fi
    if xray_agent_has_retired_inbounds; then
        xray_agent_tls_suite_installed || return 1
        for file in "${configPath}"{03_VLESS,05_VMess}_WS_inbounds.json; do
            [[ -f "${file}" ]] || continue
            jq -e '.inbounds[0] | .streamSettings.network=="ws" and
                ((.protocol=="vless" and .port==31297) or (.protocol=="vmess" and .port==31299))' "${file}" >/dev/null || return 1
        done
    fi
    if xray_agent_reality_suite_installed; then
        jq -e '.inbounds[0].streamSettings.realitySettings
            | all(.privateKey,.target; type=="string" and length>0)
              and (has("mldsa65Seed") == false or .mldsa65Seed == "" or
                   (.mldsa65Seed != .privateKey and (.mldsa65Seed | type=="string" and test("^[A-Za-z0-9_-]{43}$"))))
              and (.shortIds | type=="array" and length>0)' "$reality" >/dev/null || return 1
    fi
    if xray_agent_tls_suite_installed || xray_agent_reality_suite_installed; then
        xray_agent_xhttp_installed || return 1
        jq -e '.inbounds[0] | .protocol=="vless" and .streamSettings.network=="xhttp"
            and (.streamSettings.xhttpSettings.path | type=="string" and test("^/[A-Za-z0-9._-]+$"))
            and (.settings | if has("decryption") then (.decryption | type=="string" and length>0) else true end)' "$xhttp" >/dev/null || return 1
    elif xray_agent_xhttp_installed; then
        return 1
    fi
    jq -es '
        all(.[]; (.inbounds | length == 1) and (.inbounds[0].settings.clients | type == "array" and length > 0))
        and (map(.inbounds[0] | .protocol as $protocol
            | .settings.clients | map(if $protocol == "hysteria" then .auth else .id end) | sort)
            | all(.[]; all(.[]; type == "string" and length > 0) and (unique | length) == length)
              and (unique | length == 1))
    ' "${inbounds[@]}" >/dev/null
}

xray_agent_validate_config_source() (
    local file
    if ! xray_agent_validate_inbound_source; then
        echoContent red " ---> 入站布局或账号不一致，无法安全升级。请先恢复完整配置，过旧安装请备份后重装。" >&2
        return 1
    fi
    for file in "${configPath}"*_inbounds.json; do
        [[ -f "${file}" ]] || continue
        xray_agent_inbound_settings_json "${file}" >/dev/null || return 1
    done
    for file in "$(xray_agent_egress_policy_path)" "$(xray_agent_routing_config_path)" \
        "$(xray_agent_outbounds_config_path)" "$(xray_agent_dns_config_path)"; do
        [[ -e "${file}" || -L "${file}" ]] || continue
        [[ ! -L "$(xray_agent_egress_policy_path)" ]] || return 1
        xray_agent_egress_policy_read >/dev/null || return 1
        xray_agent_routing_dns_json_for_policy >/dev/null || return 1
        break
    done
    file="$(xray_agent_network_policy_state_path)"
    if [[ -e "${file}" || -L "${file}" ]]; then
        xray_agent_network_policy_current_json >/dev/null || return 1
    fi
    file="$(xray_agent_nginx_reverse_proxy_file)"
    if [[ -e "${file}" || -L "${file}" ]]; then
        xray_agent_nginx_reverse_proxy_json >/dev/null || return 1
    fi
    file="$(xray_agent_subscription_custom_rules_file)"
    if [[ -e "${file}" || -L "${file}" ]]; then
        xray_agent_subscription_validate_rules_file "${file}" || return 1
    fi
    xray_agent_hysteria2_load_hop_state
)

xray_agent_validate_upgrade_root() (
    local XRAY_AGENT_ETC_DIR="${1:?}" XRAY_AGENT_XRAY_CONF_DIR="$1/xray/conf" configPath="$1/xray/conf/"
    local file
    xray_agent_validate_config_source || return 1
    file="$1/profiles/nginx/reverse_proxies.custom.json"
    if [[ -f "${file}" ]]; then
        xray_agent_nginx_normalize_reverse_proxy_json <"${file}" >/dev/null || return 1
    fi
    file="$1/profiles/subscription/custom_rules.json"
    if [[ -f "${file}" ]]; then
        xray_agent_subscription_validate_rules_file "${file}" || return 1
    fi
    if xray_agent_has_retired_inbounds; then
        echoContent yellow " ---> 新版不提供 WS/VMess 分享。请先保存旧订阅，更新后通过菜单 14 确认迁移；更新脚本不会删除现有入站。" >&2
        xray_agent_confirm_danger "确认了解以上限制并更新管理脚本？" || return 1
    fi
)

xray_agent_confirm_protocol_retirement() {
    if xray_agent_has_retired_inbounds; then
        echoContent yellow " ---> 将移除 WS/VMess 入站和回落，旧链接将失效。请先让客户端切换至 VLESS XHTTP，完成后重新获取订阅。" >&2
        xray_agent_confirm_danger "确认已切换客户端并移除 WS/VMess？" || return 1
    fi
}

xray_agent_prepare_core_upgrade() {
    local archive
    xray_agent_validate_config_source || return 1
    xray_agent_xray_has_config || return 0
    xray_agent_confirm_protocol_retirement || return 1
    archive="$(xray_agent_backup_create pre-upgrade true)" || return 1
    echoContent green " ---> 原配置备份: ${archive}"
}

xray_agent_retire_inbounds() {
    xray_agent_has_retired_inbounds || return 0
    xray_agent_json_update_file "$(xray_agent_tls_inbound_file)" '
        .inbounds[0].settings.fallbacks |= map(select(
            (.dest | tostring | test("^(127[.]0[.]0[.]1:|\\[::1\\]:)?(31297|31299)$")) | not))
    ' || return 1
    rm -f -- "${configPath}03_VLESS_WS_inbounds.json" "${configPath}05_VMess_WS_inbounds.json"
}

xray_agent_refresh_inbound_settings() {
    local file="$1" settings accept=false transport=tcp sockopt listen=
    settings="$(xray_agent_inbound_settings_json "${file}")" || return 1
    if [[ "${file}" == "$(xray_agent_hysteria2_inbound_file)" ]]; then
        transport=hysteria
    elif [[ "${file}" == "$(xray_agent_xhttp_inbound_file)" ]]; then
        transport=xhttp
    else
        accept="$(jq -r '.inbounds[0].streamSettings
            | if .rawSettings | has("acceptProxyProtocol") then .rawSettings.acceptProxyProtocol
              elif .sockopt | has("acceptProxyProtocol") then .sockopt.acceptProxyProtocol
              else false end | if type == "boolean" then . else error("invalid acceptProxyProtocol") end' "${file}")" || return 1
        if [[ "${accept}" == true ]]; then
            listen="$(xray_agent_internal_loopback_host)" || return 1
        fi
    fi
    sockopt="$(xray_agent_sockopt_with_proxy_protocol "${settings}" "${accept}" "${transport}")" || return 1
    xray_agent_json_update_file "${file}" '
        .inbounds[0] |= (.sniffing=$settings.sniffing | .streamSettings.sockopt=$sockopt
            | if $sockopt | has("acceptProxyProtocol") then
                .streamSettings.rawSettings.acceptProxyProtocol=$sockopt.acceptProxyProtocol
              else . end
            | if $listen != "" then .listen=$listen else . end)
    ' --argjson settings "${settings}" --argjson sockopt "${sockopt}" --arg listen "${listen}"
}

xray_agent_stage_core_config() (
    local ctlPath="$1" target="$2" file policy documents
    local XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=
    [[ ! -e "${target}" ]] && cp -a -- "${configPath%/}" "${target}" || return 1
    local XRAY_AGENT_XRAY_CONF_DIR="${target}" configPath="${target}/"
    xray_agent_retire_inbounds || return 1
    if xray_agent_tls_suite_installed; then
        XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=vless_tcp_tls
    fi
    for file in "${configPath}"*_inbounds.json; do
        [[ -f "${file}" ]] || continue
        xray_agent_refresh_inbound_settings "${file}" || return 1
    done
    if [[ -f "$(xray_agent_egress_policy_path)" ]]; then
        policy="$(xray_agent_egress_policy_read)" || return 1
        documents="$(xray_agent_routing_documents_json "${policy}")" || return 1
        jq -e '.routing' <<<"${documents}" >"$(xray_agent_routing_config_path)" || return 1
        jq -e '.outbounds' <<<"${documents}" >"$(xray_agent_outbounds_config_path)" || return 1
        jq -e '.dns' <<<"${documents}" >"$(xray_agent_dns_config_path)" || return 1
    fi
    if xray_agent_hysteria2_installed; then
        if [[ ! -e "$(xray_agent_hysteria2_hop_state_path)" ]]; then
            local XRAY_AGENT_ETC_DIR="${target%/*}"
        fi
        xray_agent_hysteria2_migrate_hop_state staged || return 1
    fi
)

xray_agent_switch_core_config() {
    local next="$1" previous="$2" hop_state staged_hop="${1%/*}/state/hysteria2-hop.json"
    mv -T -- "${configPath%/}" "${previous}" || return 1
    mv -T -- "${next}" "${configPath%/}" || return 1
    if [[ -f "${staged_hop}" ]] && xray_agent_hysteria2_installed; then
        hop_state="$(xray_agent_hysteria2_hop_state_path)"
        mkdir -p -- "${hop_state%/*}" || return 1
        ln -T -- "${staged_hop}" "${hop_state}" || return 1
        if [[ "${3:-}" != staged ]]; then
            xray_agent_refresh_xray_service || return 1
        fi
    fi
}

xray_agent_restore_core_config() {
    local previous="$1" staged_hop="${1%/*}/state/hysteria2-hop.json" hop_state
    if [[ -d "${configPath}" ]]; then
        mv -T -- "${configPath%/}" "${previous}.failed" || return 1
    fi
    mv -T -- "${previous}" "${configPath%/}" || return 1
    hop_state="$(xray_agent_hysteria2_hop_state_path)"
    if [[ -f "${staged_hop}" && "${staged_hop}" -ef "${hop_state}" ]]; then
        rm -f -- "${hop_state}" || return 1
        xray_agent_refresh_xray_service || return 1
    fi
}

xray_agent_lock_inbound_config() {
    xray_agent_runtime_lock -x || return 1
    if [[ -L "${configPath%/}" || -L "${XRAY_AGENT_XRAY_DIR}" ||
        "${configPath}" != "${XRAY_AGENT_XRAY_CONF_DIR}/" || "${configPath}" != "${XRAY_AGENT_XRAY_DIR}/conf/" ]]; then
        echoContent red " ---> Xray 目录不一致或使用了符号链接" >&2
        return 1
    fi
    exec 9<"${XRAY_AGENT_XRAY_DIR}" || return 1
    flock -n 9 || { echoContent red " ---> Xray 配置或规则库正在更新" >&2; return 1; }
    xray_agent_require_account_recovery_clear "${XRAY_AGENT_XRAY_DIR}" || return 1
}

xray_agent_apply_inbound_change() (
    local scope="$1"
    shift
    local stage initial_state= state_before failed=false
    umask 077
    stage="$(mktemp -d "${XRAY_AGENT_XRAY_DIR}/.${scope}.XXXXXX")" || return 1
    trap 'exit 1' HUP INT TERM
    trap '
        trap "" HUP INT TERM
        if [[ -d "${stage}/previous-conf" ]]; then
            xray_agent_restore_core_config "${stage}/previous-conf" || failed=true
            if [[ -n "${initial_state}" ]]; then
                if [[ "${failed}" == false && "${initial_state}" == active ]]; then
                    xray_agent_restore_service_state active {runtime_lock_fd}<&- 9<&- || failed=true
                fi
                if [[ "${failed}" == true || "${initial_state}" != active ]]; then
                    if ! systemctl stop xray.service; then
                        echoContent red " ---> 停服失败，候选入站配置可能仍在使用，请立即检查 xray.service" >&2
                        failed=true
                    fi
                fi
            fi
            if [[ "${failed}" == true ]]; then
                echoContent red " ---> 入站回滚不完整，请检查服务和恢复目录：${stage}" >&2
                exit 1
            fi
            echoContent red " ---> 入站变更未生效，已恢复原配置" >&2
        fi
        rm -rf -- "${stage}"
    ' EXIT
    cp -a -- "${configPath%/}" "${stage}/conf" || return 1
    if ! "xray_agent_stage_${scope}" "${stage}/conf" "$@" ||
        ! xray_agent_staged_config_test "${stage}/conf"; then
        echoContent red " ---> 入站配置生成或校验失败，未切换配置" >&2
        return 1
    fi
    state_before="$(systemctl show -p ActiveState --value xray.service)" || return 1
    if [[ ! "${state_before}" =~ ^(active|inactive|failed)$ ]]; then
        echoContent red " ---> xray.service 状态不稳定：${state_before}" >&2
        return 1
    fi
    if [[ "${scope}" == settings && "$1" == tcpFastOpen && "$2" == true ]]; then
        if ! xray_agent_enable_fastopen; then
            echoContent red " ---> 系统 TCP Fast Open 设置失败，未切换配置；请检查 sysctl" >&2
            return 1
        fi
    fi
    xray_agent_switch_core_config "${stage}/conf" "${stage}/previous-conf" || return 1
    initial_state="${state_before}"
    xray_agent_restart_xray_verified {runtime_lock_fd}<&- 9<&- || return 1
    trap - EXIT
    if ! rm -rf -- "${stage}"; then
        echoContent yellow " ---> 入站变更已生效，但清理失败，请核对 ${stage}，不要重复提交" >&2
        return 0
    fi
    echoContent green " ---> 入站变更已生效"
)

xray_agent_install_transaction() (
    local snapshot previous_network= install_committed=false nginx_touched=false
    local xray_active=false nginx_active=false failed=false
    local unit="${XRAY_AGENT_SERVICE_FILE:-/etc/systemd/system/xray.service}"
    xray_agent_prepare_core_upgrade || return 1
    if [[ -f "$(xray_agent_egress_policy_path)" ]]; then
        xray_agent_routing_documents_json "$(xray_agent_egress_policy_read)" >/dev/null || return 1
    fi
    if [[ -e "$(xray_agent_network_policy_state_path)" ]]; then
        previous_network="$(xray_agent_network_policy_current_json)" || return 1
    fi
    systemctl is-active --quiet xray.service && xray_active=true
    systemctl is-active --quiet nginx.service && nginx_active=true
    snapshot="$(mktemp -d)" || return 1
    if [[ -L "${unit}" ]] || ! xray_agent_backup_collect_payload "${snapshot}" ||
        ! xray_agent_backup_copy_abs_path "${unit}" "${snapshot}"; then
        rm -rf -- "${snapshot}"
        return 1
    fi
    trap 'exit 1' INT TERM HUP
    trap '
        trap "" INT TERM HUP
        if [[ "${install_committed}" != true ]]; then
            echoContent red " ---> 安装未完成，正在恢复原配置" >&2
            if [[ -n "${previous_network}" ]]; then
                xray_agent_network_policy_reconcile_json "${previous_network}" || failed=true
            elif [[ -e "$(xray_agent_network_policy_state_path)" ]]; then
                xray_agent_network_policy_cleanup || failed=true
            fi
            xray_agent_backup_restore_payload "${snapshot}" rollback || failed=true
            if [[ -f "${snapshot}${unit}" ]]; then
                if ! cmp -s -- "${snapshot}${unit}" "${unit}"; then
                    cp -pT -- "${snapshot}${unit}" "${unit}" && systemctl daemon-reload || failed=true
                fi
            elif [[ -e "${unit}" ]]; then
                systemctl disable --now xray.service || failed=true
                rm -f -- "${unit}" && systemctl daemon-reload || failed=true
            fi
            if [[ "${failed}" == false ]]; then
                if [[ "$nginx_touched" == true && "$nginx_active" == false ]] && systemctl is-active --quiet nginx.service; then
                    systemctl stop nginx.service || failed=true
                fi
                [[ "$nginx_touched" == true ]] || nginx_active=false
                xray_agent_backup_activate_services "${nginx_active}" "${xray_active}" {runtime_lock_fd}<&- || failed=true
            fi
            if [[ "${failed}" == true ]]; then
                systemctl stop xray.service || echoContent red " ---> 无法确认 Xray 已停止，请立即检查服务" >&2
            elif [[ "${xray_active}" == false ]] && systemctl is-active --quiet xray.service; then
                systemctl stop xray.service || failed=true
            fi
            if [[ "${failed}" == true ]]; then
                echoContent red " ---> 回滚不完整，保留恢复文件: ${snapshot}" >&2
                exit 1
            fi
            rm -rf -- "${snapshot}"
            exit 1
        fi
        rm -rf -- "${snapshot}"
    ' EXIT
    xray_agent_hysteria2_migrate_hop_state staged || return 1
    xray_agent_run_install_profile_steps
)
