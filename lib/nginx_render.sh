#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_nginx_write_site() (
    local name="$1" content digest candidate
    set -o pipefail
    content="$(xray_agent_render_template_stdout "$XRAY_AGENT_TEMPLATE_DIR/nginx/$name.tpl")" || return 1
    digest="$(printf '%s\n' "$content" | sha256sum)" || return 1
    xray_agent_nginx_check_targets || return 1
    candidate="$(mktemp "${nginxConfigPath}.site.XXXXXX")" || return 1
    trap 'rm -f -- "$candidate"' EXIT
    printf '# xray-agent %s %s\n%s\n' "$name" "${digest%% *}" "$content" >"$candidate" || return 1
    mv -fT -- "$candidate" "${nginxConfigPath}$name"
)

xray_agent_render_nginx_alone_conf() {
    local mode="$1" tls_file
    tls_file="$(xray_agent_tls_inbound_file)"
    local upstream_url="https://huggingface.co"
    local host_header tls_name
    upstream_url="$(xray_agent_nginx_active_upstream_url "${upstream_url}")" || return 1
    host_header="$(xray_agent_nginx_active_host_header "${upstream_url}")"
    tls_name="$(xray_agent_nginx_active_tls_name "${upstream_url}" "${host_header}")"
    if ! xray_agent_cert_domain_valid "$domain" || ! xray_agent_validate_path_segment "$path" ||
        ! xray_agent_nginx_validate_upstream_url "$upstream_url" ||
        { [[ "$host_header" != '$proxy_host' ]] && ! xray_agent_nginx_validate_host_header "$host_header"; }; then
        echoContent red " ---> Nginx 域名、路径或回落站点配置无效。" >&2
        return 1
    fi
    export NGINX_HTTPS_VERIFY=""
    if [[ "$upstream_url" == https://* ]]; then
        local bundle
        for bundle in "${SSL_CERT_FILE:-}" /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
            [[ "$bundle" == /* && -s "$bundle" && -f "$bundle" ]] && break
        done
        if [[ ! -f "$bundle" || ! -s "$bundle" || ! "$bundle" =~ ^/[a-zA-Z0-9_./+-]+$ ]]; then
            echoContent red " ---> HTTPS 回落需要可读取的系统 CA 证书包，请检查 ca-certificates。" >&2
            return 1
        fi
        NGINX_HTTPS_VERIFY="proxy_ssl_trusted_certificate $bundle;
        proxy_ssl_verify on;
        proxy_ssl_verify_depth 4;"
    fi
    local nginx_version
    nginx_version="$(nginx -v 2>&1)" || return 1
    export NGINX_HTTP_PORT="$(xray_agent_loopback_endpoint 31300) so_keepalive=on"
    export NGINX_HTTP2_DIRECTIVE=
    if [[ "${nginx_version}" =~ /([0-9]+\.[0-9]+\.[0-9]+) ]] && xray_agent_version_ge "${BASH_REMATCH[1]}" 1.25.1; then
        NGINX_HTTP2_DIRECTIVE="http2 on;"
    else
        NGINX_HTTP_PORT+=" http2"
    fi
    if [[ "${mode}" == install ]] || {
        [[ -f "${tls_file}" ]] && jq -e 'any(.inbounds[0].settings.fallbacks[]?;
            (.dest | tostring | endswith(":31300")) and .xver == 1)' "${tls_file}" >/dev/null
    }; then
        NGINX_HTTP_PORT+=" proxy_protocol"
    fi
    export NGINX_XHTTP_GRPC_TARGET="$(xray_agent_loopback_endpoint 31305)"
    export SERVER_NAME="${domain}"
    export UPSTREAM_URL="${upstream_url}"
    export UPSTREAM_HOST_HEADER="${host_header}"
    export UPSTREAM_TLS_NAME="${tls_name}"
    export NGINX_XHTTP_PATH="/${path}"
    export NGINX_CLIENT_HEADER_TIMEOUT="30s"
    export NGINX_CLIENT_BODY_TIMEOUT="1h"
    export NGINX_KEEPALIVE_TIMEOUT="75s"
    export NGINX_GRPC_TIMEOUT="1h"
    export NGINX_PROXY_CONNECT_TIMEOUT="10s"
    export NGINX_PROXY_TIMEOUT="60s"
    export XRAY_DOLLAR='$'
    xray_agent_nginx_write_site alone.conf
}

xray_agent_nginx_capability_summary() {
    command -v nginx >/dev/null 2>&1 || return 0
    local nginx_build
    nginx_build="$(nginx -V 2>&1 || true)"
    if [[ "${nginx_build}" != *"--with-http_v2_module"* ]]; then
        echoContent yellow " ---> Nginx 未显式编译 http_v2_module，XHTTP/gRPC 转发可能不可用。"
    fi
    if [[ "${nginx_build}" != *"--with-stream"* ]]; then
        echoContent yellow " ---> Nginx 未显式编译 stream 模块，443 共用分流可能不可用。"
    fi
    if [[ "${nginx_build}" != *"--with-stream_ssl_preread_module"* ]]; then
        echoContent yellow " ---> Nginx 未显式编译 stream_ssl_preread_module，Reality/TLS SNI 分流可能不可用。"
    fi
}

xray_agent_nginx_test_config() (
    local config markers
    set -o pipefail
    if ! command -v nginx >/dev/null 2>&1; then
        [[ ! -e "${nginxConfigPath}alone.conf" && ! -e "${nginxConfigPath}alone.stream" ]] && return 0
        echoContent red " ---> 找不到 Nginx，无法检查入口配置。" >&2
        return 1
    fi
    if ! markers="$(nginx -T | awk -v stream="${nginxConfigPath}alone.stream" -v http="${nginxConfigPath}alone.conf" '
        /^# configuration file / {
            print
            sub(/^# configuration file /, "")
            sub(/:$/, "")
            file = $0
            pending = ""
            next
        }
        {
            sub(/#.*/, "")
            if ($0 ~ /^[[:space:]]*$/) next
            line = pending $0
            pending = (line ~ /(^|[;{[:space:]])listen[[:space:]]*$/ ? "listen " : "")
            if (file != stream && line ~ /(^|[;{[:space:]])listen[[:space:]]+([^;[:space:]]*:)?443([;[:space:]]|$)/) other443 = 1
            if (file != http && line ~ /(^|[;{[:space:]])listen[[:space:]]+([^;[:space:]]*:)?31300([;[:space:]]|$)/) other31300 = 1
        }
        END {
            if (other443) print "other443"
            if (other31300) print "other31300"
        }
    ')"; then
        echoContent red " ---> Nginx 配置检查失败，请检查模块版本、http_v2/grpc、stream 和 ssl_preread。" >&2
        echoContent yellow " ---> 若出现 module version ... instead of ...，请安装与 Nginx 匹配的动态模块。" >&2
        return 1
    fi
    if { [[ -f "${nginxConfigPath}alone.stream" ]] && grep -Fxq other443 <<<"$markers"; } ||
        { [[ -f "${nginxConfigPath}alone.conf" ]] && grep -Fxq other31300 <<<"$markers"; }; then
        echoContent red " ---> 其他 Nginx 配置也声明了本项目需要的 443 或 31300，拒绝重载。请先检查 nginx -T。" >&2
        return 1
    fi
    for config in "${nginxConfigPath}"alone.{conf,stream}; do
        [[ -f "$config" ]] || continue
        if ! grep -Fxq "# configuration file $config:" <<<"$markers"; then
            echoContent red " ---> nginx -T 未加载 $config。请在 http 内包含 *.conf；在 nginx.conf 顶层（http 外）使用 include ${nginxConfigPath}alone.strea[m];，避免重复 stream 块。" >&2
            return 1
        fi
    done
)

xray_agent_nginx_remove_managed() (
    local file stage committed=false
    xray_agent_nginx_has_managed_site || return 0
    xray_agent_nginx_require_control || return 1
    stage="$(mktemp -d "${nginxConfigPath}.remove.XXXXXX")" || return 1
    trap 'exit 1' INT TERM HUP
    trap '
        if [[ "$committed" != true ]]; then
            for file in "$stage"/alone.{conf,stream}; do
                [[ -f "$file" ]] || continue
                mv -n -- "$file" "$nginxConfigPath" || exit 1
            done
            rmdir -- "$stage" || exit 1
        fi
    ' EXIT
    for file in "${nginxConfigPath}"alone.{conf,stream}; do
        [[ -f "$file" ]] || continue
        mv -- "$file" "$stage/" || return 1
    done
    xray_agent_nginx_test_config || return 1
    if systemctl is-active --quiet nginx.service; then
        systemctl reload nginx.service || return 1
    fi
    committed=true
    rm -rf -- "$stage"
)

xray_agent_nginx_activate() {
    local action=start
    if systemctl is-active --quiet nginx.service; then action=reload; fi
    nginx_touched=true
    systemctl "$action" nginx.service && systemctl is-active --quiet nginx.service
}

xray_agent_nginx_prepare_frontdoor() {
    local updated_json="$1"
    local accept_proxy_protocol=false
    if [[ -n "${updated_json}" ]]; then
        xray_agent_nginx_save_reverse_proxy_json "${updated_json}" || return 1
    fi
    xray_agent_render_nginx_alone_conf current || return 1
    if xray_agent_nginx_frontdoor_enabled; then
        xray_agent_render_nginx_stream_conf y || return 1
        accept_proxy_protocol="$XRAY_AGENT_FRONTDOOR_PROXY_PROTOCOL"
    fi
    xray_agent_nginx_test_config || return 1
    xray_agent_nginx_sync_xray_proxy_protocol "${accept_proxy_protocol}" || return 1
    xray_agent_xray_config_test
}

xray_agent_nginx_apply_reverse_proxy_update() (
    local backup_dir configfile failed=false committed=false
    local nginx_state xray_state nginx_attempted=false xray_attempted=false
    local -a configs inbounds
    umask 077
    xray_agent_runtime_lock -x || return 1
    xray_agent_nginx_require_control || return 1
    if xray_agent_nginx_frontdoor_enabled; then
        xray_agent_nginx_confirm_frontdoor_takeover || return 1
    fi
    if ! xray_agent_xray_binary_ready; then
        echoContent red " ---> 缺少 Xray 核心，不能校验入口配置。" >&2
        return 1
    fi
    xray_agent_nginx_reverse_proxy_json >/dev/null || return 1
    mapfile -t inbounds < <(xray_agent_nginx_xray_frontdoor_config_files)
    configs=("${inbounds[@]}" "${nginxConfigPath}"alone.{conf,stream} "$(xray_agent_nginx_reverse_proxy_file)")
    backup_dir="$(mktemp -d)" || return 1
    for configfile in "${configs[@]}"; do
        if [[ -e "$configfile.tmp" || -L "$configfile.tmp" ]]; then
            echoContent red " ---> 请先检查未完成的写入：$configfile.tmp" >&2
            rm -rf -- "$backup_dir"
            return 1
        fi
        if [[ -L "$configfile" || ( -e "$configfile" && ! -f "$configfile" ) ]] ||
            ! xray_agent_backup_copy_abs_path "$configfile" "$backup_dir"; then
            rm -rf -- "$backup_dir"
            return 1
        fi
    done
    trap 'exit 1' INT TERM HUP
    trap '
        trap "" INT TERM HUP
        if [[ "$committed" != true ]]; then
            echoContent red " ---> 入口更新失败，正在恢复 Nginx 和 Xray 配置。" >&2
            for configfile in "${configs[@]}"; do
                if [[ -f "$backup_dir$configfile" ]]; then
                    cp -pT --remove-destination -- "$backup_dir$configfile" "$configfile" || failed=true
                else
                    rm -f -- "$configfile" || failed=true
                fi
            done
            if [[ "$failed" == false ]]; then
                if [[ "$nginx_attempted" == true ]]; then
                    if [[ "$nginx_state" == active ]]; then
                        xray_agent_nginx_activate || failed=true
                    else
                        systemctl stop nginx.service || failed=true
                    fi
                fi
                if [[ "$xray_attempted" == true ]]; then
                    xray_agent_restart_xray_verified {runtime_lock_fd}<&- || failed=true
                fi
            fi
        fi
        if [[ "$failed" == true ]]; then
            echoContent red " ---> 恢复不完整，请检查 $backup_dir" >&2
            exit 1
        fi
        rm -rf -- "$backup_dir"
    ' EXIT
    xray_agent_nginx_prepare_frontdoor "${1:-}" || return 1
    nginx_state="$(systemctl show -p ActiveState --value nginx.service)" || return 1
    [[ "$nginx_state" == active || "$nginx_state" == inactive || "$nginx_state" == failed ]] || return 1
    nginx_attempted=true
    xray_agent_nginx_activate || return 1
    for configfile in "${inbounds[@]}"; do
        [[ -f "$configfile" ]] || continue
        cmp -s "$configfile" "$backup_dir$configfile" && continue
        xray_state="$(systemctl show -p ActiveState --value xray.service)" || return 1
        case "$xray_state" in
            active)
                xray_attempted=true
                xray_agent_restart_xray_verified {runtime_lock_fd}<&- || return 1 ;;
            inactive | failed) ;;
            *) return 1 ;;
        esac
        break
    done
    committed=true
)

xray_agent_nginx_xray_frontdoor_config_files() {
    xray_agent_tls_inbound_file
    xray_agent_reality_inbound_file
}

xray_agent_nginx_sync_xray_proxy_protocol() {
    local accept_proxy_protocol="${1:-false}"
    local configfile updated
    [[ "${accept_proxy_protocol}" == "true" ]] || accept_proxy_protocol="false"
    local frontdoor=n
    if xray_agent_nginx_frontdoor_enabled; then frontdoor=y; fi
    xray_agent_export_xray_network_template_vars "$accept_proxy_protocol" "$frontdoor"
    while IFS= read -r configfile; do
        [[ -f "${configfile}" ]] || continue
        updated="$(jq -c '
          . as $before
          | if .inbounds[0] == null then error("missing frontdoor inbound")
          elif $frontdoor == "y" or $acceptProxyProtocol or .inbounds[0].streamSettings.sockopt.acceptProxyProtocol
            or .inbounds[0].streamSettings.rawSettings.acceptProxyProtocol
          then .inbounds[0].listen = $listen else . end
          | .inbounds[0].streamSettings = (
            (.inbounds[0].streamSettings // {})
            | .rawSettings = ((.rawSettings // {}) + {acceptProxyProtocol:$acceptProxyProtocol})
            | .sockopt = ((.sockopt // {}) + {acceptProxyProtocol:$acceptProxyProtocol})
          )
          | select(. != $before)
        ' --arg frontdoor "$frontdoor" --argjson acceptProxyProtocol "$accept_proxy_protocol" \
            --arg listen "$XRAY_PUBLIC_LISTEN_ADDRESS" "$configfile")" || return 1
        [[ -n "$updated" ]] || continue
        xray_agent_json_write "$configfile" "$updated" || return 1
    done < <(xray_agent_nginx_xray_frontdoor_config_files)
}

xray_agent_render_nginx_stream_conf() {
    XRAY_AGENT_FRONTDOOR_PROXY_PROTOCOL=false
    if [[ "$1" != y ]]; then
        xray_agent_nginx_check_targets || return 1
        rm -f -- "${nginxConfigPath}alone.stream"
        return
    fi
    local proxy_json server_name target backend_name stream_index=0
    local -a names
    local -A routes
    xray_agent_cert_domain_valid "$domain" && xray_agent_nginx_validate_stream_target "127.0.0.1:$Port" || {
        echoContent red " ---> 共用 443 需要有效的 TLS 域名和非 443 后端端口。" >&2
        return 1
    }
    routes["${domain,,}"]=vision_backend
    export NGINX_STREAM_SERVER_NAME_MAP="        $domain vision_backend;"
    export NGINX_STREAM_EXTRA_UPSTREAMS=""
    if [[ -n "${RealityPort:-}${RealityServerNames:-}" ]]; then
        [[ -n "$RealityServerNames" && "$RealityPort" != "$Port" ]] &&
            xray_agent_nginx_validate_stream_target "127.0.0.1:$RealityPort" || return 1
        IFS=, read -ra names <<<"${RealityServerNames//\"/}"
        for server_name in "${names[@]}"; do
            if ! xray_agent_cert_domain_valid "$server_name" || [[ -n "${routes[${server_name,,}]:-}" ]]; then
                echoContent red " ---> 443 分流的 REALITY SNI 无效或重复：$server_name" >&2
                return 1
            fi
            routes["${server_name,,}"]=reality_backend
            NGINX_STREAM_SERVER_NAME_MAP+=$'\n'"        $server_name reality_backend;"
        done
        NGINX_STREAM_EXTRA_UPSTREAMS="    upstream reality_backend { server $(xray_agent_loopback_endpoint "$RealityPort"); }"
    fi
    proxy_json="$(xray_agent_nginx_reverse_proxy_json)" || return 1
    while IFS='|' read -r server_name target; do
        if ! xray_agent_cert_domain_valid "$server_name" || ! xray_agent_nginx_validate_stream_target "$target" ||
            [[ -n "${routes[${server_name,,}]:-}" ]]; then
            echoContent red " ---> HTTPS 透传后端地址无效或 SNI 冲突：$server_name" >&2
            return 1
        fi
        stream_index=$((stream_index + 1))
        backend_name="stream_https_backend_$stream_index"
        routes["${server_name,,}"]="$backend_name"
        NGINX_STREAM_SERVER_NAME_MAP+=$'\n'"        $server_name $backend_name;"
        NGINX_STREAM_EXTRA_UPSTREAMS+=$'\n'"    upstream $backend_name { server $target; }"
    done < <(jq -r '.sites[] | select(.enabled and .mode == "stream_tls") | "\(.server_name)|\(.upstream)"' <<<"$proxy_json")
    export NGINX_STREAM_VISION_TARGET="$(xray_agent_loopback_endpoint "$Port")"
    export NGINX_STREAM_PROXY_PROTOCOL_DIRECTIVE=""
    XRAY_AGENT_FRONTDOOR_PROXY_PROTOCOL="$(xray_agent_nginx_resolved_proxy_protocol_bool)" || return 1
    if [[ "$XRAY_AGENT_FRONTDOOR_PROXY_PROTOCOL" == true ]]; then
        NGINX_STREAM_PROXY_PROTOCOL_DIRECTIVE="        proxy_protocol on;"
    fi
    export NGINX_STREAM_LISTEN_DIRECTIVES
    NGINX_STREAM_LISTEN_DIRECTIVES="$(xray_agent_nginx_stream_listen_directives 443)" || return 1
    export XRAY_DOLLAR='$'
    xray_agent_nginx_write_site alone.stream
}
