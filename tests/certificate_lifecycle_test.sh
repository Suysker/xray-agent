#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${root}/install.sh"
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
export HOME="${work}/home"
export SSL_CERT_FILE="${work}/ca.crt"
XRAY_AGENT_ETC_DIR="${work}/runtime"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
XRAY_AGENT_XRAY_BINARY="${XRAY_AGENT_TEST_XRAY_BINARY:?}"
XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
initVar
nginxConfigPath="${work}/nginx/"
mkdir -p "${configPath}" "${nginxConfigPath}" "${XRAY_AGENT_TLS_DIR}" "${HOME}/.acme.sh"
domain=edge.example.org
TLSDomain="${domain}"
networkDetected=true
loopbackIPv4=true
routeIPv4=true
UUID=11111111-1111-4111-8111-111111111111
Port=1443
path=test
VLESSDecryption=none
XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=vless_tcp_tls,vless_xhttp
printf 'server_name %s;\n' "${domain}" >"${nginxConfigPath}alone.conf"
events="${work}/events"
live="${XRAY_AGENT_TLS_DIR}/${domain}"
record="${HOME}/.acme.sh/${domain}_ecc"
openssl req -new -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -days 100 \
    -subj /CN=TestCA -keyout "${work}/ca.key" -out "${SSL_CERT_FILE}" 2>/dev/null
openssl req -new -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -subj /CN=Intermediate \
    -keyout "$work/intermediate.key" -out "$work/req" 2>/dev/null
openssl x509 -req -in "$work/req" -CA "$SSL_CERT_FILE" -CAkey "$work/ca.key" -CAcreateserial \
    -extfile <(echo 'basicConstraints=critical,CA:TRUE') -days 90 -out "$work/intermediate.crt" 2>/dev/null
leaf() {
    local name="$1" hostname="$2" days="$3"
    openssl req -new -nodes -newkey ec -pkeyopt "ec_paramgen_curve:${4:-prime256v1}" -subj "/CN=${hostname}" \
        -keyout "${work}/${name}.key" -out "${work}/req" 2>/dev/null
    local issuer="${5:-ca}"
    openssl x509 -req -in "${work}/req" -CA "$work/$issuer.crt" -CAkey "$work/$issuer.key" -CAcreateserial \
        -extfile <(echo "subjectAltName=DNS:${hostname}${6:-}") -days "${days}" -out "${work}/${name}.crt" 2>/dev/null
}
leaf soon "${domain}" 5
leaf valid "${domain}" 20
leaf next "${domain}" 45 secp384r1
leaf mixed "$domain" 45 secp384r1 intermediate
cat "$work/intermediate.crt" >>"$work/mixed.crt"
openssl verify -untrusted "$work/mixed.crt" "$work/mixed.crt" >/dev/null
leaf multi "$domain" 45 secp384r1 ca ",DNS:*.$domain"
leaf wrong other.example.org 50
leaf wildcard '*.example.org' 35
leaf udp udp.example.org 30
openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 60 -subj "/CN=${domain}" \
    -addext "subjectAltName=DNS:${domain}" -keyout "${work}/untrusted.key" -out "${work}/untrusted.crt" 2>/dev/null
pair() {
    cp "${work}/$1.crt" "$2.crt"
    cp "${work}/$1.key" "$2.key"
}
xray_agent_render_install_profile_protocol vless_tcp_tls false
xray_agent_render_install_profile_protocol vless_xhttp false
xray_agent_detect_network_capabilities() { :; }
xray_agent_port_owner() { echo nginx/123; }
allowPort() { :; }
handleNginx() { echo "$1 nginx.service" >>"${events}"; }
handleXray() { echo "$1 xray.service" >>"${events}"; }
sudo() { [[ "$1" == -E ]] && shift; "$@"; }
systemctl() {
    case "$1" in
        is-active) [[ "${!#}" != xray.service || "${fault}" != inactive ]] ;;
        show) if [[ "${fault}" == inactive && "${!#}" == xray.service ]]; then echo inactive; else echo active; fi ;;
        *) echo "$*" >>"${events}" ;;
    esac
}
xray_agent_restart_xray_verified() {
    echo restart >>"${events}"
    if [[ "${fault}" == restart ]] && cmp -s "${live}.crt" "${work}/next.crt"; then return 1; fi
    "${ctlPath}" run -test -confdir "${configPath}" >/dev/null
}
crontab() {
    if [[ "$1" == -l ]]; then cat "${work}/cron"
    elif [[ "$1" == - ]]; then cat >"${work}/cron"
    else cp "$1" "${work}/cron"; fi
}
export work events live
export TEST_RECORD="${record}"
cat >"${HOME}/.acme.sh/acme.sh" <<'ACME'
#!/usr/bin/env bash
set -eu
record="${TEST_RECORD}"
echo "$*" >>"${events}"
action="$1"
shift
while (( $# )); do
    case "$1" in
        --fullchain-file|--fullchainpath) chain="$2"; shift ;;
        --key-file|--keypath) key="$2"; shift ;;
        -d)
            if [[ -n "${name:-}" ]]; then alt="$2"; else name="$2"; fi
            shift ;;
    esac
    shift
done
case "${action}" in
    --install-cert|--installcert)
        [[ "${key}" != "${live}.key" && "${chain}" != "${live}.crt" ]] || exit 1
        cp "${record}/fullchain.cer" "${chain}"
        cp "${record}/${name}.key" "${key}"
        sed -i '/^Le_Real/d' "${record}/${name}.conf"
        printf "Le_RealKeyPath='%s'\nLe_RealFullChainPath='%s'\n" "$key" "$chain" >>"${record}/${name}.conf"
        printf '%s\n' "${chain}" >"${work}/saved" ;;
    --issue|--renew)
        if [[ "$fault" == txt && "$action" == --issue ]]; then
            echo "TXT value: 'verification'"
            exit 1
        fi
        if [[ "$fault" == renewdnsfail ]]; then exit 2; fi
        if [[ "$fault" == pausefail ]]; then exit 1; fi
        if [[ "$fault" == interrupt ]]; then kill -TERM "$PPID"; exit 1; fi
        if [[ "${action}" == --renew && ! -f "${work}/saved" ]]; then echo overwrite >"${live}.crt"; fi
        if [[ "$fault" == txt ]]; then exit 1; fi
        [[ "${fault}" != ca ]] || exit 1
        mkdir -p "${record}"
        source=next
        [[ "$fault" != oldleaf ]] || source=valid
        [[ "$fault" != oldchain ]] || source=mixed
        [[ "$fault" != migrate ]] || source=multi
        [[ "${fault}" != san ]] || source=wrong
        [[ "${fault}" != trust ]] || source=untrusted
        cp "${work}/${source}.crt" "${record}/fullchain.cer"
        cp "${record}/fullchain.cer" "${record}/${name}.cer"
        [[ "${fault}" != key ]] || source=soon
        cp "${work}/${source}.key" "${record}/${name}.key"
        if [[ "$action" == --issue ]]; then
            printf "Le_Webroot='dns_cf'\nLe_Alt='%s'\nLe_API='https://acme-v02.api.letsencrypt.org/directory'\n" \
                "${alt:-no}" >"${record}/${name}.conf"
        fi ;;
    *) exit 2 ;;
esac
ACME
chmod +x "${HOME}/.acme.sh/acme.sh"
managed_record() {
    printf "Le_Webroot='%s'\nLe_RealKeyPath='%s.key'\nLe_RealFullChainPath='%s.crt'\n" "$1" "$live" "$live" >"$record/$domain.conf"
    printf "Le_API='%s'\n" "${2:-https://acme-v02.api.letsencrypt.org/directory}" >>"$record/$domain.conf"
}
scenario() (
    export fault="$1"
    : >"${events}"
    pair soon "${live}"
    mkdir -p "${record}"
    cp "${live}.crt" "${record}/${domain}.cer"
    cp "${live}.crt" "${record}/fullchain.cer"
    cp "${live}.key" "${record}/${domain}.key"
    managed_record dns_cf
    case "${fault}" in
        providers)
            sslType=
            if switchSSLType <<<3; then exit 1; fi
            [[ -z "$sslType" ]]
            switchSSLType <<<""
            [[ "$sslType" == letsencrypt ]]
            sslType=
            switchSSLType <<<2
            [[ "$sslType" == zerossl ]] ;;
        inventory)
            xray_agent_cert_inventory >"$work/inventory"
            grep -F 'P-256' "$work/inventory"
            grep -F '重新签发' "$work/inventory"
            pair mixed "$live"
            xray_agent_cert_inventory >"$work/inventory"
            grep -F 'P-384 → P-256' "$work/inventory"
            grep -F '中间' "$work/inventory"
            [[ ! -s "$events" ]] ;;
        migrate)
            touch "$XRAY_AGENT_ETC_DIR/install.sh" "$work/cron"
            managed_record dns_ali https://acme.zerossl.com/v2/DV90
            printf "Le_Alt='*.%s'\n" "$domain" >>"$record/$domain.conf"
            xray_agent_cert_resolved_records() { :; }
            xray_agent_cert_apply "$domain" true <<<$'y\ny'
            grep -F -- "--issue -d $domain -d *.$domain --dns dns_ali -k ec-384 --server zerossl --force" "$events"
            cmp "$work/multi.crt" "$live.crt" ;;
        retired)
            managed_record dns_cf https://retired.example.org/directory
            if renewalTLS all; then exit 1; fi
            [[ ! -s "$events" ]]
            cmp "$work/soon.crt" "$live.crt" ;;
        txt)
            managed_record dns
            installSSLType=2 sslType=letsencrypt want_wildcard=false
            dig() { echo '"verification"'; }
            if installTLS 1 apply <<<y; then exit 1; fi
            grep -F -- '--renew' "$events"
            cmp "$work/soon.crt" "$live.crt"
            cmp "$work/soon.key" "$live.key" ;;
        missingwild)
            installSSLType=1 sslType=letsencrypt want_wildcard=true
            if installTLS 1 apply <<<$'1\nopaque-test-token'; then exit 1; fi
            grep -F -- "-d *.$domain" "$events"
            cmp "$work/soon.crt" "$live.crt"
            if renewalTLS all </dev/null; then exit 1; fi
            cmp "$work/soon.crt" "$live.crt" ;;
        reissue|oldleaf|oldchain|losealt)
            installSSLType=1 sslType=letsencrypt want_wildcard=false
            if [[ "$fault" == losealt ]]; then
                echo "Le_Alt='*.$domain'" >>"$record/$domain.conf"
            fi
            if installTLS 1 apply <<<$'1\nopaque-test-token'; then
                [[ "$fault" == reissue ]]
                cmp "$work/next.crt" "$live.crt"
                cmp "$work/next.key" "$live.key"
                grep -F -- "--issue -d $domain --dns dns_cf -k ec-384 --server letsencrypt --force" "$events"
            else
                [[ "$fault" != reissue ]]
                cmp "$work/soon.crt" "$live.crt"
                cmp "$work/soon.key" "$live.key"
                if [[ "$fault" == losealt ]]; then
                    [[ ! -s "$events" ]]
                else
                    grep -F -- '--issue' "$events"
                    if grep -q restart "$events"; then exit 1; fi
                fi
            fi ;;
        imported)
            rm -rf -- "$record"
            pair valid "$live"
            installTLS 1 0 </dev/null
            cmp "$work/valid.crt" "$live.crt"
            [[ ! -s "$events" ]] ;;
        broken)
            : >"${live}.crt"; : >"${live}.key"
            [[ "$(set +o pipefail; xray_agent_cert_key_match_status "${live}.crt" "${live}.key")" != 匹配 ]] ;;
        wrong|wildcard)
            rm -rf -- "${record}"
            if [[ "${fault}" == wrong ]]; then
                pair wrong "${live}"
                if installTLS 1 0 </dev/null; then exit 1; fi
                [[ ! -s "${events}" ]]
            else
                rm "${live}.crt" "${live}.key"
                pair wildcard "${XRAY_AGENT_TLS_DIR}/example.org"
                installTLS 1 0 </dev/null
                [[ "${TLSDomain}" == example.org && ! -s "${events}" ]]
            fi ;;
        dnslist)
            managed_record dns_cf,dns_cf
            renewalTLS all
            grep -F -- '--renew' "$events"
            cmp "$work/next.crt" "$live.crt" ;;
        pause|pausefail|pauserenew|restorefail|nohttp|panelpause|mixedpause|decline|stillbusy|cronbusy|interrupt|changedmaster)
            managed_record no
            rm -f "$work/stopped" "$work/probed"
            xray_agent_port_owner() {
                if [[ -e "$work/stopped" && "$fault" != stillbusy ]]; then echo 空闲; else echo nginx/123; fi
            }
            nginx() { [[ "$1" == -t ]]; }
            ss() {
                if [[ "$fault" == nohttp ]] && grep -q '^start$' "$events"; then return 0; fi
                if [[ "$fault" == changedmaster ]]; then
                    if [[ -e "$work/probed" ]]; then echo 'LISTEN 0 100 *:80 *:* users:(("new",pid=456,fd=9))'; return; fi
                    touch "$work/probed"
                fi
                echo 'LISTEN 0 100 *:80 *:* users:(("nginx",pid=123,fd=9))'
                if [[ "$fault" == mixedpause ]]; then echo 'LISTEN 0 10 [::]:80 *:* users:(("other",pid=42,fd=8))'; fi
            }
            systemctl() {
                case "$*" in
                    'show -p MainPID --value nginx.service') echo 123 ;;
                    'is-active --quiet nginx.service') [[ ! -e "$work/stopped" ]] ;;
                    'stop nginx.service') echo stop >>"$events"; touch "$work/stopped" ;;
                    'start nginx.service')
                        echo start >>"$events"
                        [[ "$fault" != restorefail ]] && rm "$work/stopped" ;;
                    'show -p ActiveState --value xray.service') echo active ;;
                    *) return 1 ;;
                esac
            }
            if [[ "$fault" == panelpause ]]; then 1pctl() { :; }; fi
            if [[ "$fault" == cronbusy ]]; then
                if (xray_agent_route_args RenewTLS) <<<$'2\ny'; then exit 1; fi
            elif [[ "$fault" == pauserenew ]]; then
                renewalTLS all <<<$'2\ny'
                grep -q '^--renew ' "$events"
            else
                local answer=y
                if [[ "$fault" == decline ]]; then answer=n; fi
                installSSLType=3 sslType=letsencrypt want_wildcard=false
                if xray_agent_cert_obtain issue "$domain" <<<"$(printf '2\n%s' "$answer")"; then
                    [[ "$fault" == pause ]] || exit 1
                elif [[ "$fault" == pause ]]; then exit 1; fi
            fi
            case "$fault" in
                panelpause|mixedpause|cronbusy|decline|changedmaster)
                    if grep -Eq '^(stop|start|--issue|--renew)' "$events"; then exit 1; fi ;;
                *)
                    [[ "$(grep -E '^(stop|start)$' "$events")" == $'stop\nstart' ]]
                    if [[ "$fault" != stillbusy ]]; then
                        [[ "$(grep -E '^(stop|start|--issue |--renew )' "$events" | cut -d' ' -f1 | paste -sd,)" == stop,--*,start ]]
                    fi
                    if [[ "$fault" == stillbusy ]] && grep -q '^--issue' "$events"; then exit 1; fi ;;
            esac
            if [[ "$fault" == pause || "$fault" == pauserenew ]]; then
                cmp "$work/next.crt" "$live.crt"
            else
                cmp "$work/soon.crt" "$live.crt"
            fi ;;
        renewalt)
            managed_record no
            echo "Le_Alt='second.example.org'" >>"$record/$domain.conf"
            if renewalTLS all <<<$'3\n1\nopaque-test-token'; then exit 1; fi
            if grep -q '^--issue' "$events"; then exit 1; fi
            cmp "$work/soon.crt" "$live.crt" ;;
        manualrelease|switchdns|renewdns)
            managed_record no
            installSSLType=3 sslType=letsencrypt want_wildcard=false
            if [[ "$fault" == manualrelease ]]; then
                xray_agent_port_owner() {
                    if [[ -e "$work/released" ]]; then echo 空闲; else touch "$work/released"; echo other; fi
                }
                xray_agent_cert_obtain issue "$domain" <<<1
                grep -q -- '--standalone' "$events"
            else
                if [[ "$fault" == renewdns ]]; then
                    renewalTLS all <<<$'3\n1\nopaque-test-token'
                else
                    xray_agent_cert_obtain issue "$domain" <<<$'3\n1\nopaque-test-token'
                fi
                grep -q -- '--dns dns_cf' "$events"
            fi
            cmp "$work/next.crt" "$live.crt"
            if grep -Eq 'nginx|opaque-test-token' "$events"; then exit 1; fi ;;
        renewdnsfail)
            managed_record no
            sslType=letsencrypt
            if renewalTLS all <<<$'3\n1\nopaque-test-token'; then exit 1; fi
            cmp "$work/soon.crt" "$live.crt" ;;
        busy|busyrenew|panelacme)
            case "$1" in
                busy)
                    rm -rf -- "${record}"
                    want_wildcard=false
                    installSSLType=3
                    sslType=letsencrypt
                    if xray_agent_cert_obtain issue "$domain" </dev/null; then exit 1; fi ;;
                busyrenew)
                    managed_record no
                    if renewalTLS all; then exit 1; fi ;;
                panelacme)
                    managed_record nginx:
                    if renewalTLS all; then exit 1; fi
                    [[ ! -s "$events" ]] ;;
            esac
            if grep -Eq 'nginx|--issue|--renew' "$events"; then exit 1; fi
            cmp "$work/soon.key" "$live.key"
            cmp "$work/soon.crt" "$live.crt" ;;
        fresh|issuefail)
            xray_agent_port_owner() { echo 空闲; }
            rm -rf -- "${record}"
            rm "${live}.crt" "${live}.key"
            installSSLType=3
            sslType=letsencrypt
            if [[ "$1" == issuefail ]]; then
                fault=ca
                if installTLS 1 0 </dev/null; then exit 1; fi
                [[ ! -e "${live}.crt" && ! -e "${live}.key" ]]
            else
                installTLS 1 0 </dev/null
                cmp "${work}/next.crt" "${live}.crt"
                [[ "$(stat -c %a "${live}.key")" == 600 ]]
            fi
            grep -F -- '--standalone' "$events"
            grep -F -- '-k ec-384 --server letsencrypt' "$events"
            if grep -q -- '--force' "$events"; then exit 1; fi
            if grep -q nginx "$events"; then exit 1; fi ;;
        valid)
            pair valid "${live}"
            installTLS 1 0 </dev/null
            [[ ! -s "${events}" ]] ;;
        repeated)
            renewalTLS all
            : >"$events"
            renewalTLS all
            [[ ! -s "$events" && "$(xray_agent_tls_share_params "$domain")" != *pcs=* ]] ;;
        rotate|inactive|force)
            if [[ "$1" == force ]]; then
                pair valid "${live}"
                xray_agent_cert_force_renew_all <<<y
            else
                renewalTLS all
            fi
            cmp "${work}/next.crt" "${live}.crt"
            cmp "${work}/next.key" "${live}.key"
            grep -F -- "--renew -d ${domain}" "${events}"
            if grep -Eq 'stop |start |--cron' "${events}"; then exit 1; fi
            if [[ "$1" == inactive ]]; then
                if grep -q restart "${events}"; then exit 1; fi
            else
                [[ "$(grep -c restart "${events}")" == 1 ]]
            fi
            cp "${events}" "${work}/first"
            renewalTLS all
            cmp "${events}" "${work}/first" ;;
        ca|key|san|trust|restart)
            if ( xray_agent_route_args RenewTLS ); then exit 1; fi
            cmp "${work}/soon.crt" "${live}.crt"
            cmp "${work}/soon.key" "${live}.key"
            grep -F -- '--renew' "${events}"
            if [[ "$1" == restart ]]; then [[ "$(grep -c restart "${events}")" == 2 ]]; fi ;;
        dns)
            rm -rf -- "${record}"
            rm "${live}.crt" "${live}.key"
            installSSLType=1
            sslType=letsencrypt
            installTLS 1 0 <<<$'1\nopaque-test-token'
            cmp "${work}/next.crt" "${live}.crt"
            grep -F -- "--issue -d ${domain}" "${events}"
            grep -F -- '-k ec-384 --server letsencrypt' "$events"
            if grep -q -- '--force' "$events"; then exit 1; fi
            if grep -Eq 'nginx|\\*\\.|opaque-test-token' "${events}"; then exit 1; fi ;;
        locked)
            exec 7<"${XRAY_AGENT_ETC_DIR}"
            flock -s 7
            if ( xray_agent_route_args RenewTLS ); then exit 1; fi
            [[ ! -s "${events}" ]] ;;
        unclaimed|partial|split|badrecord|unownedvalid)
            case "$1" in
                unclaimed) echo "Le_Webroot='dns_cf'" >"$record/$domain.conf" ;;
                partial) sed -i '/^Le_RealKeyPath/d' "$record/$domain.conf" ;;
                split) sed -i "s|$live.key|$XRAY_AGENT_TLS_DIR/.acme-$domain/candidate.key|" "$record/$domain.conf" ;;
                badrecord) managed_record dns_cf,no ;;
                unownedvalid)
                    pair valid "$live"
                    echo "Le_ReloadCmd='other-service'" >>"$record/$domain.conf" ;;
            esac
            cp "$record/$domain.conf" "$work/record-before"
            if renewalTLS all; then exit 1; fi
            [[ ! -s "$events" ]]
            cmp "$work/record-before" "$record/$domain.conf"
            [[ "$(xray_agent_tls_share_params "$domain")" == *pcs=* ]] ;;
        interrupted|external|hook|link)
            case "$1" in
                interrupted) mkdir "${XRAY_AGENT_TLS_DIR}/.rotate.unfinished" ;;
                external) echo "Le_RealKeyPath='/srv/other/service.key'" >>"${record}/${domain}.conf" ;;
                hook) echo "Le_ReloadCmd='reload-other'" >>"${record}/${domain}.conf" ;;
                link)
                    mkdir "${XRAY_AGENT_TLS_DIR}/.acme-${domain}"
                    ln -s "${live}.key" "${XRAY_AGENT_TLS_DIR}/.acme-${domain}/candidate.key" ;;
            esac
            if renewalTLS all; then exit 1; fi
            [[ ! -s "${events}" ]]
            cmp "${work}/soon.key" "${live}.key" ;;
        dual)
            routeIPv6=true
            publicIPv4CSV=192.0.2.10
            publicIPv6CSV=2001:db8::1
            xray_agent_cert_recommend_method false 192.0.2.10 2001:db8::2 空闲
            [[ "${certRecommendMethod}" == dns ]]
            xray_agent_cert_recommend_method false 192.0.2.10 2001:db8::1 空闲
            [[ "${certRecommendMethod}" == http ]]
            xray_agent_cert_recommend_method false 192.0.2.10 2001:db8::1 nginx/123
            [[ "$certRecommendMethod" == dns ]] ;;
        narrow)
            printf 'server_name api.%s;\n' "${domain}" >"${nginxConfigPath}alone.conf"
            leaf old "*.${domain}" 25
            pair old "${live}"
            if xray_agent_cert_publish "${work}/next" "${domain}"; then exit 1; fi
            cmp "${work}/old.crt" "${live}.crt" ;;
        missing)
            rm "${live}.crt"
            renewalTLS all
            cmp "${work}/next.crt" "${live}.crt" ;;
        manual)
            managed_record dns
            if renewalTLS all; then exit 1; fi
            if grep -q -- '--renew' "${events}"; then exit 1; fi
            cmp "${work}/soon.crt" "${live}.crt" ;;
        invalidchain)
            pair untrusted "${live}"
            installTLS 1 0 </dev/null
            cmp "${work}/next.crt" "${live}.crt" ;;
        invalidhash)
            : >"${live}.crt"
            if xray_agent_vless_profile_share_uri vless_tcp_tls "${UUID}" >"${work}/share"; then exit 1; fi
            [[ ! -s "${work}/share" ]] ;;
        foreignshare)
            echo "Le_RealKeyPath='/srv/other/service.key'" >>"${record}/${domain}.conf"
            [[ "$(xray_agent_tls_share_params "${domain}")" == *pcs=* ]] ;;
        ocsp)
            Hysteria2MasqueradeURL=https://example.org
            for interval in 0 3600; do
                if [[ "${interval}" == 3600 ]]; then
                    openssl req -new -x509 -key "${live}.key" -subj "/CN=${domain}" -days 5 \
                        -addext "subjectAltName=DNS:${domain}" \
                        -addext "authorityInfoAccess=OCSP;URI:http://ocsp.example.org/" -out "${live}.crt"
                fi
                for protocol in vless_tcp_tls hysteria2; do
                    xray_agent_render_install_profile_protocol "${protocol}" false
                done
                jq -es --argjson interval "${interval}" \
                    'all(.[]; (.inbounds[0].streamSettings.tlsSettings.certificates[0].ocspStapling // 0) == $interval)' \
                    "${configPath}02_VLESS_TCP_inbounds.json" "$(xray_agent_hysteria2_inbound_file)" >/dev/null
                "${ctlPath}" run -test -confdir "${configPath}" >/dev/null
            done ;;
        cache)
            cp "${work}/next.crt" "${record}/fullchain.cer"
            cp "${work}/next.crt" "${record}/${domain}.cer"
            cp "${work}/next.key" "${record}/${domain}.key"
            renewalTLS all
            cmp "${work}/next.crt" "${live}.crt"
            if grep -Fq -- '--renew' "${events}"; then exit 1; fi ;;
        share)
            pair valid "${live}"
            first="$(xray_agent_tls_share_params "${domain}")"
            pair next "${live}"
            [[ "${first}" == "$(xray_agent_tls_share_params "${domain}")" && "${first}" != *pcs=* ]]
            rm -rf -- "${record}"
            [[ "$(xray_agent_tls_share_params "${domain}")" == *pcs=* ]] ;;
        remove)
            if removeCert <<<$'1\ny'; then exit 1; fi
            cmp "${work}/soon.crt" "${live}.crt" ;;
        cron)
            touch "${XRAY_AGENT_ETC_DIR}/install.sh"
            echo '1 2 * * * /opt/other/install.sh task' >"${work}/cron"
            echo "30 1 * * * /bin/bash $XRAY_AGENT_ETC_DIR/install.sh RenewTLS >> $XRAY_AGENT_ETC_DIR/crontab_tls.log 2>&1" >>"${work}/cron"
            echo '2 3 * * * /opt/external/acme.sh --cron' >>"${work}/cron"
            installCronTLS 1
            installCronTLS 1
            [[ "$(wc -l <"${work}/cron")" == 3 ]]
            grep -F '/opt/external/acme.sh' "${work}/cron"
            grep -F '/opt/other/install.sh' "${work}/cron"
            grep -F "$XRAY_AGENT_ETC_DIR/install.sh RenewTLS" "${work}/cron"
            echo '2 3 * * * /opt/site/auto_update_geodata.sh' >>"$work/cron"
            echo '3 4 * * * /opt/other/install.sh RenewTLS' >>"$work/cron"
            touch "$XRAY_AGENT_XRAY_DIR/geoip.dat"
            auto_update_geodata
            auto_update_geodata
            grep -F "$XRAY_AGENT_ETC_DIR/auto_update_geodata.sh" "$work/cron"
            [[ "$(grep -Fxc "$(xray_agent_geodata_cron_line)" "$work/cron")" == 1 ]]
            xray_agent_remove_cron_jobs
            [[ "$(wc -l <"$work/cron")" == 4 ]]
            grep -F /opt/site/auto_update_geodata.sh "$work/cron"
            grep -F /opt/other/install.sh "$work/cron"
            [[ "$(xray_agent_tls_renew_cron_line | cut -d' ' -f1-2)" != "$(xray_agent_geodata_cron_line | cut -d' ' -f1-2)" ]] ;;
        cronfail)
            crontab() {
                if [[ "$1" == -l ]]; then echo 'read failure' >&2; return 1; fi
                touch "$work/overwritten"
            }
            if auto_update_geodata; then exit 1; fi
            [[ ! -e "$work/overwritten" ]] ;;
        separate)
            TLSDomain=udp.example.org
            pair udp "${XRAY_AGENT_TLS_DIR}/${TLSDomain}"
            Hysteria2MasqueradeURL=https://example.org
            xray_agent_render_install_profile_protocol hysteria2 false
            readInstallType
            readInstallProtocolType
            readConfigHostPathUUID
            [[ "${domain}" == edge.example.org ]]
            [[ "$(xray_agent_build_hysteria2_uri "${UUID}")" == *'@udp.example.org:443/?sni=udp.example.org'* ]]
            yaml="$(xray_agent_build_clash_subscription "${UUID}")"
            grep -F 'sni: "udp.example.org"' <<<"${yaml}"
            xray_agent_hysteria2_select_tls_domain <<<""
            [[ "${XRAY_AGENT_HYSTERIA2_SELECTED_DOMAIN}" == udp.example.org ]] ;;
        *) exit 2 ;;
    esac
    echo "PASS $1"
)

if [[ "$#" == 0 ]]; then
    set -- providers inventory reissue oldleaf oldchain losealt imported migrate retired txt missingwild \
        broken wrong wildcard fresh issuefail valid rotate inactive force ca key san trust restart dns locked cache share remove cron separate \
        interrupted external hook link dual missing narrow manual invalidchain invalidhash foreignshare ocsp busy busyrenew panelacme dnslist \
        unclaimed partial split badrecord unownedvalid cronfail repeated pause pausefail pauserenew restorefail panelpause \
        mixedpause decline stillbusy cronbusy interrupt manualrelease switchdns renewdns renewalt nohttp changedmaster renewdnsfail
fi
failed=0
for kind in "$@"; do
    rm -rf -- "${record}" "${XRAY_AGENT_TLS_DIR}"
    rm -f -- "${configPath}09_Hysteria2_inbounds.json"
    mkdir "${XRAY_AGENT_TLS_DIR}"
    printf 'server_name %s;\n' "${domain}" >"${nginxConfigPath}alone.conf"
    rm -f "${work}/saved"
    set +e
    ( set -e; scenario "${kind}" ) >"${work}/case.log" 2>&1
    status=$?
    set -e
    if [[ "${status}" == 0 ]] && grep -Fx "PASS ${kind}" "${work}/case.log"; then continue; fi
    echo "FAIL ${kind}"
    tail -n 6 "${work}/case.log"
    failed=1
done
exit "${failed}"
