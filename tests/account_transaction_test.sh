#!/usr/bin/env bash

set -euo pipefail
umask 077
repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${XRAY_AGENT_TEST_NETNS:-false}" != true ]]; then
    exec unshare --net env XRAY_AGENT_TEST_NETNS=true bash "$0" "$@"
fi
ip link set lo up
ip address replace 203.0.114.10/32 dev lo
if [[ "${1:-all}" == all || "${1:-}" == invariants ]]; then
    failures=0
    for scenario in multiline duplicate extra hidden collision whitespace paths flow; do
        if ! bash "$0" "${scenario}"; then
            echo "FAIL ${scenario}" >&2
            failures=$((failures+1))
        fi
    done
    if ((failures)) || [[ "${1:-}" == invariants ]]; then exit "${failures}"; fi
fi
source "${repo_root}/install.sh"
source "${repo_root}/tests/egress_vless_client.sh"
test_core="${XRAY_AGENT_TEST_XRAY_BINARY:?set XRAY_AGENT_TEST_XRAY_BINARY to a supported Xray executable}"
test_root="$(mktemp -d)"
pid_file="${test_root}/pid"
events="${test_root}/events"
fault=
state=inactive
primary=1c27cc0c-e07f-48c4-83ca-f3aed66ca2c5
second=78fea94a-45bc-4b8e-86cb-05bb8345c738
add_input=$'2\ny\n1\n'"${second}"
remove_input=$'3\n2\ny'

stop_process() {
    if [[ -s "${pid_file}" ]]; then
        kill "$(<"${pid_file}")" 2>/dev/null || true
        rm -f "${pid_file}"
    fi
}
trap 'stop_process; if [[ -n "${origin_pid:-}" ]]; then kill "${origin_pid}" || true; fi; rm -rf -- "${test_root}"' EXIT
trap 'if [[ -f "${test_root}/core.log" ]]; then tail -10 "${test_root}/core.log" >&2; fi' ERR

probe_account() (
    local outbound client_pid result
    outbound="$(egress_test_vless_outbound 31305 "$1")"
    jq -n --argjson outbound "${outbound}" '{
        inbounds:[{listen:"127.0.0.1",port:19080,protocol:"socks"}],
        outbounds:[$outbound + {streamSettings:{network:"xhttp",xhttpSettings:{path:"/example"}}}]
    }' >"${test_root}/client.json"
    "${ctlPath}" run -c "${test_root}/client.json" </dev/null >>"${test_root}/client.log" 2>&1 &
    client_pid=$!
    trap 'kill "${client_pid}" 2>/dev/null || true; wait "${client_pid}" || true' EXIT
    for attempt in {1..60}; do
        kill -0 "${client_pid}" || return 1
        if (exec 6<>/dev/tcp/127.0.0.1/19080) 2>/dev/null; then break; fi
        sleep 0.05
    done
    (( attempt < 60 )) || return 1
    if result="$(curl -fsS --max-time 3 --noproxy '' --socks5 127.0.0.1:19080 http://203.0.114.10:19082/check)"; then
        [[ "$2" == allow && "${result}" == authenticated ]] || return 1
    else
        if [[ "$2" != deny ]] || ! kill -0 "${client_pid}"; then
            tail -n 12 "${test_root}/"{client,core,origin}.log >&2
            return 1
        fi
        grep -F "invalid request user id: $1" "${test_root}/core.log" | tail -1
    fi
    echo "PASS XHTTP: $2"
)

systemctl() {
    case "$1" in
        restart|reset-failed|stop) service_action "$1" || return 1; return 0 ;;
    esac
    case "$1:$3" in
        show:ActiveState) echo "${state}" ;;
        show:MainPID) cat "${pid_file}" ;;
        is-active:*)
            kill -0 "$(<"${pid_file}")" || return 1
            [[ "${fault}" != evacuate && "${fault}" != restore ]] ;;
        *) return 1 ;;
    esac
}

service_action() {
    printf '%s\n' "$1" >>"${events}"
    case "$1" in
        reset-failed) return 0 ;;
        stop)
            [[ "${fault}" != stop_failure ]] || return 1
            stop_process
            return 0 ;;
        restart) stop_process ;;
        *) return 1 ;;
    esac
    if [[ "${fault}" == recovery ]]; then return 1; fi
    "${ctlPath}" run -confdir "${configPath}" </dev/null >>"${test_root}/core.log" 2>&1 &
    echo "$!" >"${pid_file}"
    if [[ "${fault}" == terminate && $(wc -l <"${events}") == 1 ]]; then
        echo "${fault}" >"${test_root}/injected"
        kill -TERM "${BASHPID}"
    fi
    if [[ "${fault}" == stop_failure || ( "${fault}" == restart && $(wc -l <"${events}") == 1 ) ]]; then return 1; fi
}

xray_agent_tool_status_header() { :; }
checkSystem() { :; }
checkCPUVendor() { :; }
menu() { xray_agent_dispatch_menu_selection 3; }

rm() {
    if [[ "${fault}" == cleanup && "${!#}" == "${XRAY_AGENT_XRAY_DIR}"/.accounts.* ]]; then
        return 1
    fi
    command rm "$@"
}

mv() {
    case "${fault}:$1" in
        write:*08_VLESS_XHTTP_inbounds.json.tmp) return 1 ;;
        *:-T)
            case "${fault}:$3:${!#}" in
                first:*:*/previous-conf|switch:*/conf:"${configPath%/}"|\
                evacuate:*:*/previous-conf.failed|restore:*/previous-conf:"${configPath%/}")
                    echo "${fault}" >"${test_root}/injected"
                    return 1 ;;
                signal:*:*/previous-conf|kill:*:*/previous-conf|hangup:*/conf:"${configPath%/}")
                    command mv "$@" || return 1
                    echo "${fault}" >"${test_root}/injected"
                    case "${fault}" in
                        signal) kill -TERM "${BASHPID}" ;;
                        kill) kill -KILL "${BASHPID}" ;;
                        hangup) kill -HUP "${BASHPID}" ;;
                    esac
                    return ;;
            esac ;;
    esac
    command mv "$@"
}

XRAY_AGENT_ETC_DIR="${test_root}/runtime"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
XRAY_AGENT_XRAY_BINARY="${test_core}"
XRAY_AGENT_TLS_DIR="${XRAY_AGENT_ETC_DIR}/tls"
initVar
nginxConfigPath="${test_root}/nginx/"
mkdir -p "${configPath}" "${nginxConfigPath}" "${XRAY_AGENT_TLS_DIR}"
networkDetected=true
routeIPv4=true
loopbackIPv4=true
TLSDomain=example.org
path=example
Port=1443
RealityPort=2443
RealityServerNames=www.example.org
RealityDestDomain=www.example.org:443
RealityShortID=0123456789abcdef
Hysteria2MasqueradeURL=https://example.org
UUID="${primary}"
VLESSDecryption=none
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=example.org \
    -days 1 -out "${XRAY_AGENT_TLS_DIR}/example.org.crt" -keyout "${XRAY_AGENT_TLS_DIR}/example.org.key"
xray_agent_generate_reality_keypair
XRAY_AGENT_INSTALL_PROFILE_PROTOCOLS=vless_tcp_tls,vless_reality_tcp,vless_xhttp,hysteria2
for protocol in vless_tcp_tls vless_reality_tcp vless_xhttp hysteria2; do
    xray_agent_render_install_profile_protocol "${protocol}" false
done
tls="${configPath}02_VLESS_TCP_inbounds.json"
printf '{"log":{"loglevel":"info"}}\n' >"${configPath}00_log.json"
printf '{"outbounds":[{"protocol":"freedom","tag":"direct"}]}\n' >"${configPath}10_outbounds.json"
xray_agent_json_update_file "${tls}" '.inbounds[0].settings.clients[0].email="keep"'
readInstallType
readInstallProtocolType
xray_agent_validate_inbound_source
"${ctlPath}" run -test -confdir "${configPath}" >/dev/null
cp -a "${configPath}" "${test_root}/initial"
: >"${events}"

expect_users() {
    local expected
    expected="$(printf '%s\n' "$@" | sort)"
    jq -es --arg ids "${expected}" '
        length==4 and all(.[]; .inbounds[0] |
            (.settings.clients | map(if .auth then .auth else .id end) | sort | join("\n")) == $ids
            and (if .protocol=="hysteria" then all(.settings.clients[]; .auth==.email and .level==0)
                 elif .streamSettings.network=="xhttp" then all(.settings.clients[]; has("flow")|not)
                 else all(.settings.clients[]; .flow=="xtls-rprx-vision") end))
    ' "${configPath}"*inbounds.json >/dev/null
    jq -e '.inbounds[0].settings.clients[0].email=="keep"' "${tls}" >/dev/null
    [[ "$(xray_agent_subscription_users)" == "${expected}" ]]
    xray_agent_validate_inbound_source
}

unchanged() {
    diff -qr "${test_root}/$1" "${configPath}"
    [[ ! -s "${events}" ]]
    if [[ "$1" != batch ]] && compgen -G "${XRAY_AGENT_XRAY_DIR}/.accounts.*" >/dev/null; then
        echo "unexpected pending transaction: $2" >&2
        exit 1
    fi
    printf 'PASS unchanged: %s\n' "$2"
}

reject() {
    if xray_agent_dispatch_menu_selection 3 <<<"$1"; then
        echo "unexpected success: $2" >&2
        exit 1
    fi
}

interrupt_change() {
    fault="$1"
    reject "${add_input}" "${fault}"
    [[ "$(<"${test_root}/injected")" == "${fault}" ]]
    rm "${test_root}/injected"
    fault=
}

inspect_pending() {
    local -a stages=("${XRAY_AGENT_XRAY_DIR}"/.accounts.*)
    [[ "${#stages[@]}" == 1 && -d "${stages[0]}" ]]
    pending="${stages[0]}"
    diff -qr "${test_root}/initial" "${pending}/previous-conf"
}

recover_initial() {
    if [[ -d "${configPath}" ]]; then
        mv -T -- "${configPath%/}" "${pending}/previous-conf.failed"
    fi
    mv -T -- "${pending}/previous-conf" "${configPath%/}"
    : >"${events}"
    reject "${add_input}" 'pending transaction'
    mv "${pending}" "${test_root}/$1"
    unchanged initial "manual recovery after $1"
}

invalid_source() {
    local scenario="$1" file input="${add_input}"
    case "${scenario}" in
        multiline|duplicate)
            for file in "${configPath}"*inbounds.json; do
                xray_agent_json_update_file "${file}" '
                    .inbounds[0].settings.clients |=
                    if $scenario=="multiline" then map(
                        if .auth then .auth="one\ntwo" else .id="one\ntwo" end)
                    else . + [.[0] | if .auth then .auth |= ascii_upcase | .email=.auth
                                     else .id |= ascii_upcase | del(.email) end] end
                ' --arg scenario "${scenario}"
            done
            input=$'3\n1\ny' ;;
        extra|hidden)
            file="${configPath}extra.json"
            if [[ "${scenario}" == hidden ]]; then file="${configPath}.extra.json"; fi
            jq '.inbounds[0] |= (.tag="extra" | .port=5443)' "${tls}" >"${file}"
            "${ctlPath}" run -dump -confdir "${configPath}" | jq -er '.inbounds | length' ;;
        collision)
            xray_agent_json_update_file "${tls}" '.inbounds[0].tag="VLESSXHTTP"'
            "${ctlPath}" run -dump -confdir "${configPath}" | jq -er '.inbounds | length' ;;
        whitespace) input=$'2\ny\n1\n   ' ;;
        paths)
            cp -a "${configPath}" "${test_root}/other"
            XRAY_AGENT_XRAY_CONF_DIR="${test_root}/other" ;;
        flow)
            xray_agent_json_update_file "$(xray_agent_xhttp_inbound_file)" '.inbounds[0].settings.clients[0].flow="xtls-rprx-vision"'
            jq() {
                if [[ "$*" == *'--arg flow '* && "${!#}" == *08_VLESS_XHTTP_inbounds.json ]]; then
                    touch "${test_root}/injected"
                    return 5
                fi
                command jq "$@"
            } ;;
    esac
    cp -a "${configPath}" "${test_root}/before"
    reject "${input}" "${scenario}"
    if [[ "${scenario}" == flow ]]; then [[ -e "${test_root}/injected" ]]; fi
    unchanged before "${scenario}"
}

expect_users "${primary}"
case "${1:-all}" in
    multiline|duplicate|extra|hidden|collision|whitespace|paths|flow)
        invalid_source "$1"
        exit 0 ;;
    all)
        xray_agent_render_dokodemo_port 5443
        cp "${configPath}02_dokodemodoor_inbounds_5443.json" "${test_root}/initial/"
        ;;
esac
case "${1:-all}" in
    last|all)
        xray_agent_dispatch_menu_selection 3 <<< $'3\n1\ny' || true
        unchanged initial last ;;
esac
case "${1:-all}" in
    write|all)
        fault=write
        reject "${add_input}" write
        unchanged initial write ;;
esac
case "${1:-all}" in
    restart|lifecycle|all)
        fault=restart
        for state in inactive failed; do
            reject "${add_input}" restart
            diff -qr "${test_root}/initial" "${configPath}"
            [[ "$(<"${events}")" == $'restart\nstop' && ! -f "${pid_file}" ]]
            echo "PASS rollback from ${state} to stopped"
            : >"${events}"
        done
        state=inactive ;;
esac
case "${1:-all}" in
    all|lifecycle) ;;
    last|write|restart) exit 0 ;;
    *) echo "unknown scenario: $1" >&2; exit 2 ;;
esac

fault=
xray_agent_dispatch_menu_selection 3 <<< $'2\nn'
xray_agent_dispatch_menu_selection 3 <<< $'2\ny\n1' || true
unchanged initial 'cancel add and EOF'
(
    exec 7<"${XRAY_AGENT_XRAY_DIR}"
    flock -n 7
    reject "${add_input}" busy
)
unchanged initial busy
(
    mkfifo "${test_root}/release"
    exec 7<>"${test_root}/release"
    (
        menu() {
            echo 'entered' >"${test_root}/other-session"
            read -r -t 10 release
        }
        xray_agent_main
    ) <&7 &
    reader=$!
    for attempt in {1..100}; do
        [[ ! -s "${test_root}/other-session" ]] || break
        sleep 0.05
    done
    [[ -s "${test_root}/other-session" ]]
    if xray_agent_main <<<"${add_input}"; then exit 1; fi
    echo release >&7
    wait "${reader}"
)
unchanged initial 'other CLI session'
mv "${configPath%/}" "${test_root}/external"
ln -s "${test_root}/external" "${configPath%/}"
reject "${add_input}" 'symlink config directory'
unchanged initial 'symlink config directory'
[[ -L "${configPath%/}" ]]
diff -qr "${test_root}/initial" "${test_root}/external"
unlink "${configPath%/}"
mv "${test_root}/external" "${configPath%/}"
state=activating
reject "${add_input}" unstable
unchanged initial unstable
state=inactive
for transition in first switch signal hangup; do
    interrupt_change "${transition}"
    unchanged initial "${transition}"
done
interrupt_change terminate
[[ "$(<"${events}")" == $'restart\nstop' && ! -f "${pid_file}" ]]
: >"${events}"
unchanged initial 'TERM during restart'
interrupt_change kill
[[ ! -e "${configPath%/}" && ! -s "${events}" ]]
inspect_pending
[[ -d "${pending}/conf" ]]
(
    menu() { touch "${test_root}/unsafe"; }
    xray_agent_backup_menu() { echo "$1" >"${test_root}/mode"; }
    if xray_agent_main <<<1; then exit 1; fi
    xray_agent_main <<<16
    [[ ! -f "${test_root}/unsafe" && "$(<"${test_root}/mode")" == recovery ]]
    [[ ! -e "${configPath%/}" ]]
)
recover_initial SIGKILL
xray_agent_json_update_file "${tls}" '.inbounds[0].settings.clients[0].id=$id' --arg id "${second}"
cp -a "${configPath}" "${test_root}/split"
reject $'3\n1\ny' divergent
unchanged split divergent
cp "${test_root}/initial/${tls##*/}" "${tls}"
printf '{"outbounds":[{"protocol":"invalid"}]}\n' >"${configPath}broken.json"
cp -a "${configPath}" "${test_root}/invalid"
reject "${add_input}" invalid
unchanged invalid 'real core rejects candidate'
rm "${configPath}broken.json"

mkdir "${test_root}/origin"
echo authenticated >"${test_root}/origin/check"
python3 -m http.server 19082 --bind 203.0.114.10 --directory "${test_root}/origin" >"${test_root}/origin.log" 2>&1 &
origin_pid=$!
for transition in evacuate restore; do
    interrupt_change "${transition}"
    [[ "$(<"${events}")" == $'restart\nstop' && ! -f "${pid_file}" ]]
    inspect_pending
    if [[ "${transition}" == evacuate ]]; then
        [[ ! -e "${pending}/previous-conf.failed" ]]
        expect_users "${primary}" "${second}"
    else
        [[ ! -e "${configPath%/}" && -d "${pending}/previous-conf.failed" ]]
        diff -qr "${test_root}/evacuate/previous-conf.failed" "${pending}/previous-conf.failed"
    fi
    if (exec 6<>/dev/tcp/127.0.0.1/31305) 2>/dev/null; then exit 1; fi
    echo "PASS stopped candidate after ${transition} failure"
    recover_initial "${transition}"
done
fault=stop_failure
reject "${add_input}" 'stop failure' 2>"${test_root}/stop.log"
grep -F '停服失败' "${test_root}/stop.log"
[[ "$(<"${events}")" == $'restart\nstop' ]]
diff -qr "${test_root}/initial" "${configPath}"
stop_process
mv "${XRAY_AGENT_XRAY_DIR}"/.accounts.* "${test_root}/stop_failed"
: >"${events}"
fault=cleanup
state=failed
xray_agent_dispatch_menu_selection 3 <<<"${add_input}" 2>"${test_root}/cleanup.log"
grep -F '已生效' "${test_root}/cleanup.log"
fault=
inspect_pending
expect_users "${primary}" "${second}"
xray_agent_xray_service_running
probe_account "${second}" allow
reject "${remove_input}" 'cleanup pending'
[[ "$(<"${events}")" == restart ]]
mv "${pending}" "${test_root}/committed"
echo 'PASS committed despite cleanup failure; no automatic rollback'
state=active
xray_agent_main <<<"${remove_input}"
expect_users "${primary}"
xray_agent_xray_service_running
echo 'PASS retry after manual recovery'
[[ "${1:-all}" != lifecycle ]] || exit 0
(
    menu() {
        currentInstallProtocolType=0
        xray_agent_dispatch_menu_selection 3
    }
    xray_agent_main <<< $'2\ny\n1\n'"${primary^^}"$'\n'"${second}"
)
expect_users "${primary}" "${second}"
xray_agent_xray_service_running
probe_account "${second}" allow
state=active
cp -a "${configPath}" "${test_root}/added"
: >"${events}"
xray_agent_dispatch_menu_selection 3 <<< $'3\n2\nn'
unchanged added 'cancel remove'
xray_agent_dispatch_menu_selection 3 <<< $'3\n18446744073709551618\ny' || true
unchanged added 'overflowing index'
printf 'previous interrupted write\n' >"${tls}.tmp"
cp "${tls}.tmp" "${test_root}/added/"
reject "${remove_input}" 'pending write'
unchanged added 'pending write'
rm "${tls}.tmp" "${test_root}/added/${tls##*/}.tmp"
fault=write
reject "${remove_input}" remove
unchanged added 'remove write'
fault=restart
reject "${remove_input}" restart
diff -qr "${test_root}/added" "${configPath}"
[[ "$(<"${events}")" == $'restart\nreset-failed\nrestart' ]]
xray_agent_xray_service_running
echo 'PASS rollback to active'
probe_account "${second}" allow
fault=
xray_agent_dispatch_menu_selection 3 <<<"${remove_input}"
expect_users "${primary}"
xray_agent_xray_service_running
echo 'PASS retry remove'
probe_account "${second}" deny
probe_account "${primary}" allow
xray_agent_dispatch_menu_selection 3 <<< $'2\ny\n2'
mapfile -t users < <(xray_agent_subscription_users)
[[ "${#users[@]}" == 3 ]]
expect_users "${users[@]}"
xray_agent_xray_service_running
echo 'PASS batch'
cp -a "${configPath}" "${test_root}/batch"
fault=recovery
: >"${events}"
reject "${add_input}" recovery
diff -qr "${test_root}/batch" "${configPath}"
[[ "$(<"${events}")" == $'restart\nreset-failed\nrestart\nstop' && ! -f "${pid_file}" ]]
compgen -G "${XRAY_AGENT_XRAY_DIR}/.accounts.*" >/dev/null
: >"${events}"
fault=
reject "${add_input}" unresolved
unchanged batch 'recovery requires inspection'
echo 'Account transaction tests passed'
