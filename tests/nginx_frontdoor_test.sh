#!/usr/bin/env bash
set -euo pipefail
umask 077
if [[ /proc/self/ns/net -ef /proc/1/ns/net ]]; then
    exec unshare -n -- bash "$0"
fi
ip link set lo up
[[ "$(ip -o link | awk '{print $2}')" == lo: ]] || exit 1
source "$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install.sh"
work="$(mktemp -d)"
cd "$work"
cleanup() {
    local process
    for process in $(jobs -pr); do kill "$process" 2>/dev/null || :; done
    wait || :
    rm -rf -- "$work"
}
trap cleanup EXIT
XRAY_AGENT_ETC_DIR="$work"
XRAY_AGENT_XRAY_DIR="$work/xray"
XRAY_AGENT_XRAY_CONF_DIR="$work/xray/conf"
XRAY_AGENT_XRAY_BINARY="${XRAY_AGENT_TEST_XRAY_BINARY:?}"
XRAY_AGENT_TLS_DIR="$work"
initVar
nginxConfigPath="$work/conf.d/"
XRAY_AGENT_NGINX_SCAN_DIRS="$nginxConfigPath"
mkdir -p "$configPath" "$nginxConfigPath"
networkDetected=true
loopbackIPv4=true
routeIPv4=true
domain=web.example.org
TLSDomain="$domain"
path=probe
UUID=11111111-1111-4111-8111-111111111111
VLESSDecryption=none
Port=1443
coreInstallType=1
proxy="$(xray_agent_nginx_default_reverse_proxy_json | jq '.default_upstream.url="http://127.0.0.1:8080"')"
xray_agent_nginx_save_reverse_proxy_json "$proxy"
nginx() { command nginx -p "$work/" -e stderr -c "$work/nginx.conf" "$@"; }
if [[ -n "${XRAY_AGENT_TEST_STREAM_MODULE:-}" ]]; then
    echo "load_module $XRAY_AGENT_TEST_STREAM_MODULE;" >nginx.conf
fi
cat >>nginx.conf <<'NGINX'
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
    include conf.d/*.conf;
}
NGINX
events="$work/events"
systemctl() {
    case "$1" in
        show)
            if [[ "$3" == MainPID ]]; then echo "${nginx_pid:-0}"; else echo "${service_state:-active}"; fi ;;
        is-active) [[ "${!#}" == nginx.service && "${service_state:-active}" == active ]] ;;
        stop) echo "$*" >>"$events" ;;
        reload|start)
            echo "$*" >>"$events"
            [[ "${fail_first:-}" != true || $(wc -l <"$events") -gt 1 ]] ;;
        *) echo "unexpected: $*" >&2; return 1 ;;
    esac
}
xray_agent_restart_xray_verified() { echo restart-xray >>"$events"; [[ "${fail_core:-}" != true || $(grep -c restart-xray "$events") -gt 1 ]]; }
handleNginx() { echo "legacy service call" >>"$events"; return 1; }
reloadCore() { echo unsolicited >>"$events"; return 1; }
xray_agent_render_nginx_alone_conf install
xray_agent_render_nginx_stream_conf y
nginx -t
if xray_agent_nginx_test_config; then echo 'FAIL missing stream include'; exit 1; fi
xray_agent_nginx_enable_stream_include "$work/nginx.conf"
xray_agent_nginx_enable_stream_include "$work/nginx.conf"
xray_agent_nginx_test_config
cp conf.d/alone.conf original.conf
echo 'server { listen 8088; }' >>conf.d/alone.conf
cp conf.d/alone.conf customized.conf
if xray_agent_render_nginx_alone_conf install; then exit 1; fi
cmp conf.d/alone.conf customized.conf
mv original.conf conf.d/alone.conf
echo 'PASS locally edited file preserved'
cp conf.d/alone.stream marked.stream
tail -n +2 marked.stream >conf.d/alone.stream
xray_agent_nginx_frontdoor_enabled
if xray_agent_render_nginx_stream_conf n; then exit 1; fi
mv marked.stream conf.d/alone.stream
echo 'server { listen 127.0.0.2:443; }' >conf.d/shared.conf
if xray_agent_nginx_test_config; then echo 'FAIL shared TCP/443'; exit 1; fi
rm conf.d/shared.conf
printf 'server {\n    listen\n        127.0.0.2:443;\n}\n' >conf.d/multiline.conf
if xray_agent_nginx_test_config; then echo 'FAIL multiline TCP/443'; exit 1; fi
rm conf.d/multiline.conf
echo 'PASS read-only existing frontdoor and foreign listener rejection'
if grep -q reality_backend conf.d/alone.stream; then exit 1; fi
echo 'PASS stream must be loaded; TLS-only has no phantom backend'
rm conf.d/alone.stream
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=$domain" \
    -addext "subjectAltName=DNS:$domain" -days 2 -out "$domain.crt" -keyout "$domain.key" 2>/dev/null
XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=vless_tcp_tls,vless_xhttp
xray_agent_render_install_profile_protocol vless_tcp_tls false
xray_agent_confirm_action() { return 0; }
xray_agent_nginx_add_stream_https_backend <<< $'other.example.org\n127.0.0.1:8443\n3'
[[ ! -f conf.d/alone.stream && $(xray_agent_nginx_stream_backend_count) == 1 ]]
echo 'PASS registration without 443 takeover'
totalProgress=16
path=shared
xray_agent_nginx_update_stream_if_requested 10
grep -Fq 'location /shared ' conf.d/alone.conf
[[ ! -e conf.d/alone.stream ]]
echo 'PASS shared path without 443 takeover'
extra="$(xray_agent_nginx_reverse_proxy_json)"
xray_agent_nginx_save_reverse_proxy_json "$proxy"
reuse443=y
xray_agent_render_nginx_stream_conf y
grep -q 'proxy_protocol on;' conf.d/alone.stream
printf 'listen 443 ssl proxy_protocol;\nlisten [::]:443 ssl; # proxy_protocol\n' >conf.d/external.conf
[[ "$(xray_agent_nginx_resolved_proxy_protocol_mode)" == off ]]
rm conf.d/external.conf
xray_agent_nginx_save_reverse_proxy_json "$extra"
[[ "$(xray_agent_nginx_resolved_proxy_protocol_mode)" == off ]]
for upstream in '127.0.0.1:443' '[::1]:443' 'localhost:443' '127.0.0.1:70000'; do
    if xray_agent_nginx_validate_stream_target "$upstream"; then exit 1; fi
done
for bad in '.sites[0].server_name="WEB.example.org"' '.sites[0].upstream="127.0.0.1:443"' '.default_upstream.url="http://localhost; root /tmp;"'; do
    if xray_agent_nginx_apply_reverse_proxy_update "$(jq "$bad" <<<"$extra")"; then exit 1; fi
done
echo 'PASS stale PROXY, invalid upstream and SNI collision'
wait_for_port() {
    local attempt
    for attempt in {1..100}; do
        if (exec 7<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; then return 0; fi
        sleep .03
    done
    echo "timeout $1" >&2
    return 1
}
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=localhost \
    -addext 'subjectAltName=DNS:localhost,DNS:edge.example.org,DNS:other.example.org' \
    -addext "1.2.3.4=ASN1:UTF8String:$(printf '%04000d' 0)" -days 2 -out origin.crt -keyout origin.key 2>/dev/null
python3 - >origin.log 2>&1 <<'PY' &
import http.server, ssl
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("origin.crt", "origin.key")
context.set_alpn_protocols(["h2","http/1.1"])
class Target(http.server.ThreadingHTTPServer):
    def get_request(self):
        conn, addr = super().get_request()
        return context.wrap_socket(conn, server_side=True, do_handshake_on_connect=False), addr
Target(("127.0.0.1", 8443), http.server.SimpleHTTPRequestHandler).serve_forever()
PY
wait_for_port 8443
SSL_CERT_FILE="$work/origin.crt" xray_agent_reality_tls_ping_run localhost:8443
RealityDestDomain=localhost:8443
RealityServerNames=edge.example.org
RealityShortID=0123456789abcdef
RealityPort=2443
coreInstallType=3
XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=vless_tcp_tls,vless_xhttp,vless_reality_tcp
xray_agent_generate_reality_keypair
xray_agent_prepare_reality_mldsa65
[[ -n "$RealityMldsa65Verify" ]]
xray_agent_render_nginx_stream_conf y
xray_agent_render_install_profile_protocol vless_tcp_tls false
xray_agent_render_install_profile_protocol vless_reality_tcp false
xray_agent_render_install_profile_protocol vless_xhttp false
echo '{"outbounds":[{"protocol":"freedom"}]}' >"${configPath}outbound.json"
path=changed
xray_agent_nginx_update_stream_if_requested 10
grep -Fq 'location /changed ' conf.d/alone.conf
for file in "$configPath"0[27]*.json; do
    jq -e '.inbounds[0].listen=="127.0.0.1"' "$file" >/dev/null
done
snapshot() { sha256sum conf.d/alone.* "$configPath"*.json "$(xray_agent_nginx_reverse_proxy_file)"; }
snapshot >baseline
: >"$events"
pending="${configPath}02_VLESS_TCP_inbounds.json.tmp"
echo interrupted >"$pending"
if xray_agent_nginx_apply_reverse_proxy_update "$proxy"; then exit 1; fi
grep -Fxq interrupted "$pending"
rm "$pending"
if ctlPath="$work/missing" xray_agent_nginx_apply_reverse_proxy_update "$proxy"; then exit 1; fi
[[ ! -s "$events" ]]
snapshot | cmp - baseline
echo 'PASS pending write or missing core blocks update'
reality_file="${configPath}07_VLESS_Reality_TCP_inbounds.json"
cp "$reality_file" original-reality
for bad_seed in false null '"corrupt"' '.privateKey'; do
    jq ".inbounds[0].streamSettings.realitySettings |= (.mldsa65Seed = $bad_seed)" original-reality >"$reality_file"
    if xray_agent_validate_inbound_source; then echo FAIL-seed-source; exit 1; fi
done
cp original-reality "$reality_file"
xray_agent_validate_inbound_source
echo 'PASS invalid persisted seed rejected before core check'
fail_first=true
if service_state=inactive xray_agent_nginx_apply_reverse_proxy_update "$proxy"; then exit 1; fi
grep -Fxq 'stop nginx.service' "$events"
snapshot | cmp - baseline
: >"$events"
if xray_agent_nginx_apply_reverse_proxy_update "$proxy"; then exit 1; fi
snapshot | cmp - baseline
[[ $(grep -c '^reload nginx.service$' "$events") == 2 ]]
fail_first=false
: >"$events"
fail_core=true
if xray_agent_nginx_apply_reverse_proxy_update "$proxy"; then exit 1; fi
snapshot | cmp - baseline
[[ $(grep -c restart-xray "$events") == 2 ]]
fail_core=false
: >"$events"
inode="$(stat -c %i "$reality_file")"
xray_agent_nginx_apply_reverse_proxy_update "$(jq '.default_upstream.url="http://127.0.0.1:8081"' <<<"$extra")"
[[ "$(cat "$events")" == "reload nginx.service" ]]
[[ "$inode" == "$(stat -c %i "$reality_file")" ]]
echo 'PASS reload failures restore files and services; HTTP changes leave Xray running'
echo frontdoor-ok >index.html
ip address add 203.0.114.25/32 dev lo
python3 -m http.server 8081 --bind 0.0.0.0 >http.log 2>&1 &
wait_for_port 8081
start_frontdoor() {
    "$ctlPath" run -confdir "$configPath" >server.log 2>&1 &
    server_pid=$!
    wait_for_port 2443
    command nginx -p "$work/" -e stderr -c "$work/nginx.conf" >nginx.log 2>&1 &
    nginx_pid=$!
    wait_for_port 443
    curl -qfsS --noproxy '*' --max-time 5 --http1.1 --resolve "$domain:443:127.0.0.1" --cacert "$domain.crt" "https://$domain/" | grep -Fx frontdoor-ok
}
start_frontdoor
xray_agent_nginx_confirm_frontdoor_takeover
if nginx_pid=1 xray_agent_nginx_confirm_frontdoor_takeover </dev/null; then exit 1; fi
echo 'PASS only the active managed listener can reuse 443'
curl -qfsS --noproxy '*' --max-time 5 --http1.1 --resolve other.example.org:443:127.0.0.1 --cacert origin.crt https://other.example.org/ >/dev/null
echo 'PASS real nginx SNI TLS fallback and extra HTTPS backend'
selectedRealityPublicIP=127.0.0.1
uri="$(xray_agent_build_vless_uri vless_reality_tcp "$UUID")"
python3 - "$uri" >client.json <<'PY'
import json, sys, urllib.parse
url = urllib.parse.urlsplit(sys.argv[1])
params = dict(urllib.parse.parse_qsl(url.query))
client = dict(address=url.hostname, port=url.port, id=url.username, flow=params["flow"], encryption=params["encryption"])
reality = dict(serverName=params["sni"], fingerprint=params["fp"], password=params["pbk"], shortId=params["sid"], mldsa65Verify=params["pqv"])
print(json.dumps(dict(inbounds=[dict(listen="127.0.0.1", port=1080, protocol="socks")],
                      outbounds=[dict(protocol="vless", settings=client, streamSettings=dict(network=params["type"], security=params["security"], realitySettings=reality))])))
PY
"$ctlPath" run -c client.json >client.log 2>&1 &
wait_for_port 1080
through_client() {
    curl -qfsS --max-time 5 --noproxy '' --socks5 127.0.0.1:1080 http://203.0.114.25:8081/ | grep -Fx frontdoor-ok
}
through_client
other_key="$("$ctlPath" mldsa65 | awk '/^Verify:/{print $2}')"
jq --arg other "$other_key" '.inbounds[0].port=1081 | .outbounds[0].streamSettings.realitySettings.mldsa65Verify=$other' client.json >wrong.json
"$ctlPath" run -c wrong.json >wrong.log 2>&1 &
wait_for_port 1081
if curl -qfsS --max-time 4 --noproxy '' --socks5 127.0.0.1:1081 http://203.0.114.25:8081/ >/dev/null 2>&1; then exit 1; fi
through_client
echo 'PASS REALITY via 443 with exported pqv; different verification key rejected'
kill "$nginx_pid" "$server_pid"
wait "$nginx_pid" "$server_pid" || :
xray_agent_nginx_apply_reverse_proxy_update "$(jq '.default_upstream.url="http://127.0.0.1:8081"' <<<"$proxy")"
grep -Fq 'proxy_protocol on;' conf.d/alone.stream
start_frontdoor
through_client
echo 'PASS TLS and signed REALITY with frontdoor PROXY on'
kill "$nginx_pid"
wait "$nginx_pid" || :
rm conf.d/alone.stream
for scenario in trusted wrong-name untrusted; do
    expected=502
    host=edge.example.org
    SSL_CERT_FILE="$work/origin.crt"
    case "$scenario" in
        trusted) expected=200 ;;
        wrong-name) host=wrong.example.org ;;
        untrusted) SSL_CERT_FILE="$work/$domain.crt" ;;
    esac
    site="$(jq --arg host "$host" --arg domain "$domain" '.sites=[{mode:"http_fallback",server_name:$domain,host:$host,upstream:"https://127.0.0.1:8443"}]' <<<"$proxy")"
    xray_agent_nginx_save_reverse_proxy_json "$site"
    xray_agent_render_nginx_alone_conf current
    command nginx -p "$work/" -e stderr -c "$work/nginx.conf" >nginx.log 2>&1 &
    nginx_pid=$!
    wait_for_port 31300
    code="$(curl -qsS --noproxy '*' --haproxy-protocol --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:31300/)"
    echo "HTTPS upstream $scenario: $code"
    [[ "$code" == "$expected" ]]
    kill "$nginx_pid"
    wait "$nginx_pid" || :
done
echo 'PASS HTTPS fallback verifies name and trust chain'
site="$(jq --arg domain "$domain" '.sites[0].host=$domain' <<<"$site")"
xray_agent_nginx_save_reverse_proxy_json "$site"
[[ -z "$(xray_agent_nginx_reality_default_host)" ]]
echo 'PASS own TLS SNI cannot be offered as REALITY default'
