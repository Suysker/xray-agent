#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/install.sh"
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
export TMPDIR="${work}"
XRAY_AGENT_ETC_DIR="${work}/runtime"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
XRAY_AGENT_XRAY_BINARY="${XRAY_AGENT_XRAY_DIR}/xray"
XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
XRAY_AGENT_SERVICE_FILE="${work}/xray.service"
initVar
nginxConfigPath="${work}/nginx/"
mkdir -p "${configPath}" "${nginxConfigPath}" "${XRAY_AGENT_TLS_DIR}"
cp "${XRAY_AGENT_TEST_XRAY_BINARY:?}" "${ctlPath}"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=example.org \
    -days 1 -out "${XRAY_AGENT_TLS_DIR}/example.org.crt" -keyout "${XRAY_AGENT_TLS_DIR}/example.org.key"
networkDetected=true
routeIPv4=true
loopbackIPv4=true
fault=
events="${work}/events"
tls="${configPath}02_VLESS_TCP_inbounds.json"
reality="${configPath}07_VLESS_Reality_TCP_inbounds.json"
http="$(xray_agent_xhttp_inbound_file)"
hy="$(xray_agent_hysteria2_inbound_file)"
: >"${events}"

xray_agent_tool_status_header() { :; }
xray_agent_reality_target_pq_status_json() { echo '{"summary":"unsuitable","reason":"short chain","mldsa65_allowed":false}'; }
xray_agent_hysteria2_prepare_runtime() { Hysteria2MasqueradeURL=https://example.org; }
xray_agent_hysteria2_replace_hop_redirects() { :; }
xray_agent_hysteria2_apply_hop_redirects() { :; }
xray_agent_hysteria2_remove_hop_redirects() { :; }
xray_agent_hysteria2_allow_hop_ports() { :; }
xray_agent_refresh_xray_service() { :; }
xray_agent_egress_ensure_policy() { :; }
xray_agent_enable_fastopen() { [[ "${fault}" != sysctl ]]; }
systemctl() {
    case "$1" in
        is-active) [[ "${!#}" == xray.service ]] ;;
        show) echo active ;;
        stop|reset-failed) echo "$1" >>"${events}" ;;
        *) return 1 ;;
    esac
}
xray_agent_restart_xray_verified() {
    echo restart >>"${events}"
    if [[ "${fault}" == restart && ! -f "${work}/rejected" ]]; then
        touch "${work}/rejected"
        return 1
    fi
    if [[ "${fault}" == restart ]] && ! diff -qr "${work}/before" "${configPath}"; then
        echo mixed >>"${events}"
        return 1
    fi
}
mv() {
    if [[ "${fault}" == write && "$1" == */08_VLESS_XHTTP_inbounds.json.tmp ]]; then
        touch "${work}/rejected"
        return 1
    fi
    command mv "$@"
}

installTools() { echo entered >>"${events}"; }
xray_agent_confirm_danger() { return 0; }
initTLSNginxConfig() { domain=example.org; TLSDomain="${domain}"; }
handleXray() { :; }
installTLS() { :; }
installXray() { :; }
installXrayService() { :; }
initTLSRealityConfig() { RealityServerNames=www.example.org; RealityDestDomain=www.example.org:443; }
xray_agent_tls_warning_for_target() { :; }
randomPathFunction() { path="${path:-existing}"; }
customPortFunction() { Port=1443; RealityPort=2443; }
xray_agent_tls_warning_for_xhttp_port() { :; }
updateRedirectNginxConf() { :; }
xray_agent_nginx_update_stream_if_requested() { :; }
installCronTLS() { :; }
xray_agent_offer_optional_hysteria2() { :; }
auto_update_geodata() { [[ "${fault}" != after ]]; }
checkGFWStatue() { :; }
showAccounts() { :; }

profile() {
    readInstallType
    readInstallProtocolType
    readConfigHostPathUUID || return 1
    xray_agent_run_install_profile "$1" <<<$'\n\n'
}

snapshot() {
    rm -rf -- "${work}/before"
    cp -a "${configPath}" "${work}/before"
    : >"${events}"
    rm -f -- "${work}/rejected"
}

reject() {
    if "$@"; then echo "unexpected success: $*" >&2; exit 1; fi
    diff -qr "${work}/before" "${configPath}"
    if grep -q mixed "${events}"; then echo 'mixed configuration restarted' >&2; exit 1; fi
}

profile tls_vision_xhttp
[[ -s "${hy}" && -s "${tls}" && -s "${http}" ]]
profile reality_vision_xhttp
readInstallType
readInstallProtocolType
jq -se 'all(.[].inbounds[]; .sniffing.enabled and (.sniffing.routeOnly == false)
    and (.sniffing.metadataOnly == false) and .sniffing.destOverride == ["http","tls","quic"])' "${configPath}"*_inbounds.json >/dev/null
jq -se 'all(.[].inbounds[]; .streamSettings.sockopt.tcpFastOpen == true)' "${tls}" "${http}" "${reality}" >/dev/null
echo 'PASS installation defaults'

exercise() (
    local scenario="$1" file
    case "${scenario}" in
        log|logrestart|loginvalid)
            file="${configPath}00_log.json"
            xray_agent_json_update_file "$file" '.log += {loglevel:"info",dnsLog:true,error:$error}' --arg error "$work/access-errors.log"
            if [[ "$scenario" == loginvalid ]]; then
                echo '{' >"$file"
                snapshot
                reject checkLog 1 <<<1
                [[ ! -s "$events" ]]
            elif [[ "$scenario" == logrestart ]]; then
                snapshot
                fault=restart
                reject checkLog 1 <<<1
                [[ -f "$work/rejected" && "$(grep -c restart "$events")" == 2 ]]
            else
                snapshot
                checkLog 1 <<<1
                jq -es --arg path "$XRAY_AGENT_XRAY_DIR/access.log" '.[1] == (.[0] | .log.access=$path)' "$work/before/00_log.json" "$file" >/dev/null
                checkLog 1 <<<1
                jq -es '.[0]==.[1]' "$work/before/00_log.json" "$file" >/dev/null
            fi ;;
        template)
            file="${configPath}00_log.json"
            snapshot
            if xray_agent_render_template "$work/nonexistent.tpl" "$file"; then exit 1; fi
            cmp "$work/before/00_log.json" "$file"
            if xray_agent_render_template_stdout "$work/nonexistent.tpl"; then exit 1; fi ;;
        reinstall|upgrade)
            for file in "${tls}" "${http}" "${hy}" "${reality}"; do
                xray_agent_json_update_file "${file}" '.inbounds[0] |= (.sniffing.enabled=false | .sniffing.routeOnly=true
                    | .sniffing.destOverride=["tls"] | del(.sniffing.metadataOnly) | .streamSettings.sockopt.tcpMptcp=true
                    | .streamSettings.sockopt.tcpFastOpen=false)'
            done
            xray_agent_json_update_file "${http}" 'del(.inbounds[0].streamSettings.sockopt.tcpFastOpen)'
            snapshot
            if [[ "${scenario}" == reinstall ]]; then
                profile tls_vision_xhttp
                jq -se 'all(.[].inbounds[]; .streamSettings.sockopt.tcpMptcp==false)' "${configPath}"*_inbounds.json >/dev/null
                profile reality_vision_xhttp
            else
                xray_agent_prepare_xray_release() { cp "${XRAY_AGENT_TEST_XRAY_BINARY}" "$2/xray"; }
                touch "${XRAY_AGENT_XRAY_DIR}"/{geoip,geosite}.dat
                xray_agent_install_xray_release "v$(xray_agent_xray_version_number)" restart
            fi
            jq -se 'all(.[].inbounds[]; .sniffing.enabled==false and .sniffing.routeOnly==true and .sniffing.metadataOnly==false
                and .sniffing.destOverride==["tls"] and .streamSettings.sockopt.tcpMptcp==false
                and .streamSettings.sockopt.tcpFastOpen==(.streamSettings.network=="xhttp"))' "${configPath}"*_inbounds.json >/dev/null
            for file in "${tls}" "${http}" "${hy}" "${reality}"; do
                jq -se 'map(.inbounds[0] | [.settings.clients,.streamSettings.realitySettings,.settings.decryption]) | .[0]==.[1]' \
                    "${work}/before/${file##*/}" "${file}" >/dev/null
            done ;;
        mixed)
            xray_agent_json_update_file "${http}" '.inbounds[0].sniffing.enabled=false'
            manageSniffing <<<1
            jq -se 'all(.[].inbounds[]; .sniffing.enabled==true)' "${configPath}"*_inbounds.json >/dev/null ;;
        single)
            xray_agent_json_update_file "${http}" 'del(.inbounds[0].sniffing.enabled)'
            snapshot
            manageSniffing <<<$'3\n3'
            jq -e '.inbounds[0].sniffing.enabled==false' "${http}" >/dev/null
            jq -se 'map(del(.inbounds[0].sniffing.enabled)) | .[0]==.[1]' "${work}/before/${http##*/}" "${http}" >/dev/null
            for file in "${tls}" "${hy}" "${reality}"; do cmp "${work}/before/${file##*/}" "${file}"; done ;;
        cancel)
            snapshot
            manageSniffing <<<9
            manageSniffing </dev/null || :
            manageSniffing <<<$'3\n18446744073709551617' || :
            diff -qr "${work}/before" "${configPath}"
            [[ ! -s "${events}" ]] ;;
        invalid|badtype|pending)
            case "${scenario}" in
                invalid) xray_agent_json_update_file "${http}" '.inbounds[0].sniffing.enabled=null' ;;
                badtype) xray_agent_json_update_file "${http}" '.inbounds[0].streamSettings.sockopt.tcpFastOpen="false"' ;;
                pending) echo interrupted >"${http}.tmp" ;;
            esac
            snapshot
            reject profile tls_vision_xhttp
            reject manageSniffing <<<1
            [[ ! -s "${events}" ]] ;;
        recovery)
            snapshot
            mkdir "${XRAY_AGENT_XRAY_DIR}/.settings.pending"
            reject xray_agent_prepare_runtime
            reject manageSniffing <<<1
            rmdir "${XRAY_AGENT_XRAY_DIR}/.settings.pending"
            [[ ! -s "${events}" ]] ;;
        restore)
            snapshot
            xray_agent_backup_restore_payload() { echo failed >>"${events}"; return 1; }
            fault=restart
            if profile reality_vision_xhttp; then exit 1; fi
            grep -Fx failed "${events}"
            [[ "$(grep -c restart "${events}")" == 1 ]]
            grep -Fx stop "${events}" ;;
        nginx)
            snapshot
            systemctl() {
                case "$1" in
                    is-active) [[ "${!#}" == xray.service || -f "$work/nginx-active" ]] ;;
                    start) touch "$work/nginx-active" ;;
                    stop) [[ "$2" == nginx.service ]] && rm "$work/nginx-active" ;;
                    *) return 1 ;;
                esac
            }
            updateRedirectNginxConf() {
                xray_agent_render_nginx_alone_conf install || return 1
                xray_agent_nginx_activate
            }
            fault=restart
            reject profile tls_vision_xhttp
            [[ -f "$work/rejected" && ! -e "$work/nginx-active" && ! -e "${nginxConfigPath}alone.conf" ]] ;;
        core)
            echo '{"outbounds":[{"protocol":"invalid"}]}' >"${configPath}invalid.json"
            snapshot
            reject manageSniffing <<<2
            [[ ! -s "${events}" ]] ;;
        socket|sysctl)
            snapshot
            manageSockopt <<<3
            jq -se 'all(.[].inbounds[]; .streamSettings.sockopt.tcpFastOpen==false)' "${tls}" "${http}" "${reality}" >/dev/null
            cmp "${work}/before/${hy##*/}" "${hy}"
            if [[ "${scenario}" == sysctl ]]; then
                snapshot
                fault=sysctl
                reject manageSockopt <<<3
                [[ ! -s "${events}" ]]
            fi ;;
        write|restart|bundle)
            xray_agent_json_update_file "${http}" 'del(.inbounds[0].sniffing.metadataOnly)'
            snapshot
            fault="${scenario}"
            if [[ "${scenario}" == bundle ]]; then
                fault=restart
                reject profile tls_vision_xhttp
            else
                reject manageSniffing <<<2
            fi
            [[ -e "${work}/rejected" ]]
            if [[ "${fault}" == restart ]]; then [[ "$(grep -c restart "${events}")" == 2 ]]; else [[ ! -s "${events}" ]]; fi ;;
        postcommit)
            xray_agent_json_update_file "${http}" 'del(.inbounds[0].sniffing.metadataOnly)'
            fault=after
            if profile reality_vision_xhttp >"${work}/result" 2>&1; then exit 1; fi
            jq -e '.inbounds[0].sniffing.metadataOnly==false' "${http}" >/dev/null
            grep -F '已生效' "${work}/result" ;;
        lock)
            snapshot
            exec 7<"${XRAY_AGENT_ETC_DIR}"
            flock -s 7
            reject profile reality_vision_xhttp
            reject manageSockopt <<<3
            [[ ! -s "${events}" ]] ;;
        *) exit 2 ;;
    esac
    echo "PASS ${scenario}"
)

cp -a "${configPath}" "${work}/original"
if [[ "$#" == 0 ]]; then
    set -- mixed single cancel invalid badtype pending core socket sysctl write restart bundle postcommit lock reinstall upgrade restore recovery nginx log logrestart loginvalid template
fi
failed=0
for scenario in "$@"; do
    rm -rf -- "${configPath%/}"
    cp -a "${work}/original" "${configPath%/}"
    set +e
    ( set -e; exercise "${scenario}" ) >"${work}/case.log" 2>&1
    status=$?
    set -e
    if [[ "${status}" != 0 ]]; then
        echo "FAIL ${scenario}"
        tail -n 6 "${work}/case.log"
        failed=1
    else
        tail -n 1 "${work}/case.log"
    fi
done
exit "${failed}"
