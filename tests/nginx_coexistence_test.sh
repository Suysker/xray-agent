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
    if [[ -n "${server:-}" ]]; then kill "$server" || :; wait "$server" 2>/dev/null || :; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
XRAY_AGENT_ETC_DIR="$work/agent"
XRAY_AGENT_XRAY_DIR="$work/agent/xray"
XRAY_AGENT_XRAY_CONF_DIR="$XRAY_AGENT_XRAY_DIR/conf"
XRAY_AGENT_TLS_DIR="$work/agent/tls"
initVar
nginxConfigPath="$work/conf.d/"
mkdir -p "$nginxConfigPath" "$configPath" "$XRAY_AGENT_TLS_DIR"
cat >nginx.conf <<'CONF'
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
CONF
echo 'server { listen 127.0.0.1:80; listen 127.0.0.1:443; return 200 existing; }' >conf.d/site.conf
command nginx -p "$work/" -e stderr -c "$work/nginx.conf" >site.log 2>&1 &
server=$!
site_alive() {
    kill -0 "$server" && [[ "$(curl -qfsS --noproxy '*' http://127.0.0.1:80/ http://127.0.0.1:443/)" == existingexisting ]]
}
for attempt in {1..50}; do site_alive 2>/dev/null && break; sleep .05; done
site_alive
sha256sum nginx.conf conf.d/site.conf >baseline
failed=0
reject() {
    if "$@" </dev/null; then echo "FAIL accepted $*"; failed=1; else echo "PASS refused $*"; fi
}
systemctl() {
    case "$1" in
        is-active) [[ "${!#}" == nginx.service ]] ;;
        show) echo "$server" ;;
        *) echo "$*" >>effects; return 1 ;;
    esac
}
pgrep() { [[ "${panel:-}" == bt && "${!#}" == BT-Panel ]]; }
xray_agent_install_transaction() { echo entered >>effects; }
panel=bt
if ! (xray_agent_bootstrap_state && [[ "$nginxConfigPath" == "$work/conf.d/" ]]); then echo 'FAIL panel path'; failed=1; fi
reject xray_agent_run_install_profile tls_vision_xhttp
panel=
if ! (1pctl() { :; }; ! xray_agent_run_install_profile tls_vision_xhttp <<<y); then echo 'FAIL 1Panel'; failed=1; fi
(1pctl() { :; }; xray_agent_run_install_profile reality_vision_xhttp </dev/null)
[[ "$(cat effects)" == entered ]]
rm effects
reject xray_agent_run_install_profile tls_vision_xhttp
reject xray_agent_nginx_confirm_frontdoor_takeover
(
    allowPort() { [[ "$1" == 8443 ]]; }
    Port=443
    echo '{"inbounds":[{"port":443}]}' >"$(xray_agent_tls_inbound_file)"
    customPortFunction Reality <<<$'n\n8443'
    [[ "$RealityPort" == 8443 && "$Port" == 443 && "$reuse443" != y ]]
    rm "$(xray_agent_tls_inbound_file)"
    echo 'PASS separate ports preserve existing TLS listener'
)
(
    Port=443
    echo '{"inbounds":[{"port":443}]}' >"$(xray_agent_tls_inbound_file)"
    allowPort() { [[ "$1" == 31301 || "$1" == 31302 ]]; }
    customPortFunction Reality <<<y
    [[ "$reuse443" == y && "$Port" == 31301 && "$RealityPort" == 31302 ]]
    [[ "$(jq '.inbounds[0].port' "$(xray_agent_tls_inbound_file)")" == 31301 ]]
    rm "$(xray_agent_tls_inbound_file)"
    echo 'PASS explicit shared frontdoor selects distinct backend ports'
)
(
    allowPort() { echo "$1" >>allowed; }
    RealityPort=8443
    echo '{"inbounds":[{"port":8443}]}' >"$(xray_agent_reality_inbound_file)"
    if (customPortFunction Vision <<<$'n\n8443'); then exit 1; fi
    [[ ! -e allowed ]]
    rm "$(xray_agent_reality_inbound_file)"
    echo 'PASS distinct port required while other suite is stopped'
)
(
    allowPort() { echo "$1" >>allowed; }
    customPortFunction Reality <<<$'\n1\n8443'
    [[ "$RealityPort" == 8443 && "$(cat allowed)" == 8443 && "$reuse443" != y ]]
    rm allowed
    if (customPortFunction Vision <<<$'\n0'); then exit 1; fi
    [[ ! -e allowed ]]
    site_alive
    echo 'PASS busy 443 alternative and cancel keep website live'
)
(
    Port=443
    allowPort() { [[ "$1" == 8443 ]]; }
    customPortFunction Vision <<<$'1\n8443'
    [[ "$Port" == 8443 && "$reuse443" == n ]]
    site_alive
    echo 'PASS occupied previous 443 also offers a choice'
)
(
    allowPort() { echo "$1" >>allowed; }
    lsof() { printf 'p321\ncxray\nLroot\n'; }
    if (customPortFunction Reality <<<$'\n0'); then exit 1; fi
    [[ ! -e allowed ]]
    site_alive
    echo 'PASS another Xray process is not proof that 443 is free'
)
(
    coreInstallType=1 Port=1443
    xray_agent_tool_status_header() { :; }
    allowPort() { echo "allow $1" >>extra-events; }
    reloadCore() { echo reload >>extra-events; }
    xray_agent_render_dokodemo_port() { echo "write $1" >>extra-events; }
    addCorePort <<<$'1\n443,9443\n1\n8443\ny\ny'
    [[ "$(cat extra-events)" == $'allow 8443\nwrite 8443\nallow 9443\nwrite 9443\nreload' ]]
    site_alive
    echo 'PASS extra port prompts consume user input, not the next port'
)
(
    allowPort() { [[ "$1" == 443 ]]; }
    xray_agent_port_owner() {
        if [[ -e migrated ]]; then echo 空闲; else touch migrated; echo website; fi
    }
    customPortFunction Vision <<<$'\n2'
    [[ "$Port" == 443 ]]
    echo 'PASS retry direct 443 only after migration'
)
(
    ss() {
        if [[ ! -e moved ]]; then touch moved; echo 'LISTEN 0 5 *:443 *:*'; fi
    }
    xray_agent_nginx_confirm_frontdoor_takeover <<<1
    echo 'PASS retry frontdoor after migration'
)
(
    lsof() {
        if [[ " $* " == *' -F '* ]]; then
            printf 'p321\ncxray\nLroot\np322\ncnginx\nLwww\n'
        else
            printf 'COMMAND PID USER FD\nxray 321 root 1u\nnginx 322 www 2u\n'
        fi
    }
    if xray_agent_tcp_port_reusable_for_xray Vision 443; then echo 'FAIL multiple owners'; exit 1; fi
    if (checkPort 443) </dev/null >/dev/null 2>&1; then exit 1; fi
    echo 'PASS mixed listeners rejected by reuse and final check'
)
(
    xray_agent_port_owner() { return 1; }
    xray_agent_reuse_result ok "上次检测成功"
    if xray_agent_tcp_port_reusable_for_xray Vision 443; then echo 'FAIL stale port status'; exit 1; fi
)
(ss() { return 1; }; reject xray_agent_nginx_confirm_frontdoor_takeover; [[ "$failed" == 0 ]])
(pgrep() { [[ "${!#}" == nginx ]]; }; systemctl() { return 3; }; ! xray_agent_run_install_profile tls_vision_xhttp <<<y)
(openresty() { :; }; ! xray_agent_run_install_profile tls_vision_xhttp <<<y)
if (checkPort 443) </dev/null >/dev/null 2>&1; then echo 'FAIL busy direct port'; exit 1; fi
if (nginx() { echo 'nginx version: nginx/1.12.0'; }; xray_agent_ensure_nginx_tools <<<y); then exit 1; fi
if [[ "$(xray_agent_port_owner TCP 80)" == 空闲 ]]; then echo 'FAIL port detection'; failed=1; fi
echo 'server { listen 8088; }' >conf.d/alone.conf
sha256sum conf.d/alone.conf >>baseline
xray_agent_backup_collect_payload "$work/archive"
if [[ -e "$work/archive$nginxConfigPath/alone.conf" ]]; then echo 'FAIL foreign backup'; failed=1; fi
mkdir empty
xray_agent_backup_restore_payload "$work/empty"
if [[ -e effects ]] || ! sha256sum -c baseline || ! site_alive; then failed=1; fi
[[ "$failed" == 0 ]]
xray_agent_nginx_remove_managed
sha256sum -c baseline
mv conf.d/alone.conf unowned
ln -s site.conf conf.d/alone.stream
[[ "$(xray_agent_nginx_script_stream_proxy_protocol_state)" == absent ]]
reject xray_agent_render_nginx_stream_conf n
[[ -L conf.d/alone.stream && ! -e effects && "$failed" == 0 ]]
site_alive
echo 'PASS existing site, no service changes or backup contamination'
export HOME="$work/home"
mkdir -p "$HOME/.acme.sh"
cat >"$HOME/.acme.sh/acme.sh" <<'ACME'
#!/usr/bin/env bash
set -eu
[[ -z "$(ss -H -lnt 'sport = :80')" ]] || exit 1
echo verified >verified
ACME
chmod +x "$HOME/.acme.sh/acme.sh"
(
    nginx() { command nginx -p "$work/" -e stderr -c "$work/nginx.conf" "$@"; }
    systemctl() {
        case "$*" in
            'show -p MainPID --value nginx.service') cat nginx.pid ;;
            'is-active --quiet nginx.service') [[ -s nginx.pid ]] && kill -0 "$(<nginx.pid)" ;;
            'stop nginx.service')
                kill "$(<nginx.pid)" || return 1
                for attempt in {1..50}; do [[ -e nginx.pid ]] || return 0; sleep .05; done
                return 1 ;;
            'start nginx.service')
                command nginx -p "$work/" -e stderr -c "$work/nginx.conf" >>site.log 2>&1 &
                echo $! >restored.pid
                for attempt in {1..50}; do [[ -s nginx.pid ]] && return 0; sleep .05; done
                return 1 ;;
            *) return 1 ;;
        esac
    }
    allowPort() { [[ "$1" == 80 ]]; }
    TLSDomain=site.example.org
    installSSLType=3 sslType=letsencrypt want_wildcard=false
    acmeInstallSSL <<<$'2\ny'
)
wait "$server"
server="$(<restored.pid)"
[[ -s verified ]]
site_alive
sha256sum -c <(head -2 baseline)
[[ "$(sha256sum unowned | cut -d' ' -f1)" == "$(tail -1 baseline | cut -d' ' -f1)" ]]
echo 'PASS real Nginx released 80 then restored both HTTP listeners'
kill "$server"
for attempt in {1..50}; do [[ ! -e nginx.pid ]] && break; sleep .05; done
[[ ! -e nginx.pid ]]
server=
rm conf.d/alone.stream
xray_agent_run_install_profile tls_vision_xhttp <<<y
[[ "$(cat effects)" == entered ]]
xray_agent_nginx_confirm_frontdoor_takeover
echo 'PASS explicit consent on ordinary nginx, 443 free'
(
    allowPort() { echo "$1" >>"$work/allowed"; }
    if (customPortFunction Vision <<<0443); then exit 1; fi
    [[ ! -e "$work/allowed" ]]
)
(ss() { return 1; }; if xray_agent_tcp_port_free 443; then exit 1; fi)
mkdir sites-enabled sites-available
echo 'server { listen 80; }' >sites-available/default
ln -s ../sites-available/default sites-enabled/default
echo 'server { listen 80; }' >conf.d/default.conf
xray_agent_nginx_disable_package_site "$work"
[[ -s sites-available/default && ! -L sites-enabled/default ]]
[[ -f conf.d/default.conf.disabled && ! -e conf.d/default.conf ]]
sha256sum -c <(head -2 baseline)
echo 'PASS only fresh package default disabled'
nginx() { command nginx -p "$work/" -e stderr -c "$work/nginx.conf" "$@"; }
domain=demo.example.org
path=demo
networkDetected=true
loopbackIPv4=true
routeIPv4=true
xray_agent_nginx_active_upstream_url() { echo http://127.0.0.1:8080; }
xray_agent_render_nginx_alone_conf install
(
    mkdir -p "$work/linked"
    ln -s "$work" "$work/linked/parent"
    nginxConfigPath="$work/linked/parent/conf.d/"
    xray_agent_backup_collect_payload "$work/linked-archive"
    [[ ! -e "$work/linked-archive${nginxConfigPath}alone.conf" ]]
)
xray_agent_backup_collect_payload "$work/owned"
cmp conf.d/alone.conf "$work/owned${nginxConfigPath}alone.conf"
mv unowned conf.d/alone.conf
reject xray_agent_backup_restore_payload "$work/owned"
sha256sum -c baseline
rm conf.d/alone.conf
xray_agent_backup_restore_payload "$work/owned"
rm effects
reject xray_agent_nginx_remove_managed
cmp conf.d/alone.conf "$work/owned${nginxConfigPath}alone.conf"
[[ "$(cat effects)" == 'reload nginx.service' && "$failed" == 0 ]]
systemctl() { [[ "$1" == is-active || "$1" == reload ]]; }
xray_agent_nginx_remove_managed
[[ ! -e conf.d/alone.conf ]]
sha256sum -c <(head -2 baseline)
echo 'PASS managed restore, collision, uninstall rollback and removal'
