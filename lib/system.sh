#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

mkdirTools() {
    mkdir -p /etc/xray-agent/tls
    mkdir -p /etc/xray-agent/xray/conf
    mkdir -p /etc/systemd/system/
}

xray_agent_write_nginx_apt_source() {
    local distro="$1"
    local codename="$2"
    printf 'deb http://nginx.org/packages/mainline/%s %s nginx\n' "${distro}" "${codename}" |
        sudo tee /etc/apt/sources.list.d/nginx.list >/dev/null 2>&1
}

xray_agent_write_nginx_apt_preferences() {
    {
        printf 'Package: *\n'
        printf 'Pin: origin nginx.org\n'
        printf 'Pin: release o=nginx\n'
        printf 'Pin-Priority: 900\n'
    } | sudo tee /etc/apt/preferences.d/99nginx >/dev/null 2>&1
}

xray_agent_write_nginx_yum_repo() {
    {
        printf '[nginx-stable]\n'
        printf 'name=nginx stable repo\n'
        printf 'baseurl=http://nginx.org/packages/centos/$releasever/$basearch/\n'
        printf 'gpgcheck=1\n'
        printf 'enabled=1\n'
        printf 'gpgkey=https://nginx.org/keys/nginx_signing.key\n'
        printf 'module_hotfixes=true\n\n'
        printf '[nginx-mainline]\n'
        printf 'name=nginx mainline repo\n'
        printf 'baseurl=http://nginx.org/packages/mainline/centos/$releasever/$basearch/\n'
        printf 'gpgcheck=1\n'
        printf 'enabled=0\n'
        printf 'gpgkey=https://nginx.org/keys/nginx_signing.key\n'
        printf 'module_hotfixes=true\n'
    } | sudo tee /etc/yum.repos.d/nginx.repo >/dev/null 2>&1
}

xray_agent_nginx_enable_stream_include() (
    local main="$1" directive="include ${nginxConfigPath}alone.strea[m];" candidate
    [[ -f "$main" && ! -L "$main" ]] || return 1
    if grep -Fxq "$directive" "$main"; then return 0; fi
    candidate="$(mktemp "${main}.XXXXXX")" || return 1
    trap 'rm -f -- "$candidate"' EXIT
    cp -p -- "$main" "$candidate" || return 1
    printf '\n%s\n' "$directive" >>"$candidate" || return 1
    nginx -t -c "$candidate" && mv -fT -- "$candidate" "$main"
)

xray_agent_nginx_disable_package_site() {
    local root="$1" site
    for site in "$root/conf.d/default.conf" "$root/sites-enabled/default"; do
        [[ -e "$site" || -L "$site" ]] || continue
        if [[ "$site" == */sites-enabled/default ]]; then
            [[ -L "$site" && "$(readlink -f "$site")" == "$root/sites-available/default" ]] || return 1
            unlink "$site" || return 1
        else
            [[ -f "$site" && ! -L "$site" && ! -e "$site.disabled" && ! -L "$site.disabled" ]] || return 1
            mv -T -- "$site" "$site.disabled" || return 1
        fi
    done
}

installNginxTools() {
    local attempt existing
    if [[ "$nginxConfigPath" != /etc/nginx/conf.d/ || -e /etc/nginx || -L /etc/nginx ]] ||
        ! xray_agent_nginx_require_control; then
        echoContent red " ---> 仅在没有既有 Nginx 配置时自动安装。" >&2
        return 1
    fi
    for existing in /etc/apt/sources.list.d/nginx.list /etc/apt/preferences.d/99nginx /etc/apt/trusted.gpg.d/nginx_signing.asc /etc/yum.repos.d/nginx.repo; do
        if [[ -e "$existing" || -L "$existing" ]]; then
            echoContent red " ---> 已有软件源配置 $existing，请自行安装 Nginx，不会覆盖。" >&2
            return 1
        fi
    done
    if [[ "$release" == debian || "$release" == ubuntu ]]; then
        sudo apt install gnupg2 ca-certificates lsb-release -y || return 1
        xray_agent_write_nginx_apt_source "$release" "$(lsb_release -cs)" || return 1
        xray_agent_write_nginx_apt_preferences || return 1
        curl -fsS -o /etc/apt/trusted.gpg.d/nginx_signing.asc https://nginx.org/keys/nginx_signing.key || return 1
        sudo apt update || return 1
    elif [[ "${release}" == "centos" ]]; then
        ${installType} yum-utils || return 1
        xray_agent_write_nginx_yum_repo || return 1
        sudo yum-config-manager --enable nginx-mainline || return 1
    fi
    xray_agent_nginx_require_control || return 1
    nginx_touched=true
    ${installType} nginx || return 1
    xray_agent_nginx_disable_package_site /etc/nginx || return 1
    xray_agent_nginx_enable_stream_include /etc/nginx/nginx.conf || return 1
    systemctl daemon-reload || return 1
    if systemctl is-active --quiet nginx.service; then
        systemctl reload nginx.service || return 1
        for attempt in {1..30}; do
            xray_agent_tcp_port_free 80 && break
            sleep .1
        done
    fi
    systemctl enable nginx
}

xray_agent_ensure_nginx_tools() {
    if ! command -v nginx >/dev/null 2>&1; then
        installNginxTools
    else
        local version
        version="$(nginx -v 2>&1)" || return 1
        if [[ ! "$version" =~ nginx/([0-9]+\.[0-9]+\.[0-9]+) ]] || ! xray_agent_version_ge "${BASH_REMATCH[1]}" 1.14.0; then
            echoContent red " ---> 无法确认现有 Nginx 支持 gRPC，请自行检查或升级，不会卸载已有服务。" >&2
            return 1
        fi
    fi
}

xray_agent_ensure_acme_tools() {
    [[ ! -x "$HOME/.acme.sh/acme.sh" ]] || return 0
    mkdir -p "${XRAY_AGENT_TLS_DIR}" || return 1
    if ! (set -o pipefail; curl -fsSL https://get.acme.sh | sh -s -- --no-cron) >>"${XRAY_AGENT_TLS_DIR}/acme.log" 2>&1 ||
        [[ ! -x "$HOME/.acme.sh/acme.sh" ]]; then
        echoContent red " ---> acme.sh 安装失败，请检查 ${XRAY_AGENT_TLS_DIR}/acme.log" >&2
        return 1
    fi
}

installTools() {
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : 安装工具"
    mkdirTools
    echoContent green " ---> 刷新软件源索引"
    if ! ${upgrade} >/etc/xray-agent/install.log 2>&1; then
        echoContent red " ---> 刷新失败，请检查包管理器和 /etc/xray-agent/install.log" >&2
        return 1
    fi
    if [[ "${release}" == "centos" ]]; then
        ${installType} epel-release >/dev/null 2>&1 || return 1
    fi
    declare -a tools=("wget" "curl" "openssl" "socat" "unzip" "tar" "cron" "jq" "ld" "lsb_release" "sudo" "lsof" "dig" "ip" "iptables" "ip6tables")
    for tool in "${tools[@]}"; do
        if ! command -v "${tool}" >/dev/null 2>&1; then
            if [[ "${tool}" == "cron" ]]; then
                if [[ "${release}" == "ubuntu" ]] || [[ "${release}" == "debian" ]]; then
                    ${installType} cron >/dev/null 2>&1
                else
                    ${installType} crontabs >/dev/null 2>&1
                fi
            elif [[ "${tool}" == "ld" ]]; then
                ${installType} binutils >/dev/null 2>&1
            elif [[ "${tool}" == "lsb_release" ]]; then
                ${installType} lsb-release >/dev/null 2>&1
            elif [[ "${tool}" == "dig" ]]; then
                if echo "${installType}" | grep -q -w "apt"; then
                    ${installType} dnsutils >/dev/null 2>&1
                else
                    ${installType} bind-utils >/dev/null 2>&1
                fi
            elif [[ "${tool}" == "ip" ]]; then
                if echo "${installType}" | grep -q -w "apt"; then
                    ${installType} iproute2 >/dev/null 2>&1
                else
                    ${installType} iproute >/dev/null 2>&1
                fi
            elif [[ "${tool}" == "iptables" || "${tool}" == "ip6tables" ]]; then
                ${installType} iptables >/dev/null 2>&1
            else
                ${installType} "${tool}" >/dev/null 2>&1
            fi || { echoContent red " ---> 安装依赖失败：$tool" >&2; return 1; }
        fi
    done

    if ! xray_agent_install_profile_has_protocol vless_reality_tcp; then
        xray_agent_ensure_nginx_tools || return 1
    else
        echoContent yellow " ---> 当前安装 profile 不需要 Nginx，跳过 Nginx 安装/版本检查"
    fi

    if ! command -v semanage >/dev/null 2>&1; then
        ${installType} bash-completion >/dev/null 2>&1
        if [[ "${centosVersion}" == "7" ]]; then
            policyCoreUtils="policycoreutils-python.x86_64"
        elif [[ "${centosVersion}" == "8" ]]; then
            policyCoreUtils="policycoreutils-python-utils-2.9-9.el8.noarch"
        fi
        if [[ -n "${policyCoreUtils}" ]]; then
            ${installType} "${policyCoreUtils}" >/dev/null 2>&1
        fi
        if command -v semanage >/dev/null 2>&1; then
            semanage port -a -t http_port_t -p tcp 31300
        fi
    fi

    command -v openssl >/dev/null
}

xray_agent_iptables_rule() {
    local action="$1" tool="$2" table="$3" status
    shift 3
    while true; do
        if "$tool" -t "$table" -C "$@" 2>/dev/null; then
            [[ "$action" == remove ]] || return 0
            "$tool" -t "$table" -D "$@" || return 1
        else
            status=$?
            [[ "$status" == 1 ]] || return "$status"
            break
        fi
    done
    case "$action" in
        check) return 1 ;;
        apply) "$tool" -t "$table" -I "$@" ;;
        remove) return 0 ;;
    esac
}

allowPort() {
    local port="$1" type="${2:-tcp}" tool status mode found=false
    local -a options
    if systemctl is-active --quiet netfilter-persistent; then
        for tool in iptables ip6tables; do
            command -v "$tool" >/dev/null || continue
            found=true
            xray_agent_iptables_rule apply "$tool" filter INPUT -p "$type" --dport "${port/-/:}" \
                -m comment --comment "allow $port(xray-agent)" -j ACCEPT || return 1
        done
        [[ "$found" == true ]] || return 1
        netfilter-persistent save
    elif systemctl is-active --quiet ufw; then
        status="$(LC_ALL=C ufw status)" || return 1
        if [[ "$status" == 'Status: inactive' ]]; then
            echoContent yellow " ---> UFW未启用，跳过防火墙放行"
            return 0
        fi
        [[ "$status" == 'Status: active'* ]] || return 1
        ufw allow "${port/-/:}/$type"
    elif systemctl is-active --quiet firewalld; then
        for mode in permanent runtime; do
            options=(--zone=public)
            if [[ "$mode" == permanent ]]; then options+=(--permanent); fi
            if firewall-cmd "${options[@]}" --query-port="$port/$type" >/dev/null; then
                continue
            else
                [[ $? == 1 ]] || return 1
            fi
            firewall-cmd "${options[@]}" --add-port="$port/$type" || return 1
        done
    else
        echoContent yellow " ---> 未检测到已启用防火墙，跳过$port/$type 放行"
    fi
}

xray_agent_xray_service_main_pid() {
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl show -p MainPID --value xray 2>/dev/null |
        awk '$1 ~ /^[0-9]+$/ && $1 != "0" {print $1; exit}'
}

xray_agent_process_is_xray() {
    local command_name="$1"
    local pid="${2:-}"
    local main_pid comm exe cmdline

    case "${command_name}" in
        xray | Xray)
            return 0
            ;;
    esac

    [[ "${pid}" =~ ^[0-9]+$ ]] || return 1

    main_pid="$(xray_agent_xray_service_main_pid || true)"
    if [[ -n "${main_pid}" && "${pid}" == "${main_pid}" ]]; then
        return 0
    fi

    comm="$(ps -p "${pid}" -o comm= 2>/dev/null | awk '{print $1; exit}')"
    case "${comm}" in
        xray | Xray)
            return 0
            ;;
    esac

    exe="$(readlink -f "/proc/${pid}/exe" 2>/dev/null || true)"
    case "${exe}" in
        */xray | */xray-agent/xray/xray)
            return 0
            ;;
    esac

    if [[ -r "/proc/${pid}/cmdline" ]]; then
        cmdline="$(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null || true)"
    else
        cmdline=
    fi
    case "${cmdline}" in
        *"/xray run "* | *"/xray/xray run "* | *"/etc/xray-agent/xray/xray "*)
            return 0
            ;;
    esac

    return 1
}

xray_agent_port_owner_label() {
    local command_name="$1"
    local pid="${2:-}"
    local user="${3:-}"
    command_name="${command_name:-process}"
    if [[ -n "${pid}" && -n "${user}" ]]; then
        printf '%s/%s/%s\n' "${command_name}" "${pid}" "${user}"
    elif [[ -n "${pid}" ]]; then
        printf '%s/%s\n' "${command_name}" "${pid}"
    else
        printf '%s\n' "${command_name}"
    fi
}

xray_agent_lsof_port_rows() {
    local protocol="$1"
    local port="$2"
    local lsof_output
    if ! command -v lsof >/dev/null 2>&1; then
        return 0
    fi

    if [[ "${protocol}" == "UDP" ]]; then
        lsof_output="$(lsof -nP -iUDP:"${port}" -F pcL 2>/dev/null || true)"
    else
        lsof_output="$(lsof -nP -iTCP:"${port}" -sTCP:LISTEN -F pcL 2>/dev/null || true)"
    fi

    if [[ "${lsof_output}" == p* || "${lsof_output}" == *$'\n'p* ]]; then
        awk '
            /^p/ {
                if (pid != "") {
                    print command_name "|" pid "|" user
                }
                pid = substr($0, 2)
                command_name = ""
                user = ""
                next
            }
            /^c/ {
                command_name = substr($0, 2)
                next
            }
            /^L/ {
                user = substr($0, 2)
                next
            }
            END {
                if (pid != "") {
                    print command_name "|" pid "|" user
                }
            }
        ' <<<"${lsof_output}"
        return 0
    fi

    printf '%s\n' "${lsof_output}" | awk '
        NR == 1 && $1 == "COMMAND" {next}
        NF >= 4 {
            if ($1 ~ /^[0-9]+$/ && $2 ~ /^[^[:space:]]+$/ && $3 ~ /^[0-9]+[a-zA-Z]*$/) {
                print "" "|" $1 "|" $2
            } else {
                print $1 "|" $2 "|" $3
            }
        }
    '
}

xray_agent_port_owner() {
    local protocol="$1" port="$2" command_name pid user owner=
    if [[ "$protocol" == TCP ]] && xray_agent_tcp_port_free "$port"; then
        printf '空闲\n'
        return 0
    fi
    while IFS='|' read -r command_name pid user; do
        [[ -n "$command_name$pid" ]] || continue
        if ! xray_agent_process_is_xray "$command_name" "$pid"; then
            xray_agent_port_owner_label "$command_name" "$pid" "$user"
            return
        fi
        owner="xray/$pid"
    done < <(xray_agent_lsof_port_rows "$protocol" "$port")
    if [[ -n "$owner" ]]; then
        printf '%s\n' "$owner"
    elif [[ "$protocol" == TCP ]] || ! command -v lsof >/dev/null; then
        printf '未检测或已占用\n'
    else
        printf '空闲\n'
    fi
}

xray_agent_validate_reuse_tcp_port() {
    local label="$1" port="$2" owner
    if ! xray_agent_validate_port "$port"; then
        xray_agent_reuse_result block "$label 端口不合法"
        return 1
    fi
    if ! owner="$(xray_agent_port_owner TCP "$port")"; then
        xray_agent_reuse_result block "TCP/$port：无法确认监听状态"
        return 1
    fi
    case "$owner" in
        空闲) xray_agent_reuse_result ok "TCP/$port：$owner，可继续复用" ;;
        *)
            xray_agent_reuse_result block "TCP/$port：$owner，请选择其他空闲端口"
            return 1 ;;
    esac
}

checkPort() {
    local candidate="$1" label="${2:-Xray}" reserved="${3:-}" default_port="${4:-8443}" choice
    while true; do
        if [[ -z "$candidate" ]]; then
            read -r -p "$label 端口[回车使用 $default_port，0 取消]:" candidate || return 1
            candidate="${candidate:-$default_port}"
        fi
        [[ "$candidate" != 0 ]] || return 1
        if [[ "$candidate" == "$reserved" || ( "$reuse443" == y && "$candidate" == 443 ) ]]; then
            echoContent yellow " ---> TCP/$candidate 已分配给另一个入口，请选择不同端口。" >&2
        elif xray_agent_validate_reuse_tcp_port "$label" "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        else
            echoContent yellow " ---> $(xray_agent_reuse_reason)" >&2
            if [[ "$candidate" == 443 ]]; then
                echoContent yellow "1.保留网站，改用其他端口   2.自行迁移网站后复检 443   0.取消（默认）" >&2
                read -r -p "请选择:" choice || return 1
                case "$choice" in
                    1) default_port=8443 ;;
                    2) continue ;;
                    *) return 1 ;;
                esac
            fi
        fi
        candidate=
    done
}

checkUDPPort() {
    local owner
    owner="$(xray_agent_port_owner UDP "$1")" || return 1
    case "$owner" in
        空闲) ;;
        xray/*) echoContent yellow " ---> UDP $1 端口当前由 Xray 占用，可继续复用" ;;
        *) xray_agent_error " ---> UDP $1 端口：$owner，请检查监听状态" ;;
    esac
}

xray_agent_tcp_port_reusable_for_xray() {
    local status=0
    xray_agent_validate_reuse_tcp_port "$1" "$2" || status=$?
    xray_agent_print_reuse_check_result "$1端口" "TCP/$2"
    return "$status"
}

xray_agent_default_backend_port_for_label() {
    case "$1" in
        Vision) printf '31301\n' ;;
        Reality) printf '31302\n' ;;
        *) printf '31303\n' ;;
    esac
}

xray_agent_prompt_port_retry() {
    local choice
    read -r -p "自行释放 TCP/$1 后输入 1 复检，其他输入取消:" choice && [[ "$choice" == 1 ]]
}

handleXray() {
    if [[ -n $(find /bin /usr/bin -name "systemctl") ]] && [[ -n $(find /etc/systemd/system/ -name "xray.service") ]]; then
        if [[ -z $(pgrep -f "xray/xray") ]] && [[ "$1" == "start" ]]; then
            systemctl start xray.service
        elif [[ -n $(pgrep -f "xray/xray") ]] && [[ "$1" == "stop" ]]; then
            systemctl stop xray.service
        fi
    fi
    sleep 0.8
    if [[ "$1" == "start" && -z $(pgrep -f "xray/xray") ]]; then
        xray_agent_error "Xray启动失败"
    fi
    if [[ "$1" == "stop" && -n $(pgrep -f "xray/xray") ]]; then
        xray_agent_error "xray关闭失败"
    fi
}

xray_agent_render_xray_service_file() {
    export XRAY_SERVICE_EXEC_START_PRE=
    export XRAY_SERVICE_EXEC_START="${ctlPath:-${XRAY_AGENT_XRAY_BINARY}} run -confdir /etc/xray-agent/xray/conf"
    local Hysteria2HopPorts Hysteria2HopInterval
    xray_agent_hysteria2_load_hop_state || return 1
    if [[ -n "${Hysteria2HopPorts}" ]]; then
        XRAY_SERVICE_EXEC_START_PRE="ExecStartPre=-/usr/bin/env bash /etc/xray-agent/lib/hysteria2-check.sh"
    fi
    local unit="${XRAY_AGENT_SERVICE_FILE:-/etc/systemd/system/xray.service}"
    xray_agent_render_template "${XRAY_AGENT_TEMPLATE_DIR}/systemd/xray.service.tpl" "${unit}.new" || return 1
    mv -fT -- "${unit}.new" "${unit}" || return 1
    systemctl daemon-reload
}

xray_agent_refresh_xray_service() {
    if [[ -n $(find /bin /usr/bin -name "systemctl") ]]; then
        if [[ ! -f "${XRAY_AGENT_SERVICE_FILE:-/etc/systemd/system/xray.service}" ]]; then
            echoContent yellow " ---> xray.service 不存在，跳过刷新"
            return 0
        fi
        xray_agent_render_xray_service_file || return 1
        echoContent green " ---> xray.service 已刷新"
    fi
}

installXrayService() {
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : 配置Xray开机自启"
    if [[ -n $(find /bin /usr/bin -name "systemctl") ]]; then
        xray_agent_render_xray_service_file || return 1
        systemctl enable xray.service
    fi
}

customPortFunction() {
    local label="$1" port other_port other_label default_port=443 extra_file
    if [[ "$label" == Vision ]]; then
        port="$Port"
        other_label=Reality
        other_port="$RealityPort"
    else
        port="$RealityPort"
        other_label=Vision
        other_port="$Port"
    fi

    if [[ -n "$other_port" && -z "$reuse443" ]]; then
        echoContent yellow " ---> $other_label 当前使用 TCP/$other_port。可保留独立端口，或将两个套餐改为 Nginx 分流、共用公网 443。"
        if xray_agent_confirm_danger "是否改用 Nginx 共用 TCP/443（会改变现有入口）？"; then
            reuse443=y
            if [[ "$other_port" == 443 ]]; then
                customPortFunction "$other_label" || return 1
                if [[ "$other_label" == Vision ]]; then other_port="$Port"; else other_port="$RealityPort"; fi
            fi
        else
            reuse443=n
        fi
    fi

    if [[ "$reuse443" == y ]]; then
        default_port="$(xray_agent_default_backend_port_for_label "$label")"
    elif [[ "$other_port" == 443 ]]; then
        default_port=8443
    fi
    if [[ "$reuse443" == y && ( -z "$port" || "$port" == 443 ) ]]; then
        port="$default_port"
        echoContent yellow " ---> $label 使用本机后端端口 $port"
    elif [[ -n "$port" ]]; then
        if xray_agent_tcp_port_reusable_for_xray "$label" "$port"; then
            xray_agent_prompt_yes_no "是否继续使用该${label}端口？" y || port=
        elif [[ "$port" != 443 ]]; then
            port=
        fi
    fi
    port="$(checkPort "$port" "$label" "$other_port" "$default_port")" || return 1
    if [[ "$port" != 443 && -z "$reuse443" ]] && ! xray_agent_tcp_port_free 443; then
        reuse443=n
    fi
    allowPort "$port" || return 1

    if [[ "$1" == "Vision" ]]; then
        Port="${port}"
        if xray_agent_tls_suite_installed; then
            xray_agent_json_update_file "$(xray_agent_tls_inbound_file)" ".inbounds[0].port = ${port}" || return 1
        fi
        while IFS= read -r extra_file; do
            xray_agent_json_update_file "${extra_file}" '.inbounds[0].settings.port=$port' --argjson port "${Port}" || return 1
        done < <(xray_agent_extra_port_files)
    elif [[ "$1" == "Reality" ]]; then
        RealityPort="${port}"
        if xray_agent_reality_suite_installed; then
            xray_agent_json_update_file "$(xray_agent_reality_inbound_file)" ".inbounds[0].port = ${port}" || return 1
        fi
    fi
}

xray_agent_update_cron() (
    local action="$1" current updated
    shift
    if ! current="$(LC_ALL=C crontab -l 2>&1)"; then
        [[ "$current" == 'no crontab for '* ]] || { echoContent red "$current" >&2; return 1; }
        current=
    fi
    updated="$(awk -v first="$1" -v second="${2:-$1}" '$0 != first && $0 != second' <<<"$current")" || return 1
    if [[ "$action" == install ]]; then
        updated="${updated:+$updated$'\n'}$1"
    fi
    [[ "$current" != "$updated" ]] || return 0
    set -o pipefail
    printf '%s\n' "$updated" | crontab -
)

installCronTLS() {
    [[ -f "$XRAY_AGENT_ETC_DIR/install.sh" ]] || return 1
    xray_agent_update_cron install "$(xray_agent_tls_renew_cron_line)"
}

xray_agent_remove_cron_jobs() {
    xray_agent_update_cron remove "$(xray_agent_tls_renew_cron_line)" "$(xray_agent_geodata_cron_line)"
}

xray_agent_tls_renew_cron_line() {
    printf '30 1 * * * /bin/bash %s/install.sh RenewTLS >> %s/crontab_tls.log 2>&1\n' "$XRAY_AGENT_ETC_DIR" "$XRAY_AGENT_ETC_DIR"
}

xray_agent_geodata_cron_line() {
    printf '30 2 * * 1 /bin/bash %s/auto_update_geodata.sh >> %s/crontab_geo.log 2>&1\n' "$XRAY_AGENT_ETC_DIR" "$XRAY_AGENT_ETC_DIR"
}

xray_agent_write_geodata_update_helper() {
    cat >"${XRAY_AGENT_ETC_DIR:-/etc/xray-agent}/auto_update_geodata.sh" <<'EOF'
#!/usr/bin/env bash
set -e
XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${XRAY_AGENT_PROJECT_ROOT}/lib/common.sh"
source "${XRAY_AGENT_PROJECT_ROOT}/lib/core.sh"
XRAY_AGENT_ETC_DIR="${XRAY_AGENT_PROJECT_ROOT}"
runtime_lock_fd=
xray_agent_runtime_lock -s
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_PROJECT_ROOT}/xray"
xray_agent_require_account_recovery_clear "${XRAY_AGENT_XRAY_DIR}"
xray_agent_download_geodata
systemctl restart xray
EOF
}

auto_update_geodata() {
    local task
    task="$(xray_agent_geodata_cron_line)" || return 1
    if [[ -f "$XRAY_AGENT_XRAY_DIR/xray" || -f "$XRAY_AGENT_XRAY_DIR/geosite.dat" || -f "$XRAY_AGENT_XRAY_DIR/geoip.dat" ]]; then
        xray_agent_write_geodata_update_helper || return 1
        chmod +x "$XRAY_AGENT_ETC_DIR/auto_update_geodata.sh" || return 1
        xray_agent_update_cron install "$task"
    else
        xray_agent_update_cron remove "$task"
    fi
}

xray_agent_enable_fastopen() {
    sysctl -w net.ipv4.tcp_fastopen=3 || return 1
    if ! grep -Fxq "net.ipv4.tcp_fastopen=3" /etc/sysctl.conf 2>/dev/null; then
        printf '\nnet.ipv4.tcp_fastopen=3\n' >>/etc/sysctl.conf
    fi
}
