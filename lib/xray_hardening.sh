#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

XRAY_AGENT_XHTTP_VISION_FLOW="xtls-rprx-vision"

xray_agent_xray_current_release_channel() {
    local version response_file prerelease
    version="$(xray_agent_xray_version_number 2>/dev/null || true)"
    [[ -n "${version}" ]] || {
        printf 'unknown\n'
        return 0
    }
    local releases="${XRAY_AGENT_TEST_RELEASES_JSON:-}"
    if [[ -z "${releases}" ]]; then
        response_file="$(mktemp)" || return 1
        if xray_agent_github_fetch_releases "XTLS/Xray-core" "${response_file}" >/dev/null 2>&1; then
            releases="$(<"${response_file}")"
        fi
        rm -f "${response_file}"
    fi
    prerelease="$(jq -r --arg tag "v${version}" '
        first(.[]? | select(.tag_name == $tag and .draft != true) | .prerelease | booleans)
    ' <<<"${releases}")" || return 1

    case "${prerelease}" in
        true) printf 'prerelease\n' ;;
        false) printf 'stable\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

xray_agent_vless_encryption_resolved_value() {
    if [[ -z "${VLESSEncryption:-}" && -n "${VLESSDecryption:-}" && "${VLESSDecryption}" != "none" ]]; then
        VLESSEncryption="$(xray_agent_vless_encryption_from_decryption "${VLESSDecryption}" 2>/dev/null || true)"
    fi
    printf '%s\n' "${VLESSEncryption:-none}"
}

xray_agent_vless_encryption_enabled() {
    local encryption
    encryption="$(xray_agent_vless_encryption_resolved_value)"
    [[ -n "${encryption}" && "${encryption}" != "none" ]]
}

xray_agent_xhttp_vision_flow_for_new_config() {
    xray_agent_vless_encryption_enabled || return 0
    printf '%s\n' "${XRAY_AGENT_XHTTP_VISION_FLOW}"
}

xray_agent_xhttp_vision_flow_for_share() {
    local inbound_file
    inbound_file="$(xray_agent_xhttp_inbound_file)"
    if [[ -f "${inbound_file}" ]]; then
        jq -er --arg flow "${XRAY_AGENT_XHTTP_VISION_FLOW}" '
            if any(.inbounds[0].settings.clients[]; .flow == $flow) then $flow else "" end
        ' "${inbound_file}"
    else
        xray_agent_xhttp_vision_flow_for_new_config
    fi
}

xray_agent_tls_ech_inbound_has_keys() {
    local inbound_file="$1"
    [[ -f "${inbound_file}" ]] || return 1
    jq -e '.inbounds[0].streamSettings.tlsSettings.echServerKeys? | strings | length > 0' "${inbound_file}" >/dev/null 2>&1
}

xray_agent_tls_ech_configured_count() {
    local count=0
    local candidate
    for candidate in "$(xray_agent_tls_inbound_file)" "$(xray_agent_hysteria2_inbound_file)"; do
        if xray_agent_tls_ech_inbound_has_keys "${candidate}"; then
            count=$((count + 1))
        fi
    done
    printf '%s\n' "${count}"
}

xray_agent_tls_ech_status_summary() {
    local count
    count="$(xray_agent_tls_ech_configured_count)"
    if [[ "${count}" -gt 0 ]]; then
        printf 'TLS ECH: 已启用，覆盖 %s 个 TLS/QUIC 协议入口；客户端不支持 ech 时可使用不带 ech 的分享参数\n' "${count}"
    else
        printf 'TLS ECH: 未启用，当前配置未写入 echServerKeys\n'
    fi
}

xray_agent_reality_tls_ping_address() {
    local target="$1"
    target="${target//\"/}"
    target="${target#https://}"
    target="${target#http://}"
    target="${target%%/*}"
    target="${target%%,*}"
    if [[ "${target}" =~ ^\[([^]]+)\](:[0-9]+)?$ ]]; then
        if [[ -n "${BASH_REMATCH[2]}" ]]; then
            printf '[%s]%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
        else
            printf '%s\n' "${BASH_REMATCH[1]}"
        fi
    else
        printf '%s\n' "${target}"
    fi
}

xray_agent_reality_tls_ping_output() {
    local address output
    if [[ -v XRAY_AGENT_TEST_REALITY_TLS_PING_OUTPUT ]]; then
        output="${XRAY_AGENT_TEST_REALITY_TLS_PING_OUTPUT}"
    else
        address="$(xray_agent_reality_tls_ping_address "$1")"
        [[ -n "${address}" && -x "${ctlPath:-}" ]] || return 1
        output="$(timeout 15 "${ctlPath}" tls ping "${address}" 2>&1)" || return 1
    fi
    awk '
        /^Using IP:/ { print }
        /^Pinging with SNI/ { with_sni=1 }
        with_sni { print }
        with_sni && /^Handshake succeeded/ { success=1 }
        END { exit !success }
    ' <<<"${output}"
}

xray_agent_reality_tls_ping_certificate_length_from_output() {
    awk '/Certificate chain.*total length:/ && $5 ~ /^[0-9]+$/ { length_bytes = $5 }
         END { if (length_bytes != "") print length_bytes }'
}

xray_agent_reality_target_pq_status_json() {
    local target="$1" output version exchange cert_length
    if [[ "$target" == "${XRAY_AGENT_REALITY_TLS_PING_TARGET:-}" && -n "${XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS:-}" ]]; then
        output="$XRAY_AGENT_REALITY_TLS_PING_OUTPUT"
    elif ! output="$(xray_agent_reality_tls_ping_output "$target")"; then
        output=
    fi
    version="$(xray_agent_reality_tls_ping_field 'TLS Version' "$output")"
    exchange="$(xray_agent_reality_tls_ping_field 'TLS Post-Quantum key exchange' "$output")"
    cert_length="$(xray_agent_reality_tls_ping_certificate_length_from_output <<<"$output")"
    jq -nc --arg version "$version" --arg exchange "$exchange" --argjson bytes "${cert_length:-null}" '
        ($exchange == "true (X25519MLKEM768)") as $hybrid
        | {certificate_length:$bytes, x25519mlkem768:$hybrid, exchange:$exchange}
        + (if $version != "TLS 1.3" then {summary:"unknown", reason:"未确认 TLS 1.3 握手"}
           elif $bytes == null then {summary:"unknown", reason:"未识别证书链长度"}
           elif $bytes <= 3500 then {summary:"unsuitable", reason:"证书链长度须大于 3500 字节"}
           elif $hybrid then {summary:"complete", reason:"满足签名和 X25519MLKEM768 条件"}
           else {summary:"partial", reason:"满足签名条件，未确认 X25519MLKEM768"} end)
        | .mldsa65_allowed = (.summary == "complete" or .summary == "partial")'
}

xray_agent_reality_target_pq_summary() {
    [[ -n "$1" ]] || return 0
    local configured=未配置 status_json
    if [[ -n "${RealityMldsa65Seed:-}" ]]; then
        configured=已配置
        if ! xray_agent_reality_mldsa65_verify_value >/dev/null; then
            configured="配置异常，无法导出 pqv"
        fi
    fi
    status_json="$(xray_agent_reality_target_pq_status_json "$1")" || return 1
    jq -r --arg state "$configured" '
        "Reality 目标：\(.reason)，证书链长度=\(.certificate_length // "未知")，密钥交换=\(if .exchange == "" then "未知" else .exchange end)；服务端 ML-DSA-65：\($state)"' <<<"$status_json"
}
