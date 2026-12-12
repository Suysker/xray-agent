#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install.sh"
initVar
ctlPath="${XRAY_AGENT_TEST_XRAY_BINARY:?}"
RealityDestDomain=edge.example.org:8443
RealityServerNames=edge.example.org
RealityPort=2443
selectedRealityPublicIP=192.0.2.1
currentInstallProtocolType=7
coreInstallType=2
user=11111111-1111-4111-8111-111111111111
xray_agent_generate_reality_keypair
probe() {
    XRAY_AGENT_TEST_REALITY_TLS_PING_OUTPUT="Pinging with SNI
Handshake succeeded
TLS Version: TLS ${3:-1.3}
TLS Post-Quantum key exchange: $1
Certificate chain's total length: $2 (certs count: 2)
Cert's allowed domains: [edge.example.org]"
}
probe 'true (X25519MLKEM768)' 4100
xray_agent_reality_target_pq_status_json "$RealityDestDomain" | jq -e '.x25519mlkem768 and .mldsa65_allowed' >/dev/null
xray_agent_reality_target_pq_summary "$RealityDestDomain" | grep '未配置'
xray_agent_prepare_reality_mldsa65
seed="$RealityMldsa65Seed"
verify="$("$ctlPath" mldsa65 -i "$seed" | awk '/^Verify:/{print $2}')"
[[ ${#verify} == 2603 ]]
RealityMldsa65Verify=stale
subscription_reality_params='&pqv=stale'
for transport in vless_reality_tcp vless_xhttp; do
    uri="$(xray_agent_build_vless_uri "$transport" "$user" reality)"
    [[ "$uri" == *"&pqv=$verify&"* && "$uri" != *"$seed"* ]]
done
echo 'PASS current seed -> TCP and XHTTP URI'
currentInstallProtocolType=78
(
    selectedRealityPublicIP=
    choices="$(mktemp)"
    trap 'rm -f -- "$choices"' EXIT
    xray_agent_reality_public_address_candidates() { echo chosen >>"$choices"; echo 192.0.2.9; }
    uris="$(xray_agent_subscription_build_uri_list "$user" "$user")"
    [[ "$(grep -c '@192.0.2.9:' <<<"$uris")" == 4 && "$(wc -l <"$choices")" == 1 ]]
)
uris="$(xray_agent_subscription_build_uri_list "$user" "$user")"
[[ "$(grep -c "&pqv=$verify&" <<<"$uris")" == 4 ]]
currentInstallProtocolType=7
echo 'PASS all exported REALITY variants use current seed'
for group in 'true (SecP256r1MLKEM768)' 'false (X25519MLKEM768)' 'false' 'true (MLKEM1024)'; do
    probe "$group" 4100
    xray_agent_reality_target_pq_status_json "$RealityDestDomain" | jq -e '(.x25519mlkem768|not) and .mldsa65_allowed' >/dev/null
    xray_agent_prepare_reality_mldsa65 >/dev/null
    [[ "$RealityMldsa65Seed" == "$seed" && "$RealityMldsa65Verify" == "$verify" ]]
done
echo 'PASS exchange group independent of signature'
probe 'true (X25519MLKEM768)' 4100 1.2
for outcome in old_tls no_length no_handshake; do
    case "$outcome" in
        no_length) probe false unknown ;;
        no_handshake) XRAY_AGENT_TEST_REALITY_TLS_PING_OUTPUT='Pinging with SNI' ;;
    esac
    if xray_agent_prepare_reality_mldsa65; then exit 1; fi
    [[ "$RealityMldsa65Seed" == "$seed" ]]
done
echo 'PASS uncertain probe cannot downgrade'
probe false 4100
for RealityMldsa65Seed in bad "$RealityPrivateKey"; do
    if xray_agent_prepare_reality_mldsa65; then exit 1; fi
    if uri="$(xray_agent_subscription_build_uri_list "$user")" || [[ -n "$uri" ]]; then exit 1; fi
done
echo 'PASS malformed or reused seed stops export'
RealityMldsa65Seed="$seed"
probe false 3500
xray_agent_reality_target_pq_summary "$RealityDestDomain" | grep '已配置'
xray_agent_prepare_reality_mldsa65
[[ -z "$RealityMldsa65Seed" && -z "$RealityMldsa65Verify" ]]
uri="$(xray_agent_subscription_build_uri_list "$user")"
[[ "$uri" == *'&pbk='* && "$uri" != *'&pqv='* ]]
echo 'PASS short chain clears both, ordinary export works'
