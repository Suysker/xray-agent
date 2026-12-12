#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/install.sh"
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
XRAY_AGENT_ETC_DIR="${work}/runtime"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
XRAY_AGENT_XRAY_BINARY="${XRAY_AGENT_TEST_XRAY_BINARY:?set XRAY_AGENT_TEST_XRAY_BINARY}"
initVar
nginxConfigPath="${work}/nginx/"
mkdir -p "${configPath}" "${nginxConfigPath}" "${XRAY_AGENT_ETC_DIR}/state" "${XRAY_AGENT_TLS_DIR}"
networkDetected=true
loopbackIPv4=true
routeIPv4=true
domain=example.org
TLSDomain="${domain}"
path=existing
Port=1443
UUID=11111111-1111-4111-8111-111111111111
VLESSDecryption=none
xray_agent_load_install_profile tls_vision_xhttp
XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=vless_tcp_tls,vless_xhttp
tls="${configPath}02_VLESS_TCP_inbounds.json"
http="$(xray_agent_xhttp_inbound_file)"
retired="${configPath}03_VLESS_WS_inbounds.json"
proxy="$(xray_agent_nginx_reverse_proxy_file)"
xray_agent_render_install_profile_protocol vless_tcp_tls false
xray_agent_render_install_profile_protocol vless_xhttp false
xray_agent_json_update_file "${tls}" '.inbounds[0] |= (.sniffing.enabled=false | .sniffing.routeOnly=true | .streamSettings.sockopt.tcpFastOpen=false)'
xray_agent_json_update_file "${http}" '.inbounds[0] |= (.streamSettings.xhttpSettings.mode="packet-up" | del(.sniffing.metadataOnly))'
xray_agent_render_install_profile_protocol vless_tcp_tls false
jq -e '.inbounds[0] | .sniffing.enabled==false and .sniffing.routeOnly==true and .streamSettings.sockopt.tcpFastOpen==false' "${tls}" >/dev/null
xray_agent_render_install_profile_protocol vless_xhttp false
jq -e '.inbounds[0] | .sniffing.enabled and .sniffing.metadataOnly==false and .streamSettings.sockopt.tcpFastOpen and .streamSettings.xhttpSettings.mode=="packet-up"' "${http}" >/dev/null
echo "overrides and defaults passed"

printf '{"version":9,"sites":[]}\n' >"${proxy}"
if xray_agent_nginx_reverse_proxy_json; then exit 1; fi
if xray_agent_nginx_apply_reverse_proxy_update "$(xray_agent_nginx_default_reverse_proxy_json)"; then exit 1; fi
jq -e '.version==9' "${proxy}" >/dev/null
printf '{"version":1,"sites":[{"mode":"http_fallback","server_name":"example.org","upstream":"http://localhost:8080","enabled":false}]}\n' >"${proxy}"
xray_agent_nginx_reverse_proxy_json | jq -e '.sites[0].enabled==false and .frontdoor.proxy_protocol=="auto"' >/dev/null

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=example.org -days 1 \
    -out "${XRAY_AGENT_TLS_DIR}/example.org.crt" -keyout "${XRAY_AGENT_TLS_DIR}/example.org.key"
xray_agent_json_update_file "${tls}" '.inbounds[0].settings.fallbacks |= ([{path:"/existingws",dest:"127.0.0.1:31297",xver:1}] + .)'
jq '.inbounds[0] |= (.protocol="vless" | .streamSettings.network="ws" | .port=31297 | .settings.clients[0].id="another")' "${http}" >"${retired}"
if xray_agent_validate_config_source; then exit 1; fi
xray_agent_json_update_file "${retired}" '.inbounds[0].settings.clients[0].id=$id' --arg id "${UUID}"
if xray_agent_prepare_core_upgrade <<<n; then exit 1; fi
[[ -f "${retired}" ]]
xray_agent_prepare_core_upgrade <<<y
xray_agent_stage_core_config "${ctlPath}" "${work}/next"
[[ -f "${retired}" && ! -e "${work}/next/${retired##*/}" ]]
jq -e '.inbounds[0] | (.settings.fallbacks | length)==1 and .streamSettings.sockopt.tcpFastOpen==false' "${work}/next/${tls##*/}" >/dev/null
"${ctlPath}" run -test -confdir "${work}/next"
xray_agent_switch_core_config "${work}/next" "${work}/prior"
xray_agent_stage_core_config "${ctlPath}" "${work}/repeat"
diff -r "${configPath}" "${work}/repeat"
xray_agent_restore_core_config "${work}/prior"
[[ -f "${retired}" ]]
echo "migration approval, idempotence and rollback passed"

rm "${retired}"
xray_agent_json_update_file "${tls}" '.inbounds[0].settings.fallbacks |= .[1:]'
printf '{' >"$(xray_agent_egress_policy_path)"
if xray_agent_validate_config_source; then exit 1; fi
rm "$(xray_agent_egress_policy_path)"
printf '{"routing":{"rules":[{"domain":["private.example"]}]}}' >"${configPath}09_routing.json"
if xray_agent_validate_config_source; then exit 1; fi
rm "${configPath}09_routing.json"
cp "${tls}" "${work}/before"
xray_agent_dispatch_install_profile_step() {
    touch "${work}/entered"
    printf '{' >"${tls}"
    return 1
}
systemctl() { return 1; }
xray_agent_confirm_danger() { return 0; }
if xray_agent_run_install_profile tls_vision_xhttp; then exit 1; fi
[[ -f "${work}/entered" ]]
cmp "${tls}" "${work}/before"
echo "configuration upgrade tests passed"
