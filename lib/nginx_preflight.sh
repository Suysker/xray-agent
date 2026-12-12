#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_nginx_script_stream_proxy_protocol_state() {
    local stream_file="${nginxConfigPath:-/etc/nginx/conf.d/}alone.stream"
    if ! xray_agent_nginx_frontdoor_enabled; then
        printf 'absent\n'
    elif grep -Eq '^[[:space:]]*proxy_protocol[[:space:]]+on[[:space:]]*;' "${stream_file}"; then
        printf 'on\n'
    else
        printf 'off\n'
    fi
}

xray_agent_nginx_scan_dirs() {
    if [[ -n "${XRAY_AGENT_NGINX_SCAN_DIRS:-}" ]]; then
        printf '%s\n' "${XRAY_AGENT_NGINX_SCAN_DIRS}" | tr ':' '\n' | sed '/^$/d'
        return 0
    fi
    printf '%s\n' \
        "${nginxConfigPath:-/etc/nginx/conf.d/}" \
        /etc/nginx/conf.d \
        /etc/nginx/sites-enabled \
        /etc/nginx/sites-available \
        /etc/openresty/conf.d \
        /usr/local/openresty/nginx/conf \
        /usr/local/openresty/nginx/conf/conf.d \
        /www/server/panel/vhost/nginx \
        /www/server/nginx/conf \
        /opt/1panel/apps/openresty/openresty/conf \
        /opt/1panel/apps/openresty/openresty/conf/conf.d \
        /opt/1panel/apps/openresty/openresty/www/sites \
        /etc/caddy \
        /etc/apache2/sites-enabled \
        /etc/apache2/sites-available \
        /etc/httpd/conf.d
}

xray_agent_nginx_config_files() {
    local scan_dir
    while IFS= read -r scan_dir; do
        [[ -n "${scan_dir}" && -d "${scan_dir}" ]] || continue
        find "${scan_dir}" -maxdepth 4 -type f \( -name "*.conf" -o -name "Caddyfile" -o -name "*.caddy" \) 2>/dev/null
    done < <(xray_agent_nginx_scan_dirs) | awk '!seen[$0]++'
}

xray_agent_nginx_is_script_config_file() {
    local config_file="$1"
    [[ "${config_file}" == "${nginxConfigPath:-/etc/nginx/conf.d/}alone.conf" ||
        "${config_file}" == "${nginxConfigPath:-/etc/nginx/conf.d/}alone.stream" ]] &&
        xray_agent_nginx_owned "$config_file"
}

xray_agent_nginx_file_has_proxy_protocol_listen() {
    local config_file="$1"
    awk '
      {
        sub(/#.*/, "")
        line = tolower($0)
      }
      line ~ /^[[:space:]]*listen[[:space:]]+([^;[:space:]]*:)?443([;[:space:]]|$)/ {
        if (line !~ /[[:space:]]proxy_protocol([;[:space:]]|$)/) unsafe = 1
        found = 1
      }
      END { exit !(found && !unsafe) }
    ' "$config_file"
}

xray_agent_nginx_file_has_https_listen() {
    local config_file="$1"
    grep -Eiq '^[[:space:]]*listen[[:space:]]+443([^0-9]|$)|^[[:space:]]*listen[[:space:]][^;#]*[^0-9]443([^0-9]|$)|<VirtualHost[[:space:]][^>]*:443|^[^#]*:443[[:space:]]*\{' "${config_file}"
}

xray_agent_nginx_matching_config_files() {
    local mode="$1"
    local config_file
    while IFS= read -r config_file; do
        [[ -n "${config_file}" && -r "${config_file}" ]] || continue
        xray_agent_nginx_is_script_config_file "${config_file}" && continue
        case "${mode}" in
            proxy_protocol)
                xray_agent_nginx_file_has_proxy_protocol_listen "${config_file}" && printf '%s\n' "${config_file}"
                ;;
            https)
                xray_agent_nginx_file_has_https_listen "${config_file}" && printf '%s\n' "${config_file}"
                ;;
        esac
    done < <(xray_agent_nginx_config_files)
}

xray_agent_nginx_external_managers() {
    if [[ -d /www/server/panel || -d /www/server/nginx ]] || pgrep -x BT-Panel >/dev/null 2>&1; then
        printf '宝塔面板\n'
    fi
    if [[ -d /opt/1panel ]] || command -v 1pctl >/dev/null || command -v 1panel >/dev/null ||
        pgrep -x '1panel(-core|-agent)?' >/dev/null 2>&1; then
        printf '1Panel\n'
    fi
    if command -v openresty >/dev/null || [[ -d /usr/local/openresty || -d /etc/openresty ]]; then
        printf 'OpenResty\n'
    fi
}

xray_agent_nginx_owned() {
    local file="$1" header digest
    [[ -f "$file" && "$(realpath -e -- "$file")" == "$file" ]] || return 1
    [[ "$(stat -c %h -- "$file")" == 1 ]] || return 1
    {
        IFS= read -r header || return 1
        digest="$(sha256sum)" || return 1
    } <"$file"
    [[ "$header" == "# xray-agent ${file##*/} ${digest%% *}" ]]
}

xray_agent_nginx_has_managed_site() {
    xray_agent_nginx_owned "${nginxConfigPath}alone.conf" || xray_agent_nginx_owned "${nginxConfigPath}alone.stream"
}

xray_agent_nginx_check_targets() {
    local directory="${1:-$nginxConfigPath}" file
    if [[ -L "${directory%/}" || "$(realpath -m -- "$directory")" != "${directory%/}" ]]; then
        echoContent red " ---> Nginx 配置目录不是独立的真实路径：$directory" >&2
        return 1
    fi
    for file in "${directory}"alone.{conf,stream}; do
        [[ -e "$file" || -L "$file" ]] || continue
        if ! xray_agent_nginx_owned "$file"; then
            echoContent red " ---> $file 非托管、已被修改或是链接。请人工核对并移出冲突文件，不会自动覆盖。" >&2
            return 1
        fi
    done
}

xray_agent_nginx_require_control() {
    local managers
    managers="$(xray_agent_nginx_external_managers)"
    if [[ -n "$managers" ]]; then
        echoContent red " ---> 检测到 $managers，拒绝自动管理 Nginx。请保留面板站点，使用独立主机或不依赖 Nginx 的单独 REALITY 套餐及空闲端口。" >&2
        return 1
    fi
    xray_agent_nginx_check_targets || return 1
    if pgrep -x nginx >/dev/null 2>&1 && ! systemctl is-active --quiet nginx.service; then
        echoContent red " ---> 发现不由 nginx.service 管理的运行实例，拒绝操作。" >&2
        return 1
    fi
    if ! command -v nginx >/dev/null; then
        if [[ -e /etc/nginx || -L /etc/nginx ]] || systemctl is-active --quiet nginx.service; then
            echoContent red " ---> 已有 Nginx 环境，拒绝自动安装 Nginx。" >&2
            return 1
        fi
        local port
        for port in 80 443; do
            until xray_agent_tcp_port_free "$port"; do
                echoContent yellow " ---> 安装系统 Nginx 前需确认 TCP/$port 空闲。可取消并自行配置 Nginx，或改选独立 REALITY 套餐。"
                xray_agent_prompt_port_retry "$port" || return 1
            done
        done
    elif [[ ! -f "${nginxConfigPath}alone.conf" ]]; then
        xray_agent_confirm_danger "已有 Nginx。允许写入 ${nginxConfigPath}alone.* 并启动或重载整个 nginx.service（会加载所有站点待生效的修改）？" || return 1
    fi
}

xray_agent_nginx_detect_frontends_json() {
    {
        xray_agent_nginx_external_managers
        if command -v caddy >/dev/null || [[ -d /etc/caddy ]]; then printf 'Caddy\n'; fi
        if command -v apache2 >/dev/null || command -v httpd >/dev/null || [[ -d /etc/apache2 || -d /etc/httpd ]]; then
            printf 'Apache\n'
        fi
    } | jq -R -s 'split("\n") | map(select(length > 0))'
}

xray_agent_nginx_stream_site_stats_json() {
    xray_agent_nginx_reverse_proxy_json | jq -c '
      [.sites[]? | select(.enabled == true and .mode == "stream_tls")] as $stream
      | [.sites[]? | select(.enabled == true and .mode == "http_fallback")] as $http
      | {
          stream_total: ($stream | length),
          stream_supported: ($stream | map(select(.proxy_protocol == "supported")) | length),
          stream_unknown_or_unsupported: ($stream | map(select(.proxy_protocol != "supported")) | length),
          http_total: ($http | length)
        }'
}

xray_agent_nginx_preflight_json() {
    local proxy_json configured script_state port443_owner proxy_files https_files panels stats
    proxy_json="$(xray_agent_nginx_reverse_proxy_json)" || return 1
    configured="$(printf '%s\n' "${proxy_json}" | jq -r '.frontdoor.proxy_protocol // "auto"')"
    script_state="$(xray_agent_nginx_script_stream_proxy_protocol_state)"
    port443_owner="$(xray_agent_port_owner TCP 443 2>/dev/null || printf '未检测\n')"
    proxy_files="$(xray_agent_nginx_matching_config_files proxy_protocol | jq -R -s 'split("\n") | map(select(length > 0))')"
    https_files="$(xray_agent_nginx_matching_config_files https | jq -R -s 'split("\n") | map(select(length > 0))')"
    panels="$(xray_agent_nginx_detect_frontends_json)"
    stats="$(xray_agent_nginx_stream_site_stats_json)"
    jq -nc \
        --arg configured "${configured}" \
        --arg script_state "${script_state}" \
        --arg port443_owner "${port443_owner}" \
        --argjson proxy_files "${proxy_files}" \
        --argjson https_files "${https_files}" \
        --argjson panels "${panels}" \
        --argjson stats "${stats}" \
        '{
          configured:$configured,
          script_stream:$script_state,
          port443_owner:$port443_owner,
          proxy_protocol_config_files:$proxy_files,
          https_config_files:$https_files,
          detected_frontends:$panels,
          site_stats:$stats
        }'
}

xray_agent_nginx_proxy_protocol_recommendation_json() {
    local preflight_json
    preflight_json="$(xray_agent_nginx_preflight_json)" || return 1
    printf '%s\n' "${preflight_json}" | jq -c '
      . as $p
      | ($p.proxy_protocol_config_files | length) as $proxy_configs
      | ($p.https_config_files | length) as $https_configs
      | ($p.site_stats.stream_total // 0) as $stream_total
      | ($p.site_stats.stream_unknown_or_unsupported // 0) as $stream_unsafe
      | if $stream_unsafe > 0 then
          $p + {recommended:"off", source:"registered-site", reason:"已注册 HTTPS 后端未确认支持 PROXY protocol"}
        elif $https_configs > 0 and $https_configs == $proxy_configs then
          $p + {recommended:"on", source:"nginx-config", reason:"检测到的 HTTPS 配置均声明 PROXY protocol"}
        elif $stream_total > 0 and $https_configs == 0 then
          $p + {recommended:"on", source:"registered-site", reason:"已注册 HTTPS 后端全部声明支持 PROXY protocol，默认开启"}
        elif $stream_total == 0 and $https_configs == 0 then
          $p + {recommended:"on", source:"clean-or-http-fallback", reason:"未检测到普通 HTTPS 后端；纯净机或仅 HTTP 回落后端默认开启"}
        else
          $p + {recommended:"off", source:"https-unknown", reason:"检测到普通 HTTPS 后端或第三方面板站点，但无法确认支持 PROXY protocol，默认关闭"}
        end'
}

xray_agent_nginx_resolved_proxy_protocol_json() {
    local recommendation
    recommendation="$(xray_agent_nginx_proxy_protocol_recommendation_json)" || return 1
    jq -c --arg mode "${1:-}" '
      if $mode != "" then .configured = $mode else . end |
      if .configured == "on" then
        . + {resolved:"on", resolved_reason:"用户配置前置 PROXY=on"}
      elif .configured == "off" then
        . + {resolved:"off", resolved_reason:"用户配置前置 PROXY=off"}
      else
        . + {resolved:.recommended, resolved_reason:.reason}
      end' <<<"$recommendation"
}

xray_agent_nginx_resolved_proxy_protocol_mode() {
    xray_agent_nginx_resolved_proxy_protocol_json | jq -er '.resolved | select(.=="on" or .=="off")'
}

xray_agent_nginx_resolved_proxy_protocol_bool() {
    local mode
    mode="$(xray_agent_nginx_resolved_proxy_protocol_mode)" || return 1
    if [[ "$mode" == on ]]; then
        printf 'true\n'
    else
        printf 'false\n'
    fi
}

xray_agent_nginx_frontdoor_proxy_protocol() {
    xray_agent_nginx_resolved_proxy_protocol_json | jq -r '"\(.configured)->\(.resolved)"'
}

xray_agent_nginx_print_proxy_protocol_preflight() {
    local result_json
    result_json="$(xray_agent_nginx_resolved_proxy_protocol_json)"
    echoContent skyBlue "-------------------------443前置预检-----------------------------"
    echoContent yellow "TCP/443占用: $(printf '%s\n' "${result_json}" | jq -r '.port443_owner')"
    echoContent yellow "脚本 alone.stream: $(printf '%s\n' "${result_json}" | jq -r '.script_stream')"
    echoContent yellow "前置PROXY配置: $(printf '%s\n' "${result_json}" | jq -r '.configured')  推荐: $(printf '%s\n' "${result_json}" | jq -r '.recommended')  预计: $(printf '%s\n' "${result_json}" | jq -r '.resolved')"
    echoContent yellow "原因: $(printf '%s\n' "${result_json}" | jq -r '.resolved_reason')"
    printf '%s\n' "${result_json}" | jq -r '.site_stats | "已注册站点: HTTP 回落=\(.http_total) HTTPS透传=\(.stream_total) HTTPS未知/不支持=\(.stream_unknown_or_unsupported)"' |
        while IFS= read -r line; do echoContent yellow "${line}"; done
    printf '%s\n' "${result_json}" | jq -r '.detected_frontends[]?' |
        while IFS= read -r panel; do echoContent yellow "检测到第三方前端: ${panel}（只输出接入建议，不自动改配置）"; done
    printf '%s\n' "${result_json}" | jq -r '.https_config_files[]?' |
        while IFS= read -r config_file; do echoContent yellow "HTTPS配置: ${config_file}"; done
    if [[ "$(printf '%s\n' "${result_json}" | jq -r '.source')" == "https-unknown" ]]; then
        echoContent yellow "建议: 先把现有网站迁移到本机 HTTP 后端地址后在菜单注册，或确认 HTTPS 后端支持 PROXY protocol 后再开启。"
    fi
}

xray_agent_nginx_listener_master() {
    local listeners="$1" master row
    [[ -n "$listeners" ]] && systemctl is-active --quiet nginx.service || return 1
    master="$(systemctl show -p MainPID --value nginx.service)" || return 1
    [[ "$master" =~ ^[1-9][0-9]*$ ]] || return 1
    while IFS= read -r row; do
        [[ "$row" == *"pid=$master,"* ]] || return 1
    done <<<"$listeners"
    printf '%s\n' "$master"
}

xray_agent_nginx_confirm_frontdoor_takeover() {
    local listeners
    while true; do
        if listeners="$(ss -H -lntp 'sport = :443')"; then
            [[ -n "$listeners" ]] || return 0
            if xray_agent_nginx_owned "${nginxConfigPath}alone.stream" &&
                xray_agent_nginx_listener_master "$listeners" >/dev/null; then
                xray_agent_nginx_test_config
                return
            fi
        fi
        echoContent yellow " ---> 无法确认 TCP/443 空闲或归本项目前置管理。已有网站需先迁移到后端，脚本不会停站。"
        xray_agent_prompt_port_retry 443 || return 1
    done
}

xray_agent_nginx_frontdoor_prompt_default() {
    if xray_agent_tcp_port_free 443 && [[ "$(xray_agent_nginx_resolved_proxy_protocol_json | jq -r '.recommended')" == "on" ]]; then
        printf 'y\n'
    else
        printf 'n\n'
    fi
}

xray_agent_nginx_prompt_enable_frontdoor() {
    local prompt_title="$1"
    local default_answer
    default_answer="$(xray_agent_nginx_frontdoor_prompt_default)"
    echoContent yellow "${prompt_title}"
    xray_agent_prompt_yes_no "是否启用 443 前置？" "${default_answer}"
}
