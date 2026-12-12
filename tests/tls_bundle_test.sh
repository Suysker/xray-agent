#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/install.sh"
test_root="$(mktemp -d)"
trap 'rm -rf -- "${test_root}"' EXIT

primary_id=1c27cc0c-e07f-48c4-83ca-f3aed66ca2c5
second_id=78fea94a-45bc-4b8e-86cb-05bb8345c738
test_core="${XRAY_AGENT_TEST_XRAY_BINARY:-}"

xray_agent_prepare_uuid() { UUID="${primary_id}"; }
xray_agent_prepare_vless_encryption() { VLESSDecryption=none; }
xray_agent_prepare_tls_ech() { :; }
xray_agent_render_common_xray_configs() { :; }
systemctl() { [[ "$*" == "show -p ActiveState --value xray.service" ]] && echo inactive; }
xray_agent_restart_xray_verified() { :; }
xray_agent_staged_config_test() {
    local configPath="$1/"
    local tls_file="${configPath}02_VLESS_TCP_inbounds.json"
    xray_agent_xray_config_test
}
reloadCore() { :; }

xray_agent_xray_config_test() {
    [[ -n "${test_core}" ]] || return 0
    xray_agent_json_update_file "${tls_file}" '
        .inbounds[0].streamSettings.tlsSettings.certificates[0] |=
          (.certificateFile = $crt | .keyFile = $key)
    ' --arg crt "${test_root}/test.crt" --arg key "${test_root}/test.key"
    "${test_core}" run -test -confdir "${configPath}"
}

if [[ -n "${test_core}" ]]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -subj /CN=tls.example.org -days 1 -out "${test_root}/test.crt" -keyout "${test_root}/test.key"
fi

setup_case() {
    XRAY_AGENT_ETC_DIR="${test_root}/$1"
    XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
    XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
    XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
    initVar
    ctlPath="${test_core}"
    nginxConfigPath="${XRAY_AGENT_ETC_DIR}/nginx/"
    mkdir -p "${configPath}" "${nginxConfigPath}"
    printf 'server_name tls.example.org;\n' >"${nginxConfigPath}alone.conf"
    networkDetected=true
    loopbackIPv4=true
    routeIPv4=true
    path=example
    Port=443
    TLSDomain=tls.example.org
    tls_file="${configPath}02_VLESS_TCP_inbounds.json"
}

render_tls() {
    xray_agent_load_install_profile tls_vision_xhttp
    [[ "${XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS}" == vless_tcp_tls,vless_xhttp,hysteria2 ]]
    XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS="${XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS%,hysteria2}"
    xray_agent_render_tls_bundle
    xray_agent_prepare_account_export
}

setup_case fresh
(
    touch "${configPath}unmanaged_07_VLESS_Reality_TCP_inbounds.json"
    readInstallType
    readInstallProtocolType
    [[ -z "$coreInstallType$currentInstallProtocolType" ]]
)
rm "${configPath}unmanaged_07_VLESS_Reality_TCP_inbounds.json"
[[ "$(xray_agent_print_install_menu_items)" != *WS* ]]
render_tls
inbounds=("${configPath}"*inbounds.json)
[[ "${#inbounds[@]}" == 2 ]]
jq -e '.inbounds[0].settings.fallbacks == [{dest:"127.0.0.1:31300",xver:1}]' "${tls_file}" >/dev/null
[[ "${path}" == example && "${UUID}" == "${primary_id}" ]]
uris="$(xray_agent_subscription_build_uri_list "${primary_id}")"
[[ "${uris}" == *'type=xhttp'*'path=%2Fexample&'* && "${uris}" != *'type=ws'* ]]
yaml="$(xray_agent_build_clash_subscription "${primary_id}")"
[[ "${yaml}" == *'path: "/example"'* && "${yaml}" != *'network: ws'* ]]
[[ "${uris}" == *'mode=auto'* && "${yaml}" == *'mode: "auto"'* ]]
(
    xray_agent_build_vless_uri() { [[ "$1" == vless_tcp_tls ]] && echo good || return 1; }
    if partial="$(xray_agent_subscription_build_uri_list "$primary_id")" || [[ -n "$partial" ]]; then exit 1; fi
)

(
    nginx() { echo 'nginx version: nginx/1.26.3' >&2; }
    xray_agent_nginx_active_upstream_url() { echo http://127.0.0.1:8080; }
    if xray_agent_render_nginx_alone_conf install; then exit 1; fi
    grep -Fxq 'server_name tls.example.org;' "${nginxConfigPath}alone.conf"
    rm "${nginxConfigPath}alone.conf"
    xray_agent_render_nginx_alone_conf install
    jq -e '.inbounds[0].streamSettings.xhttpSettings.mode=="auto"' "$(xray_agent_xhttp_inbound_file)" >/dev/null
    RealityPublicKey=testKey
    RealityServerNames=example.net
    RealityPort=8443
    XRAY_AGENT_SUBSCRIPTION_REALITY_ADDRESS=192.0.2.44
    coreInstallType=3
    currentInstallProtocolType=078
    for XHTTPMode in auto packet-up stream-one; do
        expected="${XHTTPMode}"
        if [[ "${XHTTPMode}" == auto ]]; then expected=stream-up; fi
        uri="$(xray_agent_vless_profile_share_uri vless_xhttp "${primary_id}" tls)"
        [[ "${uri}" == *"&mode=${expected}#"* ]]
        yaml="$(xray_agent_build_clash_subscription "${primary_id}")"
        python3 -c '
import sys, yaml
nodes = yaml.safe_load(sys.stdin)["proxies"]
modes = {("reality-opts" in node): node["xhttp-opts"]["mode"] for node in nodes if "xhttp-opts" in node}
assert modes == {False: sys.argv[1], True: sys.argv[2]}, modes
' "${expected}" "${XHTTPMode}" <<<"${yaml}"
    done
)

xray_agent_json_update_file "$(xray_agent_xhttp_inbound_file)" '.inbounds[0].streamSettings.xhttpSettings.path = "/other"'
readConfigHostPathUUID
uris="$(xray_agent_subscription_build_uri_list "${primary_id}")"
yaml="$(xray_agent_build_clash_subscription "${primary_id}")"
[[ "${uris}" == *'path=%2Fother&'* && "${yaml}" == *'path: "/other"'* ]]

xray_agent_json_update_file "${tls_file}" '.inbounds[0].settings.clients[0].email = "retained"'
addUser <<<"1
${second_id}"
jq -e --arg id "${second_id}" '.inbounds[0].settings.clients[1] == {id:$id,flow:"xtls-rprx-vision"}' "${tls_file}" >/dev/null
jq -e --arg id "${second_id}" '.inbounds[0].settings.clients[1] == {id:$id}' "$(xray_agent_xhttp_inbound_file)" >/dev/null
[[ "$(xray_agent_subscription_users)" == "$(printf '%s\n' "${primary_id}" "${second_id}")" ]]
xray_agent_xray_config_test
removeUser <<< $'2\ny'
for inbound in "${configPath}"*inbounds.json; do
    jq -e --arg id "${primary_id}" '.inbounds[0].settings.clients | map(.id) == [$id]' "${inbound}" >/dev/null
done
jq -e '.inbounds[0].settings.clients[0].email == "retained"' "${tls_file}" >/dev/null
xray_agent_xray_config_test
(
    xray_agent_json_update_file "$(xray_agent_xhttp_inbound_file)" '.inbounds[0].settings.clients[0].id=$other' --arg other "$second_id"
    if xray_agent_subscription_print_universal <<<0 >"$test_root/mismatched"; then exit 1; fi
    if xray_agent_subscription_print_clash <<<$'0\n' >>"$test_root/mismatched"; then exit 1; fi
    if grep -Eq 'vless://|^proxies:' "$test_root/mismatched"; then exit 1; fi
)
xray_agent_json_update_file "$(xray_agent_xhttp_inbound_file)" '.inbounds[0].settings.clients[0].id=$id' --arg id "$primary_id"

if [[ "$(xray_agent_account_protocol_matrix)" == *WS* ]] ||
    xray_agent_generate_clients_json UNKNOWN "${primary_id}" >/dev/null 2>&1; then
    echo 'Unsupported protocols still appear in accounts or accept clients' >&2
    exit 1
fi

custom_rules="${XRAY_AGENT_ETC_DIR}/state/custom_rules.json"
[[ "$(xray_agent_subscription_custom_rules_file)" == "${custom_rules}" ]]
xray_agent_subscription_default_rule_lines >/dev/null
[[ ! -e "${custom_rules}" ]]
next_id="$(xray_agent_subscription_next_custom_rule_id)"
xray_agent_subscription_append_custom_rule "${next_id}" sample domain mrs https://example.org/sample DIRECT
xray_agent_subscription_append_custom_rule "$(xray_agent_subscription_next_custom_rule_id)" other classical yaml https://example.org/other PROXY
jq -e '[.rules[].name] == ["sample","other"]' "${custom_rules}" >/dev/null
selection="$(xray_agent_subscription_select_rule_lines <<<"${next_id}")"
[[ "${selection}" == *'|sample|domain|mrs|https://example.org/sample|DIRECT' ]]
for damaged in '' '{' '{}' '{"rules":"wrong"}' '{"rules":[{}]}' '{"rules":[]} {"rules":[]}'; do
    printf '%s' "${damaged}" >"${custom_rules}"
    cp "${custom_rules}" "${test_root}/damaged"
    if xray_agent_subscription_next_custom_rule_id >/dev/null 2>&1 ||
        xray_agent_subscription_select_rule_lines <<<"" >/dev/null 2>&1 ||
        xray_agent_build_clash_subscription "${primary_id}" >"${test_root}/subscription" 2>/dev/null ||
        xray_agent_subscription_append_custom_rule 99 sample domain mrs https://example.org/sample DIRECT >/dev/null 2>&1; then
        echo "Accepted damaged custom rules: ${damaged}" >&2
        exit 1
    fi
    [[ ! -s "${test_root}/subscription" ]]
    cmp "${custom_rules}" "${test_root}/damaged"
done

printf '{"inbounds":[{"settings":{"clients":[{"id":"%s"}]},"streamSettings":{"realitySettings":{"serverNames":["example.org"]}}}]}\n' \
    "${second_id}" >"${configPath}07_VLESS_Reality_TCP_inbounds.json"
if xray_agent_prepare_account_export; then exit 1; fi
readInstallType
readInstallProtocolType
readConfigHostPathUUID
[[ "${coreInstallType}" == 3 && "${UUID}" == "${primary_id}" && "${path}" == other ]]
xray_agent_load_install_profile reality_vision_xhttp
[[ "$(xray_agent_reality_fallbacks_json)" == '[{"dest":"127.0.0.1:31305","xver":0}]' ]]

printf 'TLS bundle tests passed\n'
