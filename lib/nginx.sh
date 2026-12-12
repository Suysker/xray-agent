#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_nginx_status_line() {
    local active_upstream host_header stream_count site_mode proxy_mode masquerade_source
    active_upstream="$(xray_agent_nginx_active_upstream_url "https://huggingface.co")"
    host_header="$(xray_agent_nginx_active_host_header "${active_upstream}")"
    stream_count="$(xray_agent_nginx_stream_backend_count)"
    proxy_mode="$(xray_agent_nginx_frontdoor_proxy_protocol 2>/dev/null || printf 'auto')"
    masquerade_source="$(xray_agent_nginx_masquerade_source_label 2>/dev/null || printf '外部兜底')"
    if xray_agent_nginx_active_site_enabled; then
        site_mode="本机/自有站点"
    else
        site_mode="外部回落站点"
    fi
    printf '网站回落: %s  来源=%s  后端=%s  Host=%s  HTTPS透传=%s  前置PROXY=%s\n' "${site_mode}" "${masquerade_source}" "${active_upstream}" "${host_header}" "${stream_count}" "${proxy_mode}"
}

updateRedirectNginxConf() {
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : 配置浏览器回落站点，默认使用 huggingface.co"
    xray_agent_render_nginx_alone_conf install || return 1
    xray_agent_nginx_print_proxy_protocol_preflight
    if [[ "$Port" != 443 && -z "$reuse443" ]]; then
        xray_agent_blank
        echoContent red "=============================================================="
        echoContent yellow "检测到 TLS 后端端口不是 443。若已把现有网站迁到本机后端地址，可让 Nginx 前置接管公网 443 后转发到 Xray。"
        echoContent yellow "启用后 Xray 后端是否接收 PROXY protocol 将按上方 preflight 判定。"
        echoContent red "=============================================================="
        if xray_agent_nginx_prompt_enable_frontdoor "是否让 Nginx 前置接管公网 443？"; then
            reuse443="y"
        else
            reuse443="n"
        fi
    fi
    xray_agent_nginx_install_frontdoor
}

xray_agent_nginx_install_frontdoor() {
    if [[ "$reuse443" == y ]]; then
        xray_agent_nginx_confirm_frontdoor_takeover || return 1
    fi
    xray_agent_render_nginx_stream_conf "$reuse443" || return 1
    xray_agent_nginx_capability_summary
    xray_agent_nginx_test_config || return 1
    if [[ "$reuse443" == y ]]; then allowPort 443 || return 1; fi
    xray_agent_nginx_activate
}

xray_agent_nginx_update_stream_if_requested() {
    if ! xray_agent_tls_suite_installed; then
        echoContent yellow " ---> 当前无需配置 443 前置分流"
        return 0
    fi
    xray_agent_blank
    echoContent skyBlue "进度 $1/$totalProgress : 同步 TLS 回落路径和现有入口"
    xray_agent_ensure_nginx_tools || return 1
    xray_agent_nginx_print_proxy_protocol_preflight
    xray_agent_render_nginx_alone_conf current || return 1
    xray_agent_nginx_install_frontdoor
}

xray_agent_nginx_update_default_upstream() {
    local input_upstream mirror_url updated_json
    read -r -p "请输入新的外部回落站点 URL 或域名[回车取消]:" input_upstream
    [[ -n "${input_upstream}" ]] || {
        echoContent yellow " ---> 已取消"
        return 0
    }
    mirror_url="$(xray_agent_nginx_normalize_upstream_url "${input_upstream}")"
    if ! xray_agent_nginx_validate_upstream_url "${mirror_url}"; then
        echoContent red " ---> URL 不合法，示例: https://www.example.com/"
        return 0
    fi
    echoContent yellow "将使用外部回落站点 ${mirror_url}。真实同域站点通常比外部站点更适合长期使用。"
    xray_agent_confirm_action "确认继续？" "y" || return 0
    updated_json="$(xray_agent_nginx_reverse_proxy_json | jq --arg url "${mirror_url}" '
      .default_upstream.url = $url
      | .sites = ((.sites // []) | map(select(.mode != "http_fallback")))
    ')"
    xray_agent_nginx_apply_reverse_proxy_update "${updated_json}"
}

xray_agent_nginx_register_site_upstream() {
    local input_upstream site_url host_header updated_json server_name
    read -r -p "请输入本机/自有网站后端地址[例 http://127.0.0.1:8080，回车取消]:" input_upstream
    [[ -n "${input_upstream}" ]] || {
        echoContent yellow " ---> 已取消"
        return 0
    }
    site_url="$(xray_agent_nginx_normalize_upstream_url "${input_upstream}")"
    if ! xray_agent_nginx_validate_upstream_url "${site_url}"; then
        echoContent red " ---> 后端地址不合法，示例: http://127.0.0.1:8080"
        return 0
    fi
    read -r -p "请输入转发 Host[回车使用 ${domain}]:" host_header
    host_header="${host_header:-${domain}}"
    if ! xray_agent_nginx_validate_host_header "${host_header}"; then
        echoContent red " ---> Host 不合法"
        return 0
    fi
    server_name="${domain:-default}"
    echoContent yellow "将把浏览器访问回落到 ${site_url}，Host=${host_header}"
    echoContent yellow "提示: 如果这是已有真实网站，建议让该后端返回与 ${domain} 对齐的内容和证书行为。"
    xray_agent_confirm_action "确认继续？" "y" || return 0
    updated_json="$(xray_agent_nginx_reverse_proxy_json | jq --arg server "${server_name}" --arg url "${site_url}" --arg host "${host_header}" '
      .sites = ((.sites // []) | map(select(.mode != "http_fallback" or .server_name != $server)) + [{
        server_name:$server,
        mode:"http_fallback",
        upstream:$url,
        host:$host,
        enabled:true
      }])
    ')"
    xray_agent_nginx_apply_reverse_proxy_update "${updated_json}"
}

xray_agent_nginx_add_stream_https_backend() {
    local server_name target updated_json stream_count proxy_protocol_choice proxy_protocol_status
    if ! xray_agent_nginx_frontdoor_enabled; then
        echoContent yellow " ---> 当前未检测到 443 前置 stream 配置；将先登记后端，启用前置时再参与分流。"
    fi
    read -r -p "请输入需要透传的站点 SNI[例 www.example.com，回车取消]:" server_name
    [[ -n "${server_name}" ]] || {
        echoContent yellow " ---> 已取消"
        return 0
    }
    if ! xray_agent_cert_domain_valid "${server_name}"; then
        echoContent red " ---> 域名不合法"
        return 0
    fi
    read -r -p "请输入该站点后端地址[例 127.0.0.1:8443]:" target
    if ! xray_agent_nginx_validate_stream_target "${target}"; then
        echoContent red " ---> 后端地址不合法"
        return 0
    fi
    echoContent yellow "请选择该 HTTPS 后端的 PROXY protocol 支持状态:"
    echoContent yellow "1. supported（已确认支持/监听 proxy_protocol）"
    echoContent yellow "2. unsupported（确认不支持）"
    echoContent yellow "3. unknown（未知，默认按不安全处理）"
    read -r -p "请输入[默认3]:" proxy_protocol_choice
    case "${proxy_protocol_choice:-3}" in
        1) proxy_protocol_status="supported" ;;
        2) proxy_protocol_status="unsupported" ;;
        *) proxy_protocol_status="unknown" ;;
    esac
    if [[ "${proxy_protocol_status}" != "supported" ]]; then
        echoContent yellow "提示: 只要存在 unknown/unsupported HTTPS 后端，auto 会推荐关闭全局前置 PROXY。"
    fi
    xray_agent_confirm_action "确认登记该 HTTPS 后端？" "y" || return 0
    updated_json="$(xray_agent_nginx_reverse_proxy_json | jq --arg server "${server_name}" --arg target "${target}" --arg proxy_protocol "${proxy_protocol_status}" '
        .sites = ((.sites // []) | map(select(.mode != "stream_tls" or (.server_name|ascii_downcase) != ($server|ascii_downcase))) + [{
            server_name:$server,
            mode:"stream_tls",
            upstream:$target,
            proxy_protocol:$proxy_protocol,
            enabled:true
        }])
    ')"
    xray_agent_nginx_apply_reverse_proxy_update "${updated_json}" || return 1
    stream_count="$(xray_agent_nginx_stream_backend_count)"
    echoContent yellow " ---> 高级 HTTPS 透传后端数量: ${stream_count}"
}

xray_agent_nginx_remove_stream_https_backend() {
    local proxy_json count selected_index selected_server updated_json
    proxy_json="$(xray_agent_nginx_reverse_proxy_json)" || return 1
    count="$(printf '%s\n' "${proxy_json}" | jq -r '[.sites[]? | select(.enabled == true and .mode == "stream_tls")] | length')"
    if [[ "${count}" == "0" ]]; then
        echoContent yellow " ---> 暂无高级 HTTPS 透传后端"
        return 0
    fi
    printf '%s\n' "${proxy_json}" | jq -r '.sites[]? | select(.enabled == true and .mode == "stream_tls") | "\(.server_name) -> \(.upstream) proxy_protocol=\(.proxy_protocol)"' | awk '{print NR"."$0}'
    read -r -p "请输入要删除的编号:" selected_index
    if ! [[ "${selected_index}" =~ ^[0-9]+$ ]] || [[ "${selected_index}" -lt 1 || "${selected_index}" -gt "${count}" ]]; then
        echoContent red " ---> 选择错误"
        return 0
    fi
    selected_server="$(printf '%s\n' "${proxy_json}" | jq -r --argjson idx "$((selected_index - 1))" '[.sites[]? | select(.enabled == true and .mode == "stream_tls")][$idx].server_name')"
    xray_agent_confirm_action "确认删除 HTTPS 后端 ${selected_server}？" "n" || return 0
    updated_json="$(printf '%s\n' "${proxy_json}" | jq --arg server "${selected_server}" '.sites = ((.sites // []) | map(select(.mode != "stream_tls" or .server_name != $server)))')"
    xray_agent_nginx_apply_reverse_proxy_update "${updated_json}"
}

xray_agent_nginx_print_proxy_protocol_affected() {
    local configfile tag raw_accept sock_accept
    echoContent skyBlue "-------------------------受影响后端-----------------------------"
    while IFS= read -r configfile; do
        [[ -f "${configfile}" ]] || continue
        tag="$(jq -r '.inbounds[0].tag // empty' "${configfile}" 2>/dev/null | tr -d '\r')"
        raw_accept="$(jq -r '.inbounds[0].streamSettings.rawSettings.acceptProxyProtocol // false' "${configfile}" 2>/dev/null | tr -d '\r')"
        sock_accept="$(jq -r '.inbounds[0].streamSettings.sockopt.acceptProxyProtocol // false' "${configfile}" 2>/dev/null | tr -d '\r')"
        echoContent yellow "Xray: ${configfile##*/} tag=${tag:-无} raw=${raw_accept} sockopt=${sock_accept}"
    done < <(xray_agent_nginx_xray_frontdoor_config_files)
    xray_agent_nginx_reverse_proxy_json | jq -r '
      .sites[]?
      | select(.enabled == true and .mode == "stream_tls")
      | "HTTPS透传: \(.server_name) -> \(.upstream) proxy_protocol=\(.proxy_protocol)"' |
        while IFS= read -r line; do echoContent yellow "${line}"; done
}

xray_agent_nginx_preflight_guide() {
    xray_agent_nginx_print_proxy_protocol_preflight
    echoContent skyBlue "-------------------------接入建议-----------------------------"
    echoContent yellow "检测到宝塔、1Panel 或 OpenResty 时不自动管理 Nginx。可保留网站并选用独立端口和 DNS-01，或自行迁移后复检。"
    echoContent yellow "已有真实网站建议迁移到本机 HTTP 后端地址，例如 http://127.0.0.1:8080，再在本菜单注册为浏览器回落站点。"
    echoContent yellow "HTTPS SNI 透传后端只有在确认支持 PROXY protocol 时，才适合把全局前置 PROXY 开启。"
}

xray_agent_nginx_switch_frontdoor_proxy_protocol() {
    local selected_mode current_mode result_json updated_json
    result_json="$(xray_agent_nginx_resolved_proxy_protocol_json)"
    current_mode="$(printf '%s\n' "${result_json}" | jq -r '.configured')"
    xray_agent_nginx_print_proxy_protocol_preflight
    xray_agent_nginx_print_proxy_protocol_affected
    echoContent yellow "可选模式: auto / on / off"
    read -r -p "请输入新的前置 PROXY 模式[回车保持 ${current_mode}]:" selected_mode
    selected_mode="${selected_mode:-${current_mode}}"
    case "${selected_mode}" in
        auto | on | off) ;;
        *)
            echoContent red " ---> 模式不合法"
            return 0
            ;;
    esac
    result_json="$(xray_agent_nginx_resolved_proxy_protocol_json "$selected_mode")" || return 1
    echoContent yellow "将设置前置 PROXY: ${selected_mode}，预计模式: $(printf '%s\n' "${result_json}" | jq -r '.resolved')"
    xray_agent_confirm_action "确认同步重渲染 Nginx stream 和 Xray 协议入口？" "y" || return 0
    updated_json="$(xray_agent_nginx_reverse_proxy_json | jq --arg mode "${selected_mode}" '
      .frontdoor.proxy_protocol = $mode
      | .frontdoor.last_reason = "menu"
    ')"
    xray_agent_nginx_apply_reverse_proxy_update "${updated_json}"
}

xray_agent_nginx_status() {
    xray_agent_blank
    echoContent skyBlue "-------------------------网站/反代状态-----------------------"
    echoContent yellow "$(xray_agent_nginx_status_line)"
    echoContent yellow "Nginx配置目录: ${nginxConfigPath}"
    echoContent yellow "前置stream: $(xray_agent_nginx_frontdoor_enabled && printf '已配置' || printf '未配置')"
    if [[ -f "$(xray_agent_nginx_reverse_proxy_file)" ]]; then
        echoContent yellow "反代注册文件: $(xray_agent_nginx_reverse_proxy_file)"
    else
        echoContent yellow "反代注册文件: 未创建"
    fi
    xray_agent_nginx_print_proxy_protocol_preflight
    xray_agent_nginx_reverse_proxy_json | jq -r '
      .sites[]?
      | select(.enabled == true)
      | if .mode == "http_fallback" then
          "HTTP 回落: \(.server_name) -> \(.upstream) Host=\(.host)"
        else
          "高级 HTTPS 透传: \(.server_name) -> \(.upstream) proxy_protocol=\(.proxy_protocol)"
        end' | while IFS= read -r line; do echoContent yellow "${line}"; done
}

xray_agent_nginx_manage_menu() {
    if [[ "${coreInstallType}" != "1" ]] && [[ "${coreInstallType}" != "3" ]]; then
        xray_agent_error " ---> 未安装，请使用脚本安装"
    fi
    local selected_item
    xray_agent_tool_status_header "网站/反代管理"
    xray_agent_nginx_status
    echoContent red "=============================================================="
    echoContent yellow "1.查看网站/反代状态"
    echoContent yellow "2.注册本机/自有网站后端"
    echoContent yellow "3.修改外部回落站点"
    echoContent yellow "4.添加高级 HTTPS SNI 透传后端"
    echoContent yellow "5.删除高级 HTTPS SNI 透传后端"
    echoContent yellow "6.测试并重载 Nginx"
    echoContent yellow "7.检测现有网站/面板接入建议"
    echoContent yellow "8.切换前置 PROXY 模式"
    echoContent red "=============================================================="
    read -r -p "请输入:" selected_item
    case "${selected_item}" in
        1) xray_agent_nginx_status ;;
        2) xray_agent_nginx_register_site_upstream ;;
        3) xray_agent_nginx_update_default_upstream ;;
        4) xray_agent_nginx_add_stream_https_backend ;;
        5) xray_agent_nginx_remove_stream_https_backend ;;
        6) xray_agent_nginx_apply_reverse_proxy_update ;;
        7) xray_agent_nginx_preflight_guide ;;
        8) xray_agent_nginx_switch_frontdoor_proxy_protocol ;;
        *) echoContent red " ---> 选择错误" ;;
    esac
}

updateNginxBlog() {
    xray_agent_nginx_manage_menu "$@"
}
