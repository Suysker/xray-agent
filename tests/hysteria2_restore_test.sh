#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/install.sh"
if [[ ! -x "${XRAY_AGENT_TEST_XRAY_BINARY:-}" ]]; then
    echo 'Set XRAY_AGENT_TEST_XRAY_BINARY for real Hysteria2 restore tests' >&2
    exit 77
fi
test_root="$(mktemp -d)"
trap 'rm -rf -- "${test_root}"' EXIT
XRAY_AGENT_ETC_DIR="${test_root}/runtime"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
XRAY_AGENT_XRAY_BINARY="${XRAY_AGENT_TEST_XRAY_BINARY}"
XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
initVar
nginxConfigPath="${test_root}/nginx/"
inbound="$(xray_agent_hysteria2_inbound_file)"
state="$(xray_agent_hysteria2_hop_state_path)"
archive="${test_root}/import.tar.gz"
payload="${test_root}/payload"
old_root="${payload}${XRAY_AGENT_ETC_DIR}"
old_inbound="${payload}${inbound}"
mkdir -p "${configPath}" "${XRAY_AGENT_TLS_DIR}" "${nginxConfigPath}" "${XRAY_AGENT_ETC_DIR}"/{lib,state,templates}
xray_agent_nginx_test_config() {
    [[ -f "${nginxConfigPath}alone.conf" ]] || { echo unexpected >"$test_root/nginx-call"; return 1; }
    [[ "${fail:-}" != nginx ]]
}
xray_agent_export_xray_network_template_vars() { XRAY_PUBLIC_LISTEN_ADDRESS=127.0.0.1; XRAY_INTERNAL_TARGET_ADDRESS=127.0.0.1; }
xray_agent_refresh_xray_service() { :; }
xray_agent_hysteria2_allow_hop_ports() { :; }
xray_agent_hysteria2_replace_hop_redirects() { ports="$2"; }
systemctl() { [[ "$*" == 'is-active --quiet xray.service' ]]; }
restarts=0
xray_agent_restart_xray_verified() {
    ((restarts+=1))
    if [[ "${fail:-}" == restart ]]; then
        fail=
        return 1
    fi
    xray_agent_xray_config_test
}
pack() {
    xray_agent_backup_manifest_json import test "${payload}" >"${test_root}/manifest.json"
    tar -czf "${archive}" -C "${test_root}" manifest.json payload
}
reject() {
    if xray_agent_backup_restore "${archive}"; then echo "Accepted $1" >&2; exit 1; fi
    cmp "${inbound}" "${test_root}/before.json"
    [[ ! -e "${state}" && ! -e "${XRAY_AGENT_ETC_DIR}/state/custom_rules.json" ]]
}
for entry in install.sh lib/runtime.sh templates/test xray/xray xray/geoip.dat; do
    echo current >"${XRAY_AGENT_ETC_DIR}/${entry}"
    mkdir -p "${old_root}/$(dirname "${entry}")"
    echo obsolete >"${old_root}/${entry}"
done
TLSDomain=example.org
Hysteria2MasqueradeURL=https://example.org/
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=${TLSDomain}" \
    -keyout "${XRAY_AGENT_TLS_DIR}/example.org.key" -out "${XRAY_AGENT_TLS_DIR}/example.org.crt" 2>/dev/null
xray_agent_render_hysteria2_inbound '[{"auth":"alice"}]' '{}' '{"tcpMptcp":false}'
xray_agent_xray_config_test
cp "${inbound}" "${test_root}/before.json"
Port=1443
xray_agent_render_dokodemo_port 2443
extra_file="$(xray_agent_extra_port_files)"
xray_agent_backup_collect_payload "${test_root}/previous"
xray_agent_json_update_file "${extra_file}" '.inbounds[0].settings.port=8443'
xray_agent_backup_restore_payload "${test_root}/previous" rollback
jq -e '.inbounds[0].settings.port==1443' "${extra_file}" >/dev/null || { echo 'Extra port target not rolled back' >&2; exit 1; }
new_archive="$(xray_agent_backup_create test true)"
tar -tzf "${new_archive}" | grep -F "/${extra_file##*/}" >/dev/null
if tar -tzf "${new_archive}" | grep -E '/(install.sh|lib/|templates/|xray/xray|xray/geoip.dat)$'; then
    echo 'Backup included runtime files' >&2
    exit 1
fi
mkdir -p "${old_root}"/{xray/conf,profiles/nginx,profiles/subscription}
cp -a "${XRAY_AGENT_TLS_DIR}" "${old_root}/"
echo '{"rules":[{"id":1,"name":"example","behavior":"domain","format":"mrs","url":"https://example.org/test.mrs"}]}' >"${old_root}/profiles/subscription/custom_rules.json"
xray_agent_nginx_default_reverse_proxy_json >"${old_root}/profiles/nginx/reverse_proxies.custom.json"
pack
reject 'empty configuration'
jq '.inbounds[0].streamSettings.finalmask.quicParams.udpHop={ports:"21000-21010"}' "${inbound}" >"${old_inbound}"
echo invalid >"${old_root}/xray/conf/unsafe.sh"
pack
reject 'unexpected file in configuration'
rm "${old_root}/xray/conf/unsafe.sh"
ln -s "${test_root}/before.json" "${old_root}/xray/conf/unsafe.json"
pack
reject 'archive link'
rm "${old_root}/xray/conf/unsafe.json"
cp "${old_inbound}" "${old_root}/xray/conf/03_VLESS_WS_inbounds.json"
pack
reject 'retired WebSocket inbound'
rm "${old_root}/xray/conf/03_VLESS_WS_inbounds.json"
printf 'invalid\n' >"${old_root}/tls/example.org.crt"
pack
reject 'invalid archived certificate'
cp "${XRAY_AGENT_TLS_DIR}/example.org.crt" "${old_root}/tls/"
xray_agent_json_update_file "${old_inbound}" '.inbounds[0].streamSettings.finalmask.quicParams.udpHop.interval = 0'
pack
reject 'invalid interval'
xray_agent_json_update_file "${old_inbound}" 'del(.inbounds[0].streamSettings.finalmask.quicParams.udpHop.interval)'
pack
if [[ -x "${XRAY_AGENT_TEST_OLD_CORE:-}" ]]; then
    ctlPath="${XRAY_AGENT_TEST_OLD_CORE}"
    reject 'unsupported core'
    ctlPath="${XRAY_AGENT_TEST_XRAY_BINARY}"
fi
fail=nginx
nginx() { echo "nginx version: nginx/1.26.3" >&2; }
xray_agent_confirm_danger() { return 0; }
mkdir -p "$payload$nginxConfigPath"
(
    nginxConfigPath="$payload$nginxConfigPath"
    networkDetected=true
    loopbackIPv4=true
    routeIPv4=true
    domain=example.org
    path=reverse
    xray_agent_nginx_active_upstream_url() { echo http://127.0.0.1:8080; }
    xray_agent_render_nginx_alone_conf install
)
pack
reject 'invalid Nginx configuration'
[[ ! -e "${nginxConfigPath}alone.conf" ]]
rm "$payload${nginxConfigPath}alone.conf"
pack
fail=restart
reject 'unsuccessful restart'
[[ -z "${ports}" && "${restarts}" -ge 2 ]]
rm "${XRAY_AGENT_TLS_DIR}/example.org.crt"
xray_agent_backup_restore "${archive}"
[[ ! -e "$test_root/nginx-call" ]]
jq -e '.inbounds[0].streamSettings.finalmask == null' "${inbound}" >/dev/null
jq -e '.ports == "21000-21010" and .interval == 30' "${state}" >/dev/null
[[ "${ports}" == 21000-21010 ]]
cmp "${old_root}/profiles/subscription/custom_rules.json" "${XRAY_AGENT_ETC_DIR}/state/custom_rules.json"
cmp "${old_root}/profiles/nginx/reverse_proxies.custom.json" "${XRAY_AGENT_ETC_DIR}/state/reverse_proxies.custom.json"
for entry in install.sh lib/runtime.sh templates/test xray/xray xray/geoip.dat; do
    [[ "$(<"${XRAY_AGENT_ETC_DIR}/${entry}")" == current ]]
done
xray_agent_xray_config_test
printf 'Hysteria2 data-only restore checks passed\n'
