#!/usr/bin/env bash
set -euo pipefail

if [[ /proc/self/ns/net -ef /proc/1/ns/net ]]; then
    exec unshare -n -- bash "$0"
fi
ip link set lo up
root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${root}/install.sh"
work="$(mktemp -d)"
trap 'if [[ -n "${pid:-}" ]]; then kill "${pid}" || :; fi; rm -rf -- "${work}"' EXIT
ctlPath="${XRAY_AGENT_TEST_XRAY_BINARY:?}"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=localhost \
    -addext "subjectAltName=DNS:localhost,DNS:*.example.org" -days 3 -out "${work}/server.crt" -keyout "${work}/server.key" 2>/dev/null
openssl s_server -accept 8443 -quiet -cert "${work}/server.crt" -key "${work}/server.key" -www >"${work}/log" 2>&1 &
pid=$!
for attempt in {1..50}; do
    if (exec 7<>/dev/tcp/127.0.0.1/8443) 2>/dev/null; then break; fi
    sleep .05
done
export SSL_CERT_FILE="${work}/server.crt"
xray_agent_reality_tls_ping_run localhost:8443
grep -F ':8443' <<<"${XRAY_AGENT_REALITY_TLS_PING_OUTPUT}"
[[ "${XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS}" == '*.example.org,localhost' ]]
echo "PASS real non-default port"
xray_agent_validate_reuse_server_names "EDGE.Example.org" "*.example.org"
for candidate in example.org a.b.example.org a..example.org; do
    if xray_agent_validate_reuse_server_names "${candidate}" "*.example.org"; then exit 1; fi
done
echo 'PASS single-label wildcard'
XRAY_AGENT_TEST_REALITY_CERTIFICATE_FLIGHT_STATUS=ok
prefix="Pinging without SNI
Handshake succeeded
TLS Version: TLS 1.3
TLS Post-Quantum key exchange: true (X25519MLKEM768)
Certificate chain's total length: 4500 (certs count: 2)
Cert's allowed domains: [old.example.org]
Pinging with SNI"
XRAY_AGENT_TEST_REALITY_TLS_PING_OUTPUT="${prefix}
Handshake failed"
if xray_agent_validate_reuse_reality_target edge.example.org:8443; then exit 1; fi
[[ -z "${XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS}" ]]
echo 'PASS no-SNI success cannot mask SNI failure'
for length in 3499 3500 3501 4200; do
    XRAY_AGENT_TEST_REALITY_TLS_PING_OUTPUT="${prefix}
Handshake succeeded
TLS Version: TLS 1.3
TLS Post-Quantum key exchange: false
Certificate chain's total length: ${length} (certs count: 2)
Cert's allowed domains: [edge.example.org]"
    xray_agent_validate_reuse_reality_target edge.example.org:8443
    [[ "${XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS}" == edge.example.org ]]
    xray_agent_reality_target_pq_status_json edge.example.org:8443 | jq -e --argjson length "${length}" \
        '.certificate_length==$length and (.x25519mlkem768==false) and (.mldsa65_allowed==($length>3500))' >/dev/null
done
echo 'PASS consistent SNI and certificate length'
