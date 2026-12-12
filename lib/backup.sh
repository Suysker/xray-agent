#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_backup_dir() {
    printf '%s/backups\n' "${XRAY_AGENT_ETC_DIR}"
}

xray_agent_backup_id() {
    date '+%Y%m%d-%H%M%S-%N'
}

xray_agent_backup_copy_abs_path() {
    local source_path="$1"
    local payload_dir="$2"
    local relative_path target_path
    [[ -e "${source_path}" ]] || return 0
    relative_path="${source_path#/}"
    target_path="${payload_dir}/${relative_path}"
    mkdir -p "$(dirname "${target_path}")" || return 1
    cp -a "${source_path}" "${target_path}"
}

xray_agent_backup_data_files() {
    local root="${1:-}" file
    for file in "${root}${XRAY_AGENT_XRAY_CONF_DIR}"/*_inbounds.json \
        "${root}${XRAY_AGENT_XRAY_CONF_DIR}"/02_dokodemodoor_inbounds_*.json \
        "${root}${XRAY_AGENT_XRAY_CONF_DIR}"/{00_log,01_policy}.json \
        "${root}$(xray_agent_routing_config_path)" "${root}$(xray_agent_outbounds_config_path)" "${root}$(xray_agent_dns_config_path)" \
        "${root}$(xray_agent_egress_policy_path)" "${root}$(xray_agent_network_policy_state_path)" \
        "${root}$(xray_agent_warp_provider_state_path)" "${root}$(xray_agent_hysteria2_hop_state_path)" \
        "${root}$(xray_agent_subscription_custom_rules_file)" "${root}$(xray_agent_nginx_reverse_proxy_file)" \
        "${root}${XRAY_AGENT_TLS_DIR}"/*.{key,crt}; do
        [[ -e "${file}" || -L "${file}" ]] || continue
        printf '%s\0' "${file#"${root}"}"
    done
    for file in "${root}${nginxConfigPath}"alone.{conf,stream}; do
        xray_agent_nginx_owned "$file" || continue
        printf '%s\0' "${file#"${root}"}"
    done
}

xray_agent_backup_collect_payload() {
    local payload_dir="$1" file
    mkdir -p "${payload_dir}" || return 1
    while IFS= read -r -d '' file; do
        if [[ ! -f "${file}" || -L "${file}" || -L "${file%/*}" ]]; then
            echoContent red " ---> 不能备份非普通文件: ${file}" >&2
            return 1
        fi
        xray_agent_backup_copy_abs_path "${file}" "${payload_dir}" || return 1
    done < <(xray_agent_backup_data_files)
}

xray_agent_backup_files_json() (
    local payload_dir="$1"
    set -o pipefail
    (
        cd "${payload_dir}" || exit 1
        find . -type f -print0 | sort -z | while IFS= read -r -d '' file_path; do
            local relative_path checksum file_size
            relative_path="${file_path#./}"
            checksum="$(sha256sum <"${file_path}" | awk '{print $1}')" || exit 1
            file_size="$(wc -c <"${file_path}" | tr -d '[:space:]')" || exit 1
            jq -nc \
                --arg path "/${relative_path}" \
                --arg sha256 "${checksum}" \
                --argjson size "${file_size:-0}" \
                '{path:$path,sha256:$sha256,size:$size}' || exit 1
        done
    ) | jq -s .
)

xray_agent_backup_manifest_json() {
    local backup_id="$1"
    local reason="$2"
    local payload_dir="$3"
    local files_json hostname_value protocol_value
    files_json="$(xray_agent_backup_files_json "${payload_dir}")" || return 1
    hostname_value="$(hostname 2>/dev/null || true)"
    protocol_value="$(xray_agent_protocol_summary 2>/dev/null || true)"

    jq -n \
        --argjson schema_version 1 \
        --arg backup_id "${backup_id}" \
        --arg reason "${reason}" \
        --arg created_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        --arg project_version "${XRAY_AGENT_VERSION:-unknown}" \
        --arg hostname "${hostname_value}" \
        --arg install_type "$(xray_agent_install_type_label 2>/dev/null || true)" \
        --arg protocols "${protocol_value}" \
        --arg domain "${domain:-}" \
        --arg tls_domain "${TLSDomain:-}" \
        --arg reality_target "${RealityDestDomain:-}" \
        --arg reality_port "${RealityPort:-}" \
        --arg nginx_config_path "${nginxConfigPath:-}" \
        --argjson files "${files_json}" \
        '{
          schema_version:$schema_version,
          backup_id:$backup_id,
          reason:$reason,
          created_at:$created_at,
          project_version:$project_version,
          hostname:$hostname,
          install_type:$install_type,
          protocols:$protocols,
          domain:$domain,
          tls_domain:$tls_domain,
          reality_target:$reality_target,
          reality_port:$reality_port,
          nginx_config_path:$nginx_config_path,
          files:$files
        }'
}

xray_agent_backup_create() (
    local reason="${1:-manual}"
    local quiet="${2:-false}"
    local backup_dir backup_id staging_dir payload_dir manifest_path archive_path

    backup_dir="$(xray_agent_backup_dir)"
    backup_id="$(xray_agent_backup_id)"
    archive_path="${backup_dir}/xray-agent-${backup_id}.tar.gz"
    staging_dir="$(mktemp -d)" || return 1
    payload_dir="${staging_dir}/payload"
    manifest_path="${staging_dir}/manifest.json"

    umask 077
    if ! mkdir -p "${backup_dir}" || ! chmod 700 "${backup_dir}"; then
        rm -rf -- "${staging_dir}"
        return 1
    fi

    readInstallType 2>/dev/null || true
    readInstallProtocolType 2>/dev/null || true
    readConfigHostPathUUID 2>/dev/null || true

    if ! xray_agent_backup_collect_payload "${payload_dir}" ||
        ! xray_agent_backup_manifest_json "${backup_id}" "${reason}" "${payload_dir}" >"${manifest_path}" ||
        ! jq -e . "${manifest_path}" >/dev/null ||
        ! tar -czf "${archive_path}" -C "${staging_dir}" manifest.json payload; then
        rm -rf -- "${staging_dir}"
        rm -f -- "${archive_path}"
        return 1
    fi
    rm -rf "${staging_dir}"

    if [[ "${quiet}" != "true" ]]; then
        echoContent green " ---> 备份已创建: ${archive_path}"
    fi
    printf '%s\n' "${archive_path}"
)

xray_agent_backup_latest_archive() {
    local backup_dir
    backup_dir="$(xray_agent_backup_dir)"
    ls -1t "${backup_dir}"/xray-agent-*.tar.gz 2>/dev/null | head -1
}

xray_agent_backup_list() {
    local backup_dir
    backup_dir="$(xray_agent_backup_dir)"
    xray_agent_blank
    echoContent skyBlue "-------------------------备份列表-----------------------------"
    if ! ls -1t "${backup_dir}"/xray-agent-*.tar.gz >/dev/null 2>&1; then
        echoContent yellow "暂无备份"
        return 0
    fi
    ls -1t "${backup_dir}"/xray-agent-*.tar.gz | awk '{print NR"."$0}'
}

xray_agent_backup_validate_checksums() {
    local extracted_dir="$1" index
    index="$(mktemp "${extracted_dir}/checksum.XXXXXX")" || return 1
    if ! xray_agent_backup_files_json "${extracted_dir}/payload" >"${index}" ||
        ! jq -es --slurpfile index "${index}" '
            length == 1 and (.[0] |
                .schema_version == 1 and (.files | type == "array")
                and (.files | sort_by(.path)) == ($index[0] | sort_by(.path)))
        ' "${extracted_dir}/manifest.json" >/dev/null; then
        echoContent red " ---> 备份结构、清单或文件校验失败" >&2
        return 1
    fi
}

xray_agent_backup_extract() (
    local archive_path="$1" extracted_dir="$2"
    set -o pipefail
    if [[ ! -f "${archive_path}" ]] ||
        ! tar -tvzf "${archive_path}" | awk '/^[^-d]/ {invalid=1} END {exit invalid}' ||
        ! tar --no-same-owner --no-same-permissions -xzf "${archive_path}" -C "${extracted_dir}" manifest.json payload; then
        echoContent red " ---> 备份包无法解压或含非普通文件" >&2
        return 1
    fi
    xray_agent_backup_validate_checksums "${extracted_dir}"
)

xray_agent_backup_probe_config() (
    local payload_dir="$1" probe_dir="$2" file pairs certificate key
    cp -a -- "${configPath%/}" "${probe_dir}" || return 1
    local configPath="${probe_dir}/"
    for file in "${configPath}"*_inbounds.json; do
        xray_agent_json_update_file "${file}" '
            (.inbounds[].streamSettings.tlsSettings.certificates[]? | .certificateFile, .keyFile) |=
                if startswith($tls) and (ltrimstr($tls) | test("^[^/]+[.](crt|key)$"))
                then $root + . else error("不支持非托管证书路径") end
        ' --arg root "${payload_dir}" --arg tls "${XRAY_AGENT_TLS_DIR}/" || return 1
        pairs="$(jq -r '.inbounds[].streamSettings.tlsSettings.certificates[]? | [.certificateFile,.keyFile] | @tsv' "${file}")" || return 1
        [[ -n "${pairs}" ]] || continue
        while IFS=$'\t' read -r certificate key; do
            if ! openssl x509 -in "${certificate}" -noout 2>/dev/null ||
                [[ "$(xray_agent_cert_key_match_status "${certificate}" "${key}" </dev/null)" != 匹配 ]]; then
                echoContent red " ---> 备份证书或私钥无效: ${certificate}" >&2
                return 1
            fi
        done <<<"${pairs}"
    done
    xray_agent_xray_config_test
)

xray_agent_backup_prepare_payload() (
    local payload_dir="$1" stage="$2" file
    local XRAY_AGENT_ETC_DIR="${payload_dir}${XRAY_AGENT_ETC_DIR}"
    local XRAY_AGENT_XRAY_CONF_DIR="${payload_dir}${XRAY_AGENT_XRAY_CONF_DIR}"
    local configPath="${XRAY_AGENT_XRAY_CONF_DIR}/" nginxConfigPath="${payload_dir}${nginxConfigPath}"
    local state_dir="${XRAY_AGENT_ETC_DIR}/state"

    if ! xray_agent_xray_has_config || xray_agent_has_retired_inbounds; then
        echoContent red " ---> 备份缺少受管配置或含已退役 WS/VMess 入站，请先迁移或重装。" >&2
        return 1
    fi
    source "${XRAY_AGENT_PACKAGING_DIR}/upgrade.sh" || return 1
    mkdir -p -- "${state_dir}" || return 1
    xray_agent_import_profile_state "${XRAY_AGENT_ETC_DIR}" "${state_dir}" || return 1
    local -A managed=()
    while IFS= read -r -d '' file; do
        managed["${file}"]=1
    done < <(xray_agent_backup_data_files)
    for file in "${configPath}"* "${state_dir}"/*; do
        [[ -e "${file}" ]] || continue
        if [[ ! -f "${file}" || -z "${managed["${file}"]:-}" ]]; then
            echoContent red " ---> 备份含不支持的配置: ${file}" >&2
            return 1
        fi
    done
    xray_agent_validate_config_source || return 1
    xray_agent_stage_core_config "${ctlPath}" "${stage}/candidate" || return 1
    xray_agent_switch_core_config "${stage}/candidate" "${stage}/source" staged || return 1
    xray_agent_backup_probe_config "${payload_dir}" "${stage}/probe"
)

xray_agent_backup_has_nginx() {
    [[ -e "$1${nginxConfigPath}alone.conf" || -e "$1${nginxConfigPath}alone.stream" ]]
}

xray_agent_backup_restore_payload() {
    local payload_dir="$1" mode="${2:-restore}" file
    if xray_agent_backup_has_nginx "$payload_dir"; then
        xray_agent_nginx_check_targets "$payload_dir$nginxConfigPath" && xray_agent_nginx_check_targets || return 1
    fi
    while IFS= read -r -d '' file; do
        if [[ ! -e "${payload_dir}${file}" ]]; then
            case "${file}" in
                "${XRAY_AGENT_XRAY_CONF_DIR}"/* | "${nginxConfigPath}"alone.* | "$(xray_agent_hysteria2_hop_state_path)") ;;
                *) [[ "${mode}" == rollback ]] || continue ;;
            esac
            rm -f -- "${file}" || return 1
        fi
    done < <(xray_agent_backup_data_files)
    while IFS= read -r -d '' file; do
        if [[ "${file}" == "$(xray_agent_network_policy_state_path)" && "${mode}" != rollback ]]; then
            continue
        fi
        [[ ! -L "${file%/*}" && ! -L "${file}" ]] || return 1
        mkdir -p -- "${file%/*}" || return 1
        if [[ "${mode}" == rollback ]]; then
            cp -pT --remove-destination -- "${payload_dir}${file}" "${file}" || return 1
        else
            install -m 600 -T -- "${payload_dir}${file}" "${file}" || return 1
        fi
    done < <(xray_agent_backup_data_files "${payload_dir}")
}

xray_agent_backup_post_restore_validate() {
    if ! xray_agent_xray_config_test; then
        echoContent red " ---> 恢复后的 Xray 配置测试失败"
        [[ -f /tmp/xray-agent-xray-test.log ]] && tail -n 30 /tmp/xray-agent-xray-test.log
        return 1
    fi
    if [[ "$1" == true ]] && ! xray_agent_nginx_test_config; then
        echoContent red " ---> 恢复后的 Nginx 配置测试失败"
        return 1
    fi
}

xray_agent_backup_restore_hysteria2() {
    local old_ports="$1" old_port="$2"
    xray_agent_hysteria2_load_hop_state || return 1
    Hysteria2Port="$(xray_agent_inbound_port "$(xray_agent_hysteria2_inbound_file)")"
    [[ -n "${old_ports}" || -n "${Hysteria2HopPorts}" ]] || return 0
    xray_agent_hysteria2_replace_hop_redirects "${old_ports}" "${Hysteria2HopPorts}" "${old_port}" "${Hysteria2Port:-443}" || return 1
    xray_agent_refresh_xray_service
}

xray_agent_backup_restore_network() {
    local policy
    [[ -f "$1$(xray_agent_egress_policy_path)" ]] || return 0
    policy="$(xray_agent_egress_policy_read)" || return 1
    xray_agent_network_policy_reconcile_egress_policy "${policy}"
}

xray_agent_backup_activate_services() {
    if [[ "$1" == true ]]; then
        xray_agent_nginx_activate || return 1
    fi
    if [[ "$2" == true ]]; then
        xray_agent_restart_xray_verified || return 1
    fi
}

xray_agent_backup_restore() {
    local archive_path="$1"
    local extracted_dir payload_dir pre_restore_backup old_ports old_port previous_network
    local xray_active=false nginx_active=false nginx_changed=false failed=false
    local Hysteria2HopPorts Hysteria2HopInterval Hysteria2Port

    xray_agent_runtime_lock -x || return 1
    xray_agent_require_supported_core || return 1
    xray_agent_confirm_protocol_retirement || return 1
    previous_network="$(xray_agent_network_policy_current_json)" || return 1
    extracted_dir="$(mktemp -d)" || return 1
    payload_dir="${extracted_dir}/payload"
    if ! xray_agent_backup_extract "${archive_path}" "${extracted_dir}" ||
        ! xray_agent_backup_prepare_payload "${payload_dir}" "${extracted_dir}"; then
        echoContent red " ---> 备份不完整、格式不受支持或未通过当前核心校验，未恢复。" >&2
        rm -rf "${extracted_dir}"
        return 1
    fi

    if xray_agent_backup_has_nginx "$payload_dir" || xray_agent_nginx_has_managed_site; then
        if ! xray_agent_nginx_check_targets "$payload_dir$nginxConfigPath" ||
            ! xray_agent_nginx_require_control ||
            { [[ -e "$payload_dir${nginxConfigPath}alone.stream" ]] && ! xray_agent_nginx_confirm_frontdoor_takeover; }; then
            rm -rf -- "$extracted_dir"
            return 1
        fi
        nginx_changed=true
        systemctl is-active --quiet nginx.service && nginx_active=true
    fi
    pre_restore_backup="$(xray_agent_backup_create "pre-restore" true)" || {
        rm -rf "${extracted_dir}"
        return 1
    }
    echoContent yellow " ---> 恢复前备份: ${pre_restore_backup}"

    if ! xray_agent_hysteria2_load_hop_state; then
        echoContent yellow " ---> 原跳跃状态损坏，恢复后请检查遗留 REDIRECT 规则。"
    fi
    old_ports="${Hysteria2HopPorts}"
    old_port="$(xray_agent_inbound_port "$(xray_agent_hysteria2_inbound_file)")"
    systemctl is-active --quiet xray.service && xray_active=true
    if ! xray_agent_backup_restore_payload "${payload_dir}" ||
        ! xray_agent_backup_post_restore_validate "$nginx_changed" ||
        ! xray_agent_backup_restore_network "${payload_dir}" ||
        ! xray_agent_backup_restore_hysteria2 "${old_ports}" "${old_port:-443}" ||
        ! xray_agent_backup_activate_services "${nginx_active}" "${xray_active}"; then
        echoContent red " ---> 恢复失败，正在回滚: ${pre_restore_backup}"
        if [[ "$(xray_agent_network_policy_current_json)" != "${previous_network}" ]]; then
            xray_agent_network_policy_reconcile_json "${previous_network}" || failed=true
        fi
        if ! mkdir "${extracted_dir}/rollback" ||
            ! xray_agent_backup_extract "${pre_restore_backup}" "${extracted_dir}/rollback" ||
            ! xray_agent_backup_restore_payload "${extracted_dir}/rollback/payload" rollback ||
            ! xray_agent_backup_restore_hysteria2 "${Hysteria2HopPorts}" "${Hysteria2Port:-443}" ||
            ! xray_agent_backup_activate_services "${nginx_active}" "${xray_active}" ||
            [[ "${failed}" == true ]]; then
            echoContent red " ---> 自动回滚不完整，请检查 ${pre_restore_backup} 和本机 REDIRECT" >&2
        fi
        rm -rf "${extracted_dir}"
        return 1
    fi
    xray_agent_hysteria2_allow_hop_ports
    rm -rf "${extracted_dir}"
    echoContent green " ---> 恢复完成"
}

xray_agent_backup_restore_prompt() {
    local archive_path latest_archive
    latest_archive="$(xray_agent_backup_latest_archive)"
    read -r -p "请输入备份包路径[回车使用最新备份]:" archive_path
    archive_path="${archive_path:-${latest_archive}}"
    if [[ -z "${archive_path}" ]]; then
        echoContent yellow " ---> 暂无可恢复备份"
        return 0
    fi
    echoContent yellow "将恢复备份: ${archive_path}"
    xray_agent_confirm_action "确认继续？" "n" || return 0
    xray_agent_backup_restore "${archive_path}"
}

xray_agent_backup_menu() {
    local selected_item
    if [[ "${1:-}" != recovery ]]; then
        xray_agent_tool_status_header "备份与恢复管理"
    fi
    echoContent yellow "1.创建备份"
    echoContent yellow "2.查看备份"
    echoContent yellow "3.恢复备份"
    echoContent red "=============================================================="
    read -r -p "请输入:" selected_item
    case "${selected_item}" in
        1) xray_agent_backup_create "manual" >/dev/null ;;
        2) xray_agent_backup_list ;;
        3) xray_agent_backup_restore_prompt ;;
        *) echoContent red " ---> 选择错误" ;;
    esac
}
