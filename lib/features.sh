#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_shortcuts() {
    local action="$1" entry="$XRAY_AGENT_ETC_DIR/install.sh" directory shortcut
    if [[ "$action" == install ]]; then
        [[ "$XRAY_AGENT_PROJECT_ROOT" == "$XRAY_AGENT_ETC_DIR" && -x "$entry" ]] || return 0
        command -v vasma >/dev/null && return 0
    fi
    for directory in /usr/bin /usr/sbin; do
        shortcut="$directory/vasma"
        if [[ "$action" == install ]]; then
            [[ -d "$directory" && ! -e "$shortcut" && ! -L "$shortcut" ]] || continue
            ln -sT -- "$entry" "$shortcut" || return 1
            echoContent green "快捷方式创建成功，可执行[vasma]重新打开脚本"
            return 0
        elif [[ "$action" == remove && -L "$shortcut" && "$(readlink -- "$shortcut")" == "$entry" ]]; then
            unlink "$shortcut" || return 1
        fi
    done
}

checkLog() (
    if [[ -z "${coreInstallType}" ]]; then
        xray_agent_error " ---> 没有检测到安装目录，请执行脚本安装内容"
    fi
    local logStatus selectAccessLogType
    logStatus="$(jq -er 'if (.log | type) != "object" then error("无效的日志配置")
        elif .log.access == null or .log.access == "none" or .log.access == "" then "false"
        elif (.log.access | type) == "string" then "true" else error("无效的 access 日志路径") end' \
        "${configPath}00_log.json")" || return 1
    xray_agent_blank
    echoContent skyBlue "功能 $1/${totalProgress} : 查看日志"
    xray_agent_blank
    echoContent red "=============================================================="
    if [[ "${logStatus}" == "false" ]]; then
        echoContent yellow "1.打开access日志"
    else
        echoContent yellow "1.关闭access日志"
    fi
    echoContent yellow "2.监听access日志"
    echoContent yellow "3.监听error日志"
    echoContent yellow "4.查看证书定时任务日志"
    echoContent yellow "5.查看证书安装日志"
    echoContent yellow "6.清空日志"
    echoContent red "=============================================================="
    read -r -p "请选择:" selectAccessLogType || return 1
    case ${selectAccessLogType} in
        1)
            xray_agent_lock_inbound_config || return 1
            xray_agent_apply_inbound_change settings access "$logStatus"
            ;;
        2)
            tail -f "${XRAY_AGENT_XRAY_DIR}/access.log"
            ;;
        3)
            tail -f "${XRAY_AGENT_XRAY_DIR}/error.log"
            ;;
        4)
            tail -n 100 "$XRAY_AGENT_ETC_DIR/crontab_tls.log"
            ;;
        5)
            tail -n 100 "$XRAY_AGENT_TLS_DIR/acme.log"
            ;;
        6)
            echo >"${XRAY_AGENT_XRAY_DIR}/access.log"
            echo >"${XRAY_AGENT_XRAY_DIR}/error.log"
            ;;
    esac
)

xray_agent_render_dokodemo_port() {
    local port="$1"
    xray_agent_export_xray_network_template_vars
    export XRAY_DOKODEMO_PORT="${port}"
    export XRAY_TARGET_PORT="${Port}"
    xray_agent_render_template "${XRAY_AGENT_TEMPLATE_DIR}/xray/extras/dokodemo_port.json.tpl" "${configPath}02_dokodemodoor_inbounds_${port}.json"
}

xray_agent_extra_port_files() {
    find "${configPath}" -maxdepth 1 -type f -name "02_dokodemodoor_inbounds_*.json" 2>/dev/null | sort
}

xray_agent_extra_port_summary() {
    local port_file port
    echoContent skyBlue "-------------------------额外端口-----------------------------"
    if ! xray_agent_extra_port_files | grep -q .; then
        echoContent yellow "暂无额外端口"
        return 0
    fi
    while IFS= read -r port_file; do
        port="${port_file##*_}"
        port="${port%.json}"
        echoContent yellow "端口: ${port} -> 后端 ${Port:-未检测}"
    done < <(xray_agent_extra_port_files)
}

addCorePort() {
    local port newPort changed=false
    local -a requested_ports
    if [[ "${coreInstallType}" != "1" ]] && [[ "${coreInstallType}" != "3" ]]; then
        echoContent red " ---> 未安装，请使用脚本安装"
        menu
        exit 0
    fi
    xray_agent_tool_status_header "添加新端口"
    xray_agent_extra_port_summary
    echoContent yellow "额外端口只用于 TLS Vision；Reality 建议固定使用 443，本菜单不会为 Reality 添加额外端口。"
    xray_agent_blank
    echoContent yellow "1.添加端口"
    echoContent yellow "2.删除端口"
    echoContent yellow "3.查看已添加端口"
    read -r -p "请选择:" selectNewPortType
    if [[ "${selectNewPortType}" == "1" ]]; then
        read -r -p "请输入端口号:" newPort
        if [[ -n "${newPort}" ]]; then
            IFS=',' read -ra requested_ports <<<"$newPort"
            for port in "${requested_ports[@]}"; do
                if ! xray_agent_validate_port "${port}"; then
                    echoContent red " ---> 跳过非法端口: ${port}"
                    continue
                fi
                if [[ "${port}" == "${Port}" ]]; then
                    echoContent yellow " ---> 跳过主端口: ${port}"
                    continue
                fi
                port="$(checkPort "$port" 额外 "$Port")" || continue
                echoContent yellow "将新增公开端口 ${port}，转发到 TLS Vision 后端 ${Port}。"
                xray_agent_confirm_action "确认继续？" "y" || continue
                allowPort "$port" || return 1
                rm -f -- "${configPath}02_dokodemodoor_inbounds_${port}.json" || return 1
                xray_agent_render_dokodemo_port "$port" || return 1
                changed=true
            done
            if [[ "$changed" == true ]]; then reloadCore; fi
        fi
    elif [[ "${selectNewPortType}" == "2" ]]; then
        mapfile -t dokoFiles < <(xray_agent_extra_port_files)
        if [[ "${#dokoFiles[@]}" -eq 0 ]]; then
            echoContent yellow " ---> 暂无可删除额外端口"
            return 0
        fi
        for i in "${!dokoFiles[@]}"; do
            echo "$((i + 1)): ${dokoFiles[$i]##*/}"
        done
        read -r -p "请输入要删除的端口编号:" portIndex
        if [[ "${portIndex}" =~ ^[0-9]+$ && "${portIndex}" -ge 1 && "${portIndex}" -le "${#dokoFiles[@]}" ]]; then
            echoContent yellow "将删除 ${dokoFiles[$((portIndex - 1))]##*/}"
            xray_agent_confirm_action "确认继续？" "n" || return 0
            rm -f "${dokoFiles[$((portIndex - 1))]}"
            reloadCore
        else
            echoContent red " ---> 选择错误"
        fi
    else
        xray_agent_extra_port_summary
    fi
}

xray_agent_inbound_settings_json() {
    local file="$1" source=/dev/null tcp=true fresh=true
    if [[ -e "${file}" || -L "${file}" ]]; then
        [[ -f "${file}" && ! -L "${file}" ]] || return 1
        source="${file}"
        fresh=false
    fi
    [[ "${file}" != "$(xray_agent_hysteria2_inbound_file)" ]] || tcp=false
    jq -ecs --argjson tcp "${tcp}" --argjson fresh "${fresh}" '
        if $fresh then {} else select(length==1) | .[0].inbounds[0] end
        | {enabled:true, destOverride:["http","tls","quic"], metadataOnly:false, routeOnly:false} as $defaults
        | (if has("sniffing") then .sniffing else {} end | select(type=="object") | $defaults + .) as $sniff
        | (.streamSettings | if has("sockopt") then .sockopt else {} end | select(type=="object")
            | (if $tcp then {tcpFastOpen:true} else {} end) + {tcpMptcp:false} + .) as $socket
        | select(all($sniff.enabled,$sniff.routeOnly,$sniff.metadataOnly,$socket.tcpMptcp; type=="boolean")
            and ($sniff.destOverride | type=="array" and all(type=="string"))
            and ($socket | (has("tcpFastOpen") | not) or (.tcpFastOpen | type=="boolean")))
        | {tag, sniffing:$sniff, sockopt:$socket}
    ' "${source}" || {
        echoContent red " ---> 无效的入站设置：${file##*/}" >&2
        return 1
    }
}

xray_agent_stage_settings() {
    local directory="$1" property="$2" value="$3" file
    if [[ "$property" == access ]]; then
        file="$directory/00_log.json"
        [[ -f "$file" && ! -L "$file" && ! -e "$file.tmp" && ! -L "$file.tmp" ]] || return 1
        xray_agent_json_update_file "$file" '
            if $enabled then del(.log.access) else .log.access=$path end
        ' --argjson enabled "$value" --arg path "$XRAY_AGENT_XRAY_DIR/access.log"
        return
    fi
    shift 3
    for file in "$@"; do
        xray_agent_json_update_file "${directory}/${file##*/}" '
            .inbounds[0] |=
                if $property=="enabled" or $property=="routeOnly" then .sniffing[$property]=$value
                else .streamSettings.sockopt[$property]=$value end
        ' --arg property "${property}" --argjson value "${value}" || return 1
    done
}

xray_agent_settings_menu() (
    local mode="$1" file settings status tag enabled route mptcp fast choice index property value
    local all_enabled=true all_route=true all_fast=true any_mptcp=false
    local -a configs=() tcp=() flags=()
    xray_agent_lock_inbound_config || return 1
    xray_agent_validate_inbound_source || return 1
    if [[ "${mode}" == sniffing ]]; then
        xray_agent_tool_status_header "流量嗅探管理"
    else
        xray_agent_tool_status_header "sockopt 高级选项"
    fi
    for file in "${configPath}"*_inbounds.json; do
        [[ -f "${file}" ]] || continue
        settings="$(xray_agent_inbound_settings_json "${file}")" || return 1
        status="$(jq -r '[.sniffing.enabled,.sniffing.routeOnly,.sockopt.tcpMptcp,(.sockopt.tcpFastOpen | tostring),.tag] | @tsv' <<<"${settings}")" || return 1
        IFS=$'\t' read -r enabled route mptcp fast tag <<<"${status}"
        configs+=("${file}")
        flags+=("${enabled}")
        [[ "${enabled}" == true ]] || all_enabled=false
        [[ "${route}" == true ]] || all_route=false
        [[ "${mptcp}" != true ]] || any_mptcp=true
        if [[ "${file}" != "$(xray_agent_hysteria2_inbound_file)" ]]; then
            tcp+=("${file}")
            [[ "${fast}" == true ]] || all_fast=false
        else
            fast=不适用
        fi
        if [[ "${mode}" == sniffing ]]; then
            echoContent yellow "${#configs[@]}.${file##*/}: tag=${tag:-无} enabled=${enabled} routeOnly=${route}"
        else
            echoContent yellow "${file##*/}: tcpMptcp=${mptcp} tcpFastOpen=${fast}"
        fi
    done
    (( ${#configs[@]} )) || { echoContent red " ---> 未找到协议入口配置文件"; return 1; }
    if [[ "${mode}" == sniffing ]]; then
        echoContent yellow "1.全部$([[ "${all_enabled}" == true ]] && echo 关闭 || echo 开启)流量嗅探"
        echoContent yellow "2.全部$([[ "${all_route}" == true ]] && echo 关闭 || echo 开启)流量嗅探仅供路由"
        echoContent yellow "3.按协议切换流量嗅探"
    else
        echoContent yellow "1.关闭所有入站的 MPTCP（请同时更新系统内核）"
        if (( ${#tcp[@]} )); then
            echoContent yellow "3.$([[ "${all_fast}" == true ]] && echo 关闭 || echo 开启)所有 TCP 入站的 TCP Fast Open"
        fi
    fi
    read -r -p "请选择:" choice || return 1
    case "${mode}:${choice}" in
        sniffing:1) property=enabled; value="${all_enabled}" ;;
        sniffing:2) property=routeOnly; value="${all_route}" ;;
        sniffing:3)
            read -r -p "请选择上方协议编号:" index || return 1
            if ! xray_agent_positive_integer "${index}" || (( index > ${#configs[@]} )); then
                echoContent red " ---> 选择错误"
                return 1
            fi
            property=enabled
            value="${flags[index-1]}"
            configs=("${configs[index-1]}") ;;
        sockopt:1)
            [[ "${any_mptcp}" == true ]] || return 0
            property=tcpMptcp
            value="${any_mptcp}" ;;
        sockopt:3)
            (( ${#tcp[@]} )) || return 1
            property=tcpFastOpen
            value="${all_fast}"
            configs=("${tcp[@]}") ;;
        *) return 0 ;;
    esac
    if [[ "${value}" == true ]]; then value=false; else value=true; fi
    xray_agent_apply_inbound_change settings "${property}" "${value}" "${configs[@]}"
)

manageSniffing() {
    xray_agent_settings_menu sniffing
}

manageSockopt() {
    xray_agent_settings_menu sockopt
}

xray_agent_warn_inbound_safety() {
    local -a configs=("${configPath}"*_inbounds.json)
    [[ -f "${configs[0]:-}" ]] || return 0
    if jq -se 'any(.[].inbounds[]; .streamSettings.sockopt.tcpMptcp == true)' "${configs[@]}" >/dev/null; then
        echoContent red " ---> 检测到显式启用 MPTCP，请用菜单 11 关闭；升级时将关闭此设置。"
    fi
}

xray_agent_sockopt_with_proxy_protocol() {
    local current="$1" accept_proxy="$2" transport="$3" trusted=null
    if [[ "${transport}" == xhttp ]] &&
        xray_agent_install_profile_has_protocol vless_tcp_tls &&
        ! xray_agent_install_profile_has_protocol vless_reality_tcp &&
        ! xray_agent_reality_suite_installed &&
        xray_agent_nginx_owned "${nginxConfigPath}alone.conf" &&
        grep -Eq '^[[:space:]]*grpc_set_header X-Forwarded-For \$proxy_protocol_addr;' "${nginxConfigPath}alone.conf"; then
        trusted='["X-Forwarded-For"]'
    fi
    jq -nec --argjson current "${current}" --arg transport "${transport}" --argjson acceptProxyProtocol "${accept_proxy}" --argjson trusted "${trusted}" '
        $current.sockopt | del(.tcpNoDelay,.trustedXForwardedFor,.acceptProxyProtocol)
        | . + {tcpMptcp:false}
        + (if $transport == "tcp" then {acceptProxyProtocol:$acceptProxyProtocol} else {} end)
        + (if $trusted then {trustedXForwardedFor:$trusted} else {} end)'
}

unInstall() (
    if ! xray_agent_confirm_danger "是否确认卸载安装内容？"; then
        echoContent green " ---> 放弃卸载"
        return 0
    fi
    xray_agent_runtime_lock -x || return 1
    xray_agent_nginx_remove_managed || return 1
    xray_agent_remove_cron_jobs || return 1
    if [[ -n "${coreInstallType}" ]]; then
        handleXray stop
        rm -rf /etc/systemd/system/xray.service
    fi
    xray_agent_network_policy_cleanup || echoContent yellow " ---> 项目网络策略清理失败，请检查 network-ownership.json"
    xray_agent_shortcuts remove || return 1
    /bin/bash "${XRAY_AGENT_PROJECT_ROOT}/packaging/uninstall.sh"
)

updateXRayAgent() {
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : 更新xray-agent脚本"
    if ! xray_agent_install_archive "$XRAY_AGENT_ETC_DIR" "$XRAY_AGENT_PROJECT_ARCHIVE_URL"; then
        echoContent red " ---> xray-agent 脚本更新失败" >&2
        return 1
    fi
    echoContent green " ---> xray-agent 脚本更新完成"
    echoContent yellow " ---> 请重新执行 vasma 以加载新版本"
}
