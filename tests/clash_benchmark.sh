#!/usr/bin/env bash
set -euo pipefail
umask 077
source "${1:?repository root}/install.sh"
report="${2:?empty output directory}"
size="${3:-256}"
runs="${4:-3}"
mkdir "${report}"
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
XRAY_AGENT_ETC_DIR="${work}/runtime"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
XRAY_AGENT_XRAY_BINARY="${XRAY_AGENT_TEST_XRAY_BINARY:?set XRAY_AGENT_TEST_XRAY_BINARY}"
XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
initVar
nginxConfigPath="${work}/nginx/"
mkdir -p "${configPath}" "${nginxConfigPath}"
printf 'server_name demo.example.org;\n' >"${nginxConfigPath}alone.conf"
networkDetected=true
routeIPv4=true
loopbackIPv4=true
TLSDomain=demo.example.org
path=batch
Port=1443
RealityPort=2443
RealityServerNames=www.example.org
RealityDestDomain=www.example.org:443
RealityShortID=0123456789abcdef
RealityPrivateKey=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8
XRAY_AGENT_SUBSCRIPTION_REALITY_ADDRESS=192.0.2.42
Hysteria2MasqueradeURL=https://example.org
VLESSDecryption=none
mapfile -t indices < <(seq 1 "${size}")
UUID="$(printf '11111111-1111-4111-8111-%012d,' "${indices[@]}")"
UUID="${UUID%,}"
XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=vless_tcp_tls,vless_reality_tcp,vless_xhttp,hysteria2
for profile in vless_tcp_tls vless_reality_tcp vless_xhttp hysteria2; do
    xray_agent_render_install_profile_protocol "${profile}" false
done
xray_agent_validate_inbound_source
unset XRAY_AGENT_SUBSCRIPTION_RULE_LINES
XRAY_AGENT_SUBSCRIPTION_CUSTOM_RULES=
printf 'users=%s runs=%s\n' "${size}" "${runs}"
taskset -pc "$$"
"${ctlPath}" version | head -1
jq --version
for ((run=1; run<=runs; run++)); do
    start="$(date +%s%N)"
    (xray_agent_subscription_print_clash <<< $'0\n') >"${report}/${run}.out" 2>"${report}/${run}.err"
    end="$(date +%s%N)"
    printf '%s\n' "$((end-start))" >>"${report}/times.ns"
    [[ "$(grep -c '^  - name: "' "${report}/${run}.out")" == "$((5*size))" ]]
    cmp "${report}/1.out" "${report}/${run}.out"
    printf 'run=%s ns=%s\n' "${run}" "$((end-start))"
done
sha256sum "${report}/1.out"
