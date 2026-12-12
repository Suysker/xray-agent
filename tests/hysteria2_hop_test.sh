#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/install.sh"
test_root="$(mktemp -d)"
trap 'rm -rf -- "${test_root}"' EXIT
XRAY_AGENT_ETC_DIR="${test_root}/runtime"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
initVar
nginxConfigPath="${test_root}/nginx/"
mkdir -p "${configPath}" "${nginxConfigPath}"
inbound="$(xray_agent_hysteria2_inbound_file)"
state="${XRAY_AGENT_ETC_DIR}/state/hysteria2-hop.json"
failure=
rules=
hook=
checkBTPanel() { :; }
xray_agent_nginx_frontdoor_enabled() { return 1; }
xray_agent_nginx_test_config() { return 0; }
xray_agent_require_supported_core() { return 0; }
systemctl() { return 1; }
xray_agent_export_xray_network_template_vars() { XRAY_PUBLIC_LISTEN_ADDRESS=127.0.0.1; }
xray_agent_hysteria2_allow_hop_ports() { :; }
xray_agent_hysteria2_remove_hop_redirects() {
    [[ -n "$1" ]] || return 0
    [[ "${failure}" != remove ]] || return 1
    rules=
}
xray_agent_hysteria2_apply_hop_redirects() {
    [[ "${failure}" != redirect || "$1" == 21000-21010 ]] || return 1
    rules="$1"
}
xray_agent_hysteria2_hop_redirect_state() {
    [[ -n "${rules}" ]] && echo normal || echo disabled
}
xray_agent_refresh_xray_service() {
    readConfigHostPathUUID || return 1
    hook="${Hysteria2HopPorts}"
    [[ "${failure}" != refresh || "${hook}" == 21000-21010 ]]
}
xray_agent_xray_config_test() { [[ "${failure}" != config ]]; }
xray_agent_restart_xray_verified() {
    if [[ "${failure}" == reload ]]; then
        failure=
        return 1
    fi
    return 0
}
reloadCore() { xray_agent_restart_xray_verified; }
xray_agent_confirm_action() { return 0; }
assert_hop() {
    readConfigHostPathUUID
    [[ "${Hysteria2HopPorts}" == "$1" && "${Hysteria2HopInterval}" == "$2" ]]
    [[ "${rules}" == "$1" && "${hook}" == "$1" ]]
    if [[ -f "${inbound}" ]]; then
        jq -e '.inbounds[0].streamSettings.finalmask.quicParams.udpHop == null' "${inbound}" >/dev/null
    fi
}

(
    checkSystem() { :; }
    checkCPUVendor() { :; }
    xray_agent_bootstrap_state() { return 1; }
    xray_agent_route_args() { echo unsafe; }
    menu() { echo unsafe; }
    xray_agent_backup_menu() { echo recovery; }
    if xray_agent_main RefreshXrayService; then echo 'Bootstrap failure ignored' >&2; exit 1; fi
    [[ "$(xray_agent_main <<<16)" == *recovery* ]]
    if xray_agent_main <<<12; then exit 1; fi
)
Hysteria2HopPorts=21000-21010
Hysteria2HopInterval=25
[[ -z "$(xray_agent_hysteria2_finalmask_suffix)" ]] || { echo 'Hop-only configuration emitted a core finalmask' >&2; exit 1; }
Hysteria2BrutalUpMbps=50
Hysteria2MasqueradeURL=https://example.org/
TLSDomain=example.org
xray_agent_render_hysteria2_inbound '[{"auth":"alice","email":"owner@example.org","level":0}]' '{"enabled":false,"routeOnly":true}' '{"tcpMptcp":false}'
mkdir -p "${XRAY_AGENT_TLS_DIR}"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=${TLSDomain}" \
    -keyout "${XRAY_AGENT_TLS_DIR}/example.org.key" -out "${XRAY_AGENT_TLS_DIR}/example.org.crt" 2>/dev/null
jq -e '.inbounds[0].streamSettings.finalmask.quicParams == {congestion:"brutal",brutalUp:"50 mbps"}' "${inbound}" >/dev/null
xray_agent_json_update_file "${inbound}" '.inbounds[0].streamSettings.finalmask.quicParams.udpHop={ports:"21000-21010",interval:25}'
legacy_backup="$(xray_agent_backup_create legacy true)"
rules=21000-21010
hook=21000-21010
readConfigHostPathUUID
[[ -z "${Hysteria2HopPorts}" ]] || { echo 'Runtime read obsolete udpHop instead of independent state' >&2; exit 1; }
Hysteria2HopPorts=untouched
Hysteria2HopInterval=untouched
failure=config
if xray_agent_hysteria2_migrate_hop_state; then exit 1; fi
[[ ! -e "${state}" ]]
jq -e '.inbounds[0].streamSettings.finalmask.quicParams.udpHop.interval == 25' "${inbound}" >/dev/null
failure=
xray_agent_hysteria2_migrate_hop_state
xray_agent_hysteria2_migrate_hop_state
[[ "${Hysteria2HopPorts}" == untouched && "${Hysteria2HopInterval}" == untouched ]]
assert_hop 21000-21010 25
[[ -s "${state}" && "${Hysteria2BrutalUpMbps}" == 50 && "${UUID}" == alice ]]
[[ "$(xray_agent_build_hysteria2_uri alice)" == *'&mport=21000-21010#alice' ]]
yaml="$(currentInstallProtocolType=9 xray_agent_build_clash_subscription alice)"
[[ "${yaml}" == *'ports: "21000-21010"'* && "${yaml}" == *'hop-interval: 25'* ]]
cp "${inbound}" "${test_root}/migrated"
cp "${state}" "${test_root}/saved"
xray_agent_json_update_file "${inbound}" '.inbounds[0].streamSettings.finalmask.quicParams.udpHop={ports:"30000",interval:45}'
xray_agent_hysteria2_migrate_hop_state
assert_hop 21000-21010 25
printf '%s\n' '{"ports":"65536","interval":5}' >"${state}"
if readConfigHostPathUUID; then echo 'Invalid stored ports accepted' >&2; exit 1; fi
[[ -z "${Hysteria2HopPorts}" ]]
invalid_backup="$(xray_agent_backup_create invalid true)"
cp "${test_root}/saved" "${state}"
if xray_agent_backup_restore "${invalid_backup}"; then exit 1; fi
assert_hop 21000-21010 25
for failure in config redirect remove refresh reload; do
    if xray_agent_hysteria2_apply_hop_config enable 31000 40; then
        echo "Expected failure: ${failure}" >&2
        exit 1
    fi
    assert_hop 21000-21010 25
    cmp "${state}" "${test_root}/saved"
    cmp "${inbound}" "${test_root}/migrated"
done
failure=
if xray_agent_hysteria2_apply_hop_config enable 31000 4; then exit 1; fi
xray_agent_hysteria2_apply_hop_config enable 30000-30010,31000 40
assert_hop 30000-30010,31000 40
cmp "${inbound}" "${test_root}/migrated"
new_backup="$(xray_agent_backup_create manual true)"
xray_agent_hysteria2_apply_hop_config disable
assert_hop '' ''
disabled_backup="$(xray_agent_backup_create disabled true)"
[[ "$(xray_agent_build_hysteria2_uri alice)" != *mport* ]]
yaml="$(currentInstallProtocolType=9 xray_agent_build_clash_subscription alice)"
[[ "${yaml}" == *'type: hysteria2'* && "${yaml}" != *hop-interval* ]]
xray_agent_backup_restore "${new_backup}"
assert_hop 30000-30010,31000 40
printf '{}\n' >"${XRAY_AGENT_ETC_DIR}/state/egress-policy.json"
xray_agent_backup_restore "${legacy_backup}"
[[ -f "${XRAY_AGENT_ETC_DIR}/state/egress-policy.json" ]] || { echo 'Legacy restore dropped unrelated policies' >&2; exit 1; }
assert_hop 21000-21010 25
cp "${inbound}" "${test_root}/before-reconfigure"
failure=redirect
if xray_agent_backup_restore "${new_backup}"; then exit 1; fi
assert_hop 21000-21010 25
failure=
readInstallType() { coreInstallType=1; }

xray_agent_prepare_uuid() { UUID=alice; }
xray_agent_prepare_vless_encryption() { :; }
xray_agent_prepare_tls_ech() { ECHServerKeys=; }
xray_agent_render_common_xray_configs() { :; }
xray_agent_hysteria2_prepare_runtime() {
    Hysteria2HopPorts=32000
    Hysteria2HopInterval=45
    Hysteria2MasqueradeURL=https://new.example.org/
    Hysteria2Port=443
}
xray_agent_load_install_profile tls_vision_xhttp
XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=hysteria2
XRAY_AGENT_INSTALL_PROFILE_STEPS=render_tls_bundle,reload_core
failure=redirect
if xray_agent_hysteria2_enable_or_reconfigure; then exit 1; fi
assert_hop 21000-21010 25
for failure in config redirect reload; do
    if xray_agent_run_install_profile_steps; then exit 1; fi
    assert_hop 21000-21010 25
    cmp "${inbound}" "${test_root}/before-reconfigure"
done
failure=
xray_agent_run_install_profile_steps
assert_hop 32000 45
[[ "${Hysteria2MasqueradeURL}" == https://new.example.org/ ]]
xray_agent_backup_restore "${disabled_backup}"
assert_hop '' ''
xray_agent_hysteria2_enable_or_reconfigure
assert_hop 32000 45
jq -e '.inbounds[0] | .sniffing.enabled == false and .sniffing.routeOnly == true and .settings.clients[0].email == "owner@example.org"' "${inbound}" >/dev/null
failure=reload
if xray_agent_hysteria2_uninstall; then exit 1; fi
assert_hop 32000 45
failure=
xray_agent_hysteria2_uninstall
assert_hop '' ''
[[ ! -e "${inbound}" && ! -e "${state}" ]]
printf 'Hysteria2 hop tests passed\n'
