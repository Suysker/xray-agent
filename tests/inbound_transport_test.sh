#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/install.sh"
test_root="$(mktemp -d)"
trap 'rm -rf -- "${test_root}"' EXIT
XRAY_AGENT_ETC_DIR="${test_root}"
XRAY_AGENT_XRAY_DIR="${test_root}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
initVar
ctlPath="${XRAY_AGENT_XRAY_DIR}/xray"
nginxConfigPath="${test_root}/nginx/"
mkdir -p "${configPath}" "${nginxConfigPath}"
networkDetected=true
routeIPv4=true
loopbackIPv4=true
domain=example.org
TLSDomain="${domain}"
path=transport-test
Port=1443
UUID=11111111-1111-4111-8111-111111111111
VLESSDecryption=none
XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=vless_tcp_tls,vless_xhttp
tls_file="${configPath}02_VLESS_TCP_inbounds.json"
xhttp_file="$(xray_agent_xhttp_inbound_file)"
nginx_file="${nginxConfigPath}alone.conf"
xray_agent_nginx_active_upstream_url() { echo http://127.0.0.1:8080; }
nginx() { echo "nginx version: nginx/${test_nginx_version}" >&2; }
test_nginx_version=1.26.3
xray_agent_render_nginx_alone_conf install
grep -Fq 'http2 on;' "${nginx_file}"
xray_agent_render_install_profile_protocol vless_tcp_tls true >/dev/null
xray_agent_render_install_profile_protocol vless_xhttp false >/dev/null
jq -e '.inbounds[0] | .listen == "127.0.0.1" and .settings.fallbacks[-1].xver == 1
    and (.streamSettings.sockopt | .tcpMptcp == false and (has("tcpNoDelay") | not) and (has("trustedXForwardedFor") | not))' "${tls_file}" >/dev/null
grep -Eq 'listen 127.0.0.1:31300 .*proxy_protocol' "${nginx_file}"
grep -Fq 'grpc_set_header X-Forwarded-For $proxy_protocol_addr;' "${nginx_file}"
jq -e '.inbounds[0].streamSettings.sockopt.trustedXForwardedFor == ["X-Forwarded-For"]' "${xhttp_file}" >/dev/null
cp "$nginx_file" "$test_root/managed"
echo 'server { listen 8080; }' >>"$nginx_file"
xray_agent_render_install_profile_protocol vless_xhttp false >/dev/null
jq -e '.inbounds[0].streamSettings.sockopt.trustedXForwardedFor == null' "$xhttp_file" >/dev/null
mv "$test_root/managed" "$nginx_file"

touch "$(xray_agent_xray_conf_file 07_VLESS_Reality_TCP_inbounds.json)"
xray_agent_render_install_profile_protocol vless_xhttp false >/dev/null
jq -e '.inbounds[0].streamSettings.sockopt.trustedXForwardedFor == null' "${xhttp_file}" >/dev/null
rm "$(xray_agent_xray_conf_file 07_VLESS_Reality_TCP_inbounds.json)"
xray_agent_json_update_file "${tls_file}" '.inbounds[0].settings.fallbacks[-1].xver = 0'
test_nginx_version=1.22.1
xray_agent_render_nginx_alone_conf current
grep -Eq 'listen .* http2' "${nginx_file}"
if grep -Eq 'listen .*proxy_protocol' "${nginx_file}"; then
    echo 'legacy fallback cannot send a PROXY header' >&2
    exit 1
fi
xray_agent_nginx_sync_xray_proxy_protocol false
jq -e '.inbounds[0] | .listen == "0.0.0.0" and .streamSettings.sockopt.acceptProxyProtocol == false' "${tls_file}" >/dev/null

XRAY_AGENT_PROFILE_DIR="${test_root}/profiles"
xray_agent_render_nginx_stream_conf y
cp "${nginxConfigPath}alone.stream" "${test_root}/prior-stream"
xray_agent_nginx_test_config() { return 0; }
xray_agent_xray_config_test() { touch "$test_root/rejected"; return 1; }
systemctl() { echo "unexpected activation" >&2; exit 1; }
xray_agent_xray_binary_ready() { return 0; }
cp "${tls_file}" "${test_root}/prior-tls"
cp "${nginx_file}" "${test_root}/prior-nginx"
if xray_agent_nginx_apply_reverse_proxy_update "$(xray_agent_nginx_default_reverse_proxy_json)"; then exit 1; fi
[[ ! -e "$(xray_agent_nginx_reverse_proxy_file)" ]]
cmp "${test_root}/prior-tls" "${tls_file}"
cmp "${test_root}/prior-nginx" "${nginx_file}"
[[ -f "$test_root/rejected" ]]
cmp "${test_root}/prior-stream" "${nginxConfigPath}alone.stream"
rm "${nginxConfigPath}alone.stream"

coreInstallType=1
xray_agent_tool_status_header() { :; }
systemctl() { [[ "$1" == show ]] && echo active; }
xray_agent_staged_config_test() { jq -e '.inbounds | length == 1' "$1/"*_inbounds.json >/dev/null; }
xray_agent_restart_xray_verified() { echo restart >>"${test_root}/events"; }
xray_agent_json_update_file "${xhttp_file}" '.inbounds[0].streamSettings.sockopt.tcpMptcp = true'
xray_agent_warn_inbound_safety >"${test_root}/warning"
grep -Fq '菜单 11' "${test_root}/warning"
grep -Fq 'GODEBUG=multipathtcp=0' "${XRAY_AGENT_TEMPLATE_DIR}/systemd/xray.service.tpl"
manageSockopt <<<1 >"${test_root}/menu"
jq -se 'all(.[].inbounds[]; .streamSettings.sockopt.tcpMptcp == false)' "${configPath}"*_inbounds.json >/dev/null
[[ "$(<"${test_root}/events")" == restart ]]
manageSockopt <<<1 >/dev/null
[[ "$(<"${test_root}/events")" == restart ]]
jq -e '.inbounds[0].streamSettings.sockopt.tcpMptcp == false' "${tls_file}" >/dev/null
echo 'inbound transport tests passed'
