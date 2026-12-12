#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

XRAY_AGENT_MIN_XRAY_VERSION=26.11.9

xray_agent_github_api_error_message() {
    local response_file="$1"
    jq -r '
        if type == "object" then
            .message // empty
        elif type == "string" then
            .
        else
            empty
        end
    ' "${response_file}" 2>/dev/null | head -1 | tr -d '\r'
}

xray_agent_github_fetch_releases() {
    local repo="$1"
    local response_file="$2"
    local api_url="https://api.github.com/repos/${repo}/releases"
    local error_file="${response_file}.err"
    local github_token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
    rm -f "${response_file}" "${error_file}"

    if command -v curl >/dev/null 2>&1; then
        local curl_args=(-sSL --retry 2 --connect-timeout 15 -H "Accept: application/vnd.github+json")
        local http_code
        [[ -n "${github_token}" ]] && curl_args+=(-H "Authorization: Bearer ${github_token}")
        if ! http_code="$(curl "${curl_args[@]}" "${api_url}" -o "${response_file}" -w "%{http_code}" 2>"${error_file}")"; then
            echoContent red " ---> 访问 GitHub Release API 失败: ${repo}" >&2
            [[ -s "${error_file}" ]] && sed 's/^/     /' "${error_file}" >&2
            rm -f "${error_file}"
            return 1
        fi
        if [[ "${http_code}" != "200" ]]; then
            echoContent red " ---> GitHub Release API 返回 HTTP ${http_code}: ${repo}" >&2
            local message
            message="$(xray_agent_github_api_error_message "${response_file}")"
            if [[ -n "${message}" ]]; then
                echoContent yellow " ---> 返回信息: ${message}" >&2
                if printf '%s\n' "${message}" | grep -qi "rate limit"; then
                    echoContent yellow " ---> 这通常是 GitHub API 限流。请稍后重试，或先配置可访问 GitHub 的网络后再升级。" >&2
                fi
            fi
            rm -f "${error_file}"
            return 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        local wget_args=(-q -O "${response_file}")
        [[ -n "${github_token}" ]] && wget_args+=(--header "Authorization: Bearer ${github_token}")
        if ! wget "${wget_args[@]}" "${api_url}" 2>"${error_file}"; then
            echoContent red " ---> 访问 GitHub Release API 失败: ${repo}" >&2
            [[ -s "${error_file}" ]] && sed 's/^/     /' "${error_file}" >&2
            rm -f "${error_file}"
            return 1
        fi
    else
        echoContent red " ---> curl 或 wget 不存在，无法访问 GitHub Release API" >&2
        return 1
    fi
    rm -f "${error_file}"

    if ! jq -e 'type == "array"' "${response_file}" >/dev/null 2>&1; then
        local message
        message="$(xray_agent_github_api_error_message "${response_file}")"
        echoContent red " ---> GitHub Release API 返回异常，已停止操作" >&2
        if [[ -n "${message}" ]]; then
            echoContent yellow " ---> 返回信息: ${message}" >&2
            if printf '%s\n' "${message}" | grep -qi "rate limit"; then
                echoContent yellow " ---> 这通常是 GitHub API 限流。请稍后重试，或先配置可访问 GitHub 的网络后再升级。" >&2
            fi
        fi
        return 1
    fi
}

xray_agent_github_release_tags() {
    local repo="$1"
    local prerelease_filter="${2:-}"
    local limit="${3:-1}"
    local response_file status=0
    response_file="$(mktemp)" || return 1

    if ! xray_agent_github_fetch_releases "${repo}" "${response_file}"; then
        rm -f "${response_file}"
        return 1
    fi
    jq -r --arg prerelease "${prerelease_filter}" --argjson limit "${limit}" '
        [ .[] | select(.draft != true)
          | select($prerelease == "" or .prerelease == ($prerelease == "true"))
          | .tag_name | strings | select(length > 0)
        ][: $limit][]
    ' "${response_file}" || status=$?
    rm -f "${response_file}"
    return "${status}"
}

xray_agent_xray_latest_version() {
    local prerelease_filter="${1:-false}"
    local version
    version="$(xray_agent_github_release_tags "XTLS/Xray-core" "${prerelease_filter}" 1)" || return 1
    printf '%s\n' "${version}" | head -1
}

xray_agent_download_url_to_file() {
    local url="$1"
    local target_file="$2"
    local label="${3:-文件}"
    local temp_file="${target_file}.tmp.$$"
    rm -f "${temp_file}"

    echoContent yellow " ---> 下载 ${label}"
    if command -v curl >/dev/null 2>&1; then
        if ! curl -fL --retry 2 --connect-timeout 15 --progress-bar "${url}" -o "${temp_file}"; then
            echoContent red " ---> ${label} 下载失败"
            rm -f "${temp_file}"
            return 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        if wget --help 2>&1 | grep -q show-progress; then
            if ! wget -q --show-progress -O "${temp_file}" "${url}"; then
                echoContent red " ---> ${label} 下载失败"
                rm -f "${temp_file}"
                return 1
            fi
        elif ! wget -O "${temp_file}" "${url}"; then
            echoContent red " ---> ${label} 下载失败"
            rm -f "${temp_file}"
            return 1
        fi
    else
        echoContent red " ---> curl 或 wget 不存在，无法下载 ${label}"
        return 1
    fi

    if [[ ! -s "${temp_file}" ]]; then
        echoContent red " ---> ${label} 下载结果为空"
        rm -f "${temp_file}"
        return 1
    fi
    mv -fT "${temp_file}" "${target_file}" || return 1
    echoContent green " ---> ${label} 下载完成"
}

xray_agent_prepare_xray_release() {
    local version="$1" stage="$2"
    local release_url="https://github.com/XTLS/Xray-core/releases/download/${version}/${xrayCoreCPUVendor}.zip"
    local expected actual reported

    xray_agent_download_url_to_file "${release_url}.dgst" "${stage}/release.dgst" "Xray-core ${version} 摘要" || return 1
    expected="$(awk '/^SHA(2-)?256[[:space:]]*=/ {
        sub(/^[^=]+=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print tolower($0)
    }' "${stage}/release.dgst")" || return 1
    if [[ ! "${expected}" =~ ^[0-9a-f]{64}$ ]]; then
        echoContent red " ---> 官方摘要中缺少唯一有效的 SHA-256" >&2
        return 1
    fi
    xray_agent_download_url_to_file "${release_url}" "${stage}/release.zip" "Xray-core ${version}" || return 1
    actual="$(sha256sum "${stage}/release.zip")" || return 1
    if [[ "${actual%% *}" != "${expected}" ]]; then
        echoContent red " ---> Xray-core 压缩包 SHA-256 校验失败" >&2
        return 1
    fi
    unzip -p "${stage}/release.zip" xray >"${stage}/xray" || return 1
    chmod 755 "${stage}/xray" || return 1
    if ! reported="$(xray_agent_xray_version_number "${stage}/xray")" || [[ "${reported}" != "${version#v}" ]]; then
        echoContent red " ---> Xray-core 版本校验失败：期望 ${version}，实际 ${reported:-不可用}" >&2
        return 1
    fi
}

xray_agent_xray_service_running() {
    local pid
    pid="$(xray_agent_xray_service_main_pid)" || return 1
    [[ -n "${pid}" && "${pid}" == "${1:-${pid}}" && "/proc/${pid}/exe" -ef "${ctlPath}" ]] &&
        systemctl is-active --quiet xray.service
}

xray_agent_restart_xray_verified() {
    local pid
    systemctl "${1:-restart}" xray.service || return 1
    pid="$(xray_agent_xray_service_main_pid)" || return 1
    [[ -n "${pid}" ]] || return 1
    sleep 1
    xray_agent_xray_service_running "${pid}"
}

xray_agent_restore_service_state() {
    case "$1" in
        active)
            systemctl reset-failed xray.service || echoContent yellow " ---> 未能重置 xray.service 失败计数" >&2
            xray_agent_restart_xray_verified ;;
        inactive | failed) systemctl stop xray.service ;;
    esac
}

xray_agent_restore_xray_release() {
    local stage="$1" initial_state="$2"
    local failed=false
    if [[ ! -e "${stage}/xray" ]]; then
        if [[ -e "${stage}/previous" || -L "${stage}/previous" ]]; then
            mv -fT "${stage}/previous" "${ctlPath}" || failed=true
        else
            rm -f -- "${ctlPath}" || failed=true
        fi
    fi
    if [[ -d "${stage}/previous-conf" ]]; then
        xray_agent_restore_core_config "${stage}/previous-conf" || failed=true
    fi
    [[ "${failed}" == false ]] || return 1
    [[ -n "${initial_state}" && ! -e "${stage}/xray" ]] || return 0
    xray_agent_restore_service_state "${initial_state}" {runtime_lock_fd}<&-
}

xray_agent_install_xray_release() (
    local version="$1" action="${2:-install}"
    local xray_dir="${XRAY_AGENT_XRAY_DIR:-/etc/xray-agent/xray}"
    local ctlPath="${xray_dir}/xray" configPath="${configPath:-${xray_dir}/conf}"
    local stage asset initial_state= switching=false target_conf="${configPath}"

    xray_agent_require_supported_release "${version}" || return 1

    if [[ "${action}" == restart ]]; then
        xray_agent_runtime_lock -x || return 1
        xray_agent_require_account_recovery_clear "${xray_dir}" || return 1
    fi
    mkdir -p "${xray_dir}" || return 1
    exec 9<"${xray_dir}" || return 1
    flock -n 9 || { echoContent red " ---> Xray-core 或规则库正在更新" >&2; return 1; }
    if [[ "${action}" == restart ]]; then
        if ! xray_agent_xray_has_config; then
            echoContent red " ---> 未找到 Xray 配置，请先完成安装" >&2
            return 1
        fi
        xray_agent_prepare_core_upgrade || return 1
    fi
    stage="$(mktemp -d "${xray_dir}/.xray-update.XXXXXX")" || return 1
    trap 'exit 1' HUP INT TERM
    trap '
        trap "" HUP INT TERM
        if [[ "${switching}" == true ]]; then
            echoContent red " ---> Xray-core 切换失败，正在恢复原状态" >&2
            if ! xray_agent_restore_xray_release "${stage}" "${initial_state}" 9<&-; then
                echoContent red " ---> Xray-core 恢复失败，请检查 xray.service" >&2
                if [[ -d "${stage}/previous-conf" || -e "${stage}/previous" || -L "${stage}/previous" ]]; then
                    echoContent red " ---> 恢复文件保留在 ${stage}" >&2
                    exit 1
                fi
            fi
        fi
        for asset in geoip.dat geosite.dat; do
            if [[ "${stage}/${asset}" -ef "${xray_dir}/${asset}" ]]; then
                rm -f -- "${xray_dir}/${asset}"
            fi
        done
        rm -rf -- "${stage}"
    ' EXIT

    xray_agent_prepare_xray_release "${version}" "${stage}" || return 1
    for asset in geoip.dat geosite.dat; do
        [[ -e "${xray_dir}/${asset}" ]] && continue
        unzip -p "${stage}/release.zip" "${asset}" >"${stage}/${asset}" || return 1
        [[ -s "${stage}/${asset}" ]] && ln "${stage}/${asset}" "${xray_dir}/${asset}" || return 1
    done

    if [[ "${action}" == restart ]]; then
        target_conf="${stage}/conf"
        xray_agent_stage_core_config "${stage}/xray" "${target_conf}" || return 1
    fi
    if [[ "${action}" == restart ]] || xray_agent_xray_has_config; then
        if ! XRAY_LOCATION_ASSET="${xray_dir}" "${stage}/xray" run -test -confdir "${target_conf}" </dev/null >"${stage}/test.log" 2>&1; then
            echoContent red " ---> 候选 Xray-core 无法加载目标配置，未切换" >&2
            tail -n 30 "${stage}/test.log" >&2
            return 1
        fi
    fi

    if [[ "${action}" == restart ]]; then
        initial_state="$(systemctl show -p ActiveState --value xray.service)" || return 1
        case "${initial_state}" in
            active) [[ -x "${ctlPath}" ]] || { echoContent red " ---> 运行中的核心文件缺失，无法安全回滚" >&2; return 1; } ;;
            inactive | failed) ;;
            *) echoContent red " ---> xray.service 状态不稳定：${initial_state}" >&2; return 1 ;;
        esac
    fi
    if [[ -e "${ctlPath}" || -L "${ctlPath}" ]]; then
        ln -P "${ctlPath}" "${stage}/previous" || return 1
    fi
    switching=true
    if [[ "${action}" == restart ]]; then
        xray_agent_switch_core_config "${target_conf}" "${stage}/previous-conf" || return 1
    fi
    mv -fT "${stage}/xray" "${ctlPath}" || return 1
    if [[ "${action}" == restart ]]; then
        xray_agent_restart_xray_verified {runtime_lock_fd}<&- 9<&- || return 1
    fi
    trap - EXIT
    rm -rf -- "${stage}" || return 1
    echoContent green " ---> Xray-core ${version} 已安装"
)

xray_agent_download_geodata() (
    local version xray_dir staging_dir
    xray_dir="${XRAY_AGENT_XRAY_DIR:-/etc/xray-agent/xray}"
    local ctlPath="${xray_dir}/xray"
    xray_agent_require_supported_core || return 1
    version="$(xray_agent_github_release_tags "Loyalsoldier/v2ray-rules-dat" "" 1)" || return 1
    version="$(printf '%s\n' "${version}" | head -1)"
    if [[ -z "${version}" ]]; then
        echoContent red " ---> 未获取到可用的 geosite/geoip 版本，已停止操作"
        return 1
    fi

    mkdir -p "${xray_dir}" || return 1
    exec 9<"${xray_dir}" || return 1
    flock -n 9 || { echoContent red " ---> Xray-core 或规则库正在更新" >&2; return 1; }
    staging_dir="$(mktemp -d "${xray_dir}/.geodata-update.XXXXXX")" || return 1
    if ! xray_agent_download_url_to_file "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/download/${version}/geosite.dat" "${staging_dir}/geosite.dat" "geosite.dat" ||
        ! xray_agent_download_url_to_file "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/download/${version}/geoip.dat" "${staging_dir}/geoip.dat" "geoip.dat"; then
        rm -rf -- "${staging_dir}"
        return 1
    fi
    if compgen -G "${xray_dir}/conf/*.json" >/dev/null; then
        if ! XRAY_LOCATION_ASSET="${staging_dir}" "${ctlPath}" run -test -confdir "${xray_dir}/conf" >"${staging_dir}/config-test.log" 2>&1; then
            echoContent red " ---> 新规则库未通过 Xray 配置校验，保留原有规则库" >&2
            cat "${staging_dir}/config-test.log" >&2
            rm -rf -- "${staging_dir}"
            return 1
        fi
    fi
    mv "${staging_dir}/geosite.dat" "${xray_dir}/geosite.dat" || return 1
    mv "${staging_dir}/geoip.dat" "${xray_dir}/geoip.dat" || return 1
    rm -rf -- "${staging_dir}"
    echoContent green " ---> geosite/geoip 已更新到 ${version}"
)

getPublicIP() {
    xray_agent_get_public_ip
}

xray_agent_xray_binary_ready() {
    [[ -x "${ctlPath:-}" ]]
}

xray_agent_xray_version_number() {
    local ctlPath="${1:-${ctlPath:-}}" output name version
    xray_agent_xray_binary_ready || return 1
    output="$("${ctlPath}" version)" || return 1
    read -r name version _ <<<"${output}"
    [[ "${name}" == Xray && "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s\n' "${version}"
}

xray_agent_version_ge() {
    local current="$1"
    local required="$2"
    awk -v current="${current}" -v required="${required}" '
        BEGIN {
            split(current, c, ".")
            split(required, r, ".")
            for (i = 1; i <= 3; i++) {
                cv = c[i] + 0
                rv = r[i] + 0
                if (cv > rv) {
                    exit 0
                }
                if (cv < rv) {
                    exit 1
                }
            }
            exit 0
        }'
}

xray_agent_core_version_supported() {
    xray_agent_version_ge "$1" "${XRAY_AGENT_MIN_XRAY_VERSION}"
}

xray_agent_require_supported_release() {
    if [[ ! "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || ! xray_agent_core_version_supported "${1#v}"; then
        echoContent red " ---> 不支持目标 Xray-core $1，最低要求 v${XRAY_AGENT_MIN_XRAY_VERSION}" >&2
        return 1
    fi
}

xray_agent_require_supported_core() {
    local version
    if ! version="$(xray_agent_xray_version_number)" || ! xray_agent_core_version_supported "${version}"; then
        echoContent red " ---> 当前 Xray-core ${version:-不可用}，至少需要 v${XRAY_AGENT_MIN_XRAY_VERSION}。请先通过菜单 14 升级正式版。" >&2
        return 1
    fi
}

xray_agent_xray_has_config() {
    local file
    [[ -d "${configPath:-}" ]] || return 1
    for file in "${configPath}"/*.{json,jsonc,toml,yaml,yml}; do
        [[ -f "${file}" ]] && return 0
    done
    return 1
}

xray_agent_staged_config_test() {
    local candidate_dir="$1"
    xray_agent_require_supported_core || return 1
    if ! "${ctlPath}" run -test -confdir "${candidate_dir}" </dev/null >"${candidate_dir}/../test.log" 2>&1; then
        tail -n 30 "${candidate_dir}/../test.log" >&2
        return 1
    fi
}

xray_agent_xray_config_test() {
    xray_agent_xray_binary_ready || return 0
    xray_agent_xray_has_config || return 0
    "${ctlPath}" run -test -confdir "${configPath}" </dev/null >/tmp/xray-agent-xray-test.log 2>&1
}

checkGFWStatue() {
    readInstallType
    xray_agent_blank
    echoContent skyBlue "进度 $1/${totalProgress} : 验证服务启动状态"
    if [[ -n "${coreInstallType}" ]] && xray_agent_xray_service_running; then
        echoContent green " ---> 服务启动成功"
    else
        echoContent red " ---> 服务启动失败，请检查 xray.service" >&2
        return 1
    fi
}

xrayVersionManageMenu() {
    local prereleaseStatus=false version selectXrayType selectXrayVersionType
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : Xray版本管理"
    if [[ ! -d "${XRAY_AGENT_XRAY_DIR}" ]]; then
        echoContent red " ---> 没有检测到安装目录，请执行脚本安装内容"
        return 1
    fi
    xray_agent_blank
    echoContent red "=============================================================="
    echoContent yellow "1.升级 Xray-core 正式版"
    echoContent yellow "2.升级 Xray-core 预览版"
    echoContent yellow "3.回退 Xray-core"
    echoContent yellow "4.关闭 Xray-core"
    echoContent yellow "5.打开 Xray-core"
    echoContent yellow "6.重启 Xray-core"
    echoContent yellow "7.更新 geosite、geoip"
    echoContent red "=============================================================="
    read -r -p "请选择:" selectXrayType || return 1
    case "${selectXrayType}" in
        1)
            updateXray || { echoContent red " ---> Xray-core 升级未完成"; return 1; }
            ;;
        2)
            prereleaseStatus=true
            echoContent yellow " ---> 将切换到 Xray-core 预览版通道。预览版用于测试新能力，普通升级仍只跟随正式版。"
            updateXray || { echoContent red " ---> Xray-core 预览版升级未完成"; return 1; }
            ;;
        3)
            local rollback_versions=()
            local version_index
            echoContent yellow "1.仅列出最近 5 个正式版中不低于 v${XRAY_AGENT_MIN_XRAY_VERSION} 的版本"
            echoContent yellow "2.回退后可能与当前配置不兼容"
            echoContent yellow "3.回退前建议先通过菜单 16 创建备份"
            echoContent skyBlue "------------------------Version-------------------------------"
            while read -r version; do
                if xray_agent_require_supported_release "${version}" 2>/dev/null; then
                    rollback_versions+=("${version}")
                fi
            done < <(xray_agent_github_release_tags "XTLS/Xray-core" "false" 5)
            if [[ "${#rollback_versions[@]}" -eq 0 ]]; then
                echoContent red " ---> 未获取到可回退版本，请稍后重试"
                return 1
            fi
            for version_index in "${!rollback_versions[@]}"; do
                echoContent yellow "$((version_index + 1)):${rollback_versions[$version_index]}"
            done
            echoContent skyBlue "--------------------------------------------------------------"
            read -r -p "请输入要回退的版本:" selectXrayVersionType || return 1
            version=""
            if [[ "${selectXrayVersionType}" =~ ^[1-5]$ ]] && ((selectXrayVersionType <= ${#rollback_versions[@]})); then
                version="${rollback_versions[$((selectXrayVersionType - 1))]}"
            fi
            if [[ -n "${version}" ]]; then
                updateXray "${version}" || { echoContent red " ---> Xray-core 回退未完成"; return 1; }
            else
                echoContent red " ---> 输入有误，请重新输入"
                return 1
            fi
            ;;
        4)
            systemctl stop xray.service
            ;;
        5)
            xray_agent_require_supported_core || return 1
            xray_agent_restart_xray_verified start
            ;;
        6)
            reloadCore
            ;;
        7)
            "${XRAY_AGENT_ETC_DIR}/auto_update_geodata.sh"
            ;;
        *) echoContent red " ---> 输入有误，请重新输入"; return 1 ;;
    esac
}

installXray() {
    local version fresh=false
    readInstallType
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : 检查/安装Xray"
    if [[ -e "${ctlPath}" || -L "${ctlPath}" ]]; then
        xray_agent_require_supported_core || return 1
        if [[ "${XRAY_AGENT_CHECK_CURRENT_RELEASE_CHANNEL:-false}" == true && "$(xray_agent_xray_current_release_channel)" == prerelease ]]; then
            echoContent yellow " ---> 当前 Xray-core 是预览版，普通升级只跟随正式版。"
        fi
        echoContent yellow " ---> 重装配置将保留当前 Xray-core；升级或回退请使用菜单14。"
        return 0
    fi

    if [[ -z "${coreInstallType}" && ! -e "${XRAY_AGENT_XRAY_DIR}/geoip.dat" && ! -e "${XRAY_AGENT_XRAY_DIR}/geosite.dat" ]] &&
        ! xray_agent_xray_has_config; then
        fresh=true
    else
        echoContent yellow " ---> 检测到安装记录，但 Xray-core 不可用，尝试重新安装正式版。"
    fi
    version="$(xray_agent_xray_latest_version false)" || return 1
    xray_agent_install_xray_release "${version}" || return 1
    if [[ "${fresh}" == true ]]; then
        xray_agent_download_geodata || echoContent yellow " ---> 规则库更新失败，保留随核心安装的规则库，可在菜单14重试"
    fi
}

reloadCore() {
    xray_agent_require_supported_core || return 1
    if ! xray_agent_xray_has_config; then
        echoContent red " ---> 缺少 Xray 配置，无法重启" >&2
        return 1
    fi
    if ! xray_agent_xray_config_test; then
        echoContent red " ---> Xray 配置测试失败，已停止 reload。"
        [[ -f /tmp/xray-agent-xray-test.log ]] && tail -n 30 /tmp/xray-agent-xray-test.log
        return 1
    fi
    if ! xray_agent_restart_xray_verified; then
        echoContent red " ---> Xray-core 重启验证失败，请检查 xray.service" >&2
        return 1
    fi
}

updateXray() {
    local version="${1:-}" current_version
    if ! xray_agent_xray_has_config; then
        echoContent red " ---> 未找到 Xray 配置，请先完成安装" >&2
        return 1
    fi
    if [[ -z "${version}" ]]; then
        version="$(xray_agent_xray_latest_version "${prereleaseStatus:-false}")" || return 1
    fi
    if [[ -z "${version}" ]]; then
        echoContent red " ---> 未获取到可用的 Xray-core 版本，已停止操作"
        return 1
    fi
    xray_agent_require_supported_release "${version}" || return 1
    current_version="$(xray_agent_xray_version_number || true)"
    echoContent green " ---> 当前Xray-core版本:${current_version:-不可用}"
    if [[ -n "${1:-}" ]]; then
        xray_agent_confirm_danger "回退版本为${version}，是否继续？" || return 0
    elif [[ "${current_version}" == "${version#v}" ]]; then
        xray_agent_confirm_danger "当前版本与最新版相同，是否重新安装？" || return 0
    elif xray_agent_version_ge "${current_version}" "${version#v}"; then
        echoContent yellow " ---> 当前版本 ${current_version} 高于远端目标版本 ${version}，不会自动降级。"
        echoContent yellow " ---> 如需回退，请使用菜单 3 并明确选择目标版本。"
        return 0
    else
        xray_agent_prompt_yes_no "最新版本为:${version}，是否更新？" "y" || return 0
    fi
    xray_agent_install_xray_release "${version}" restart
}
