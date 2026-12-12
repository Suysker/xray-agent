#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

XRAY_AGENT_NETWORK_POLICY_IPV4_PRIORITY="${XRAY_AGENT_NETWORK_POLICY_IPV4_PRIORITY:-32040}"
XRAY_AGENT_NETWORK_POLICY_IPV6_PRIORITY="${XRAY_AGENT_NETWORK_POLICY_IPV6_PRIORITY:-32060}"

xray_agent_network_policy_state_path() {
    printf '%s/state/network-ownership.json\n' "${XRAY_AGENT_ETC_DIR:-/etc/xray-agent}"
}

xray_agent_network_policy_ip() {
    ip "$@"
}

xray_agent_network_policy_current_json() {
    local state_path
    state_path="$(xray_agent_network_policy_state_path)"
    if [[ ! -e "${state_path}" && ! -L "${state_path}" ]]; then
        jq -nc '{schemaVersion:1,rules:[]}'
        return
    fi
    [[ -f "${state_path}" && ! -L "${state_path}" ]] || return 1
    jq -sce '
      select(length == 1) | .[0]
      | select(.schemaVersion == 1 and (.rules | type == "array")
          and (.rules | length == (unique_by(.family) | length))
          and all(.rules[];
            .table == "main" and (.priority | type == "number")
            and ((.family == 4 and (.source | endswith("/32"))) or
                 (.family == 6 and (.source | endswith("/128"))))))
    ' "${state_path}" || {
        echoContent red " ---> 无法读取网络规则所有权清单 ${state_path}，未修改系统规则" >&2
        return 1
    }
}

xray_agent_network_policy_change_rule() {
    local operation="$1" family="$2" priority="$3" source_cidr="$4"
    local lines matching inverse=del
    lines="$(xray_agent_network_policy_ip -"${family}" rule show)" || return 1
    matching="$(awk -v priority="${priority}:" '$1 == priority {$1=$1; print}' <<<"${lines}")" || return 1
    if [[ -n "${matching}" ]]; then
        if [[ "${operation}" == add ]] ||
            [[ "${matching}" != "${priority}: from ${source_cidr} lookup main" &&
               "${matching}" != "${priority}: from ${source_cidr%/*} lookup main" ]]; then
            echoContent red " ---> IPv${family} 优先级 ${priority} 已被其他规则占用" >&2
            return 1
        fi
        [[ "${operation}" == keep ]] && return 0
        inverse=add
    else
        [[ "${operation}" == del ]] && return 0
        operation=add
    fi
    xray_agent_network_policy_ip -"${family}" rule "${operation}" priority "${priority}" from "${source_cidr}" lookup main || return 1
    printf '%s\t%s\t%s\t%s\n' "${inverse}" "${family}" "${priority}" "${source_cidr}"
}

xray_agent_network_policy_desired_json() {
    local egress_policy_json="$1"
    local selected_ids_json rules_json='[]'
    xray_agent_detect_network_capabilities
    selected_ids_json="$(jq -c '[.defaultTcpEgress,.defaultUdpEgress,.rules[]?.tcpEgress,.rules[]?.udpEgress] | map(select(type == "string")) | unique' <<<"${egress_policy_json}")" || return 1
    if [[ "${warpDefaultIPv4}" == "true" ]] && jq -e 'any(.[]; . == "native-ipv4-out" or . == "native-auto-out")' <<<"${selected_ids_json}" >/dev/null; then
        [[ -n "${nativeIPv4Address}" ]] || return 1
        rules_json="$(jq -nc --argjson rules "${rules_json}" --argjson priority "${XRAY_AGENT_NETWORK_POLICY_IPV4_PRIORITY}" --arg source "${nativeIPv4Address}/32" '$rules + [{family:4,priority:$priority,source:$source,table:"main"}]')" || return 1
    fi
    if [[ "${warpDefaultIPv6}" == "true" ]] && jq -e 'any(.[]; . == "native-ipv6-out" or . == "native-auto-out")' <<<"${selected_ids_json}" >/dev/null; then
        [[ -n "${nativeIPv6Address}" ]] || return 1
        rules_json="$(jq -nc --argjson rules "${rules_json}" --argjson priority "${XRAY_AGENT_NETWORK_POLICY_IPV6_PRIORITY}" --arg source "${nativeIPv6Address}/128" '$rules + [{family:6,priority:$priority,source:$source,table:"main"}]')" || return 1
    fi
    jq -nc --argjson rules "${rules_json}" '{schemaVersion:1,rules:$rules}'
}

xray_agent_network_policy_write_state() {
    local state_json="$1"
    local state_path temp_path
    state_path="$(xray_agent_network_policy_state_path)"
    mkdir -p "${state_path%/*}" || return 1
    temp_path="$(mktemp "${state_path}.XXXXXX")" || return 1
    if ! jq . <<<"${state_json}" >"${temp_path}" || ! mv -fT -- "${temp_path}" "${state_path}"; then
        rm -f -- "${temp_path}"
        return 1
    fi
}

xray_agent_network_policy_reconcile_json() {
    local desired_json="$1"
    local current_json changes operation family priority source inverse index failed=false
    local -a undo=()
    current_json="$(xray_agent_network_policy_current_json)" || return 1
    changes="$(jq -nr --argjson old "${current_json}" --argjson new "${desired_json}" '
      (($old.rules - $new.rules)[] | ["del", .family, .priority, .source]),
      ($new.rules[] | . as $rule |
        [(if $old.rules | index($rule) then "keep" else "add" end), .family, .priority, .source])
      | @tsv
    ')" || return 1

    while IFS=$'\t' read -r operation family priority source; do
        [[ -n "${operation}" ]] || continue
        if ! inverse="$(xray_agent_network_policy_change_rule "${operation}" "${family}" "${priority}" "${source}")"; then
            failed=true
            break
        fi
        [[ -z "${inverse}" ]] || undo+=("${inverse}")
    done <<<"${changes}"
    if [[ "${failed}" == false ]] && xray_agent_network_policy_write_state "${desired_json}"; then
        return 0
    fi
    for ((index=${#undo[@]} - 1; index >= 0; index--)); do
        IFS=$'\t' read -r operation family priority source <<<"${undo[index]}"
        if ! xray_agent_network_policy_change_rule "${operation}" "${family}" "${priority}" "${source}" >/dev/null; then
            echoContent red " ---> 恢复 IPv${family} 优先级 ${priority} 的系统规则失败" >&2
        fi
    done
    return 1
}

xray_agent_network_policy_reconcile_egress_policy() {
    local egress_policy_json="$1"
    local desired_json
    desired_json="$(xray_agent_network_policy_desired_json "${egress_policy_json}")" || return 1
    xray_agent_network_policy_reconcile_json "${desired_json}"
}

xray_agent_network_policy_cleanup() {
    xray_agent_network_policy_reconcile_json '{"schemaVersion":1,"rules":[]}'
}
