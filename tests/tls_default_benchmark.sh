#!/usr/bin/env bash
set -euo pipefail

if [[ /proc/self/ns/net -ef /proc/1/ns/net || "$(ip -o link | awk '{print $2}')" != lo: ]]; then
    echo "Run in a fresh network namespace: unshare -n -- bash $0" >&2
    exit 1
fi
ip link set lo up
export BENCH_ORIGIN=203.0.114.25
ip address add "${BENCH_ORIGIN}/32" dev lo
repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/install.sh"
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
export TMPDIR="${work}"
XRAY_AGENT_ETC_DIR="${work}/agent"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
initVar
ctlPath="$(realpath "${XRAY_AGENT_TEST_XRAY_BINARY:?}")"
nginxConfigPath="${work}/nginx/"
mkdir -p "${configPath}" "${XRAY_AGENT_TLS_DIR}" "${nginxConfigPath}"
cd "${work}"
export HOME="${work}/home"
export SSL_CERT_FILE="${work}/ca.crt"
networkDetected=true
loopbackIPv4=true
routeIPv4=true
domain=vision.test
TLSDomain="${domain}"
Port=443
path=benchmark
record="${HOME}/.acme.sh/${domain}_ecc"
mkdir -p "${record}"
printf "Le_Domain='%s'\nLe_Webroot='dns_cf'\nLe_RealKeyPath='%s.key'\nLe_RealFullChainPath='%s.crt'\n" \
    "$domain" "$XRAY_AGENT_TLS_DIR/$domain" "$XRAY_AGENT_TLS_DIR/$domain" >"${record}/${domain}.conf"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -subj /CN=LocalRoot -days 90 -out "${SSL_CERT_FILE}" -keyout ca.key
for leaf in "${XRAY_AGENT_TLS_DIR}/${domain}" next; do
    curve=prime256v1
    if [[ "$leaf" == next ]]; then curve=secp384r1; fi
    openssl req -new -newkey ec -pkeyopt "ec_paramgen_curve:$curve" -nodes \
        -subj "/CN=${domain}" -keyout "${leaf}.key" -out request.csr
    openssl x509 -req -in request.csr -CA "${SSL_CERT_FILE}" -CAkey ca.key -CAcreateserial \
        -extfile <(echo "subjectAltName=DNS:${domain}") -days 30 -out "${leaf}.crt"
done
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -subj /CN=origin.test -addext "subjectAltName=IP:${BENCH_ORIGIN}" -days 1 \
    -out origin.crt -keyout origin.key

xray_agent_hysteria2_prepare_runtime() { Hysteria2MasqueradeURL=https://localhost; }
xray_agent_egress_ensure_policy() {
    xray_agent_egress_outbound_json system-auto-out auto ipv4 | jq '{outbounds:[.]}' >"${configPath}out.json"
}
xray_agent_xray_config_test() { "${ctlPath}" run -test -confdir "${configPath}"; }

xray_agent_load_install_profile tls_vision_xhttp
xray_agent_render_install_bundle_configs "" <<<""
xray_agent_nginx_active_upstream_url() { echo "https://${BENCH_ORIGIN}:8443"; }
xray_agent_render_nginx_alone_conf install
xray_agent_vless_profile_share_uri vless_tcp_tls "${UUID}" >vision.uri
xray_agent_vless_profile_share_uri vless_xhttp "${UUID}" tls >xhttp.uri
xray_agent_build_hysteria2_uri "${UUID}" >hysteria2.uri
cat >nginx.conf <<'NGINX'
daemon off;
master_process off;
pid nginx.pid;
error_log stderr;
events {}
http {
    access_log off;
    client_body_temp_path client;
    proxy_temp_path proxy;
    fastcgi_temp_path fastcgi;
    scgi_temp_path scgi;
    uwsgi_temp_path uwsgi;
    include nginx/alone.conf;
}
NGINX
nginx -t -p "$PWD/" -e stderr -c nginx.conf
tls_file="${configPath}02_VLESS_TCP_inbounds.json"
jq -e '.inbounds[0] | .sniffing.enabled and .streamSettings.sockopt.tcpFastOpen
    and .settings.clients[0].flow == "xtls-rprx-vision"' "${tls_file}" >/dev/null
cp -r "${configPath}" default
cp -r default sniff_off
cp -r default tfo_off
xray_agent_stage_settings sniff_off enabled false "${tls_file}"
xray_agent_stage_settings tfo_off tcpFastOpen false "${tls_file}"
for variant in default sniff_off tfo_off; do
    jq -c --arg case "${variant}" '.inbounds[0] | {case:$case,sniffing,sockopt:.streamSettings.sockopt}' "${variant}/${tls_file##*/}"
done
uname -srmo
python3 --version
curl -V | head -n1
sha256sum "${repo_root}"/tests/tls_default_benchmark.{sh,py} "${repo_root}/lib/installer.sh"
"${ctlPath}" version
sha256sum "${ctlPath}"
printf 'netns original tcp_fastopen=%s\n' "$(cat /proc/sys/net/ipv4/tcp_fastopen)"
sysctl -w net.ipv4.tcp_fastopen=3
python3 -u "${repo_root}/tests/tls_default_benchmark.py" "${ctlPath}" "$@"
nstat -asz | grep TCPFastOpen
