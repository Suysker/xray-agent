#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export XRAY_AGENT_CHECK_ROOT
XRAY_AGENT_CHECK_ROOT="$(mktemp -d)"
trap 'rm -rf -- "${XRAY_AGENT_CHECK_ROOT}"' EXIT
export repo_root
mkdir -p "${XRAY_AGENT_CHECK_ROOT}"/{state,xray/conf}
cat >"${XRAY_AGENT_CHECK_ROOT}/install.sh" <<'EOF'
source "${repo_root}/install.sh"
XRAY_AGENT_ETC_DIR="${XRAY_AGENT_CHECK_ROOT}"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_ETC_DIR}/xray/conf"
systemctl() { return 1; }
EOF
printf '%s\n' '{"inbounds":[{"port":443}]}' >"${XRAY_AGENT_CHECK_ROOT}/xray/conf/09_Hysteria2_inbounds.json"
printf '%s\n' '{"ports":"21000-21010,22000","interval":25}' >"${XRAY_AGENT_CHECK_ROOT}/state/hysteria2-hop.json"

unshare --net bash -euo pipefail <<'EOF'
source "${XRAY_AGENT_CHECK_ROOT}/install.sh"
initVar
ports=21000-21010,22000
for attempt in 1 2; do
    bash "${repo_root}/lib/hysteria2-check.sh"
done
xray_agent_hysteria2_iptables_redirects check iptables "${ports}" 443
[[ "$(iptables -t nat -S PREROUTING | grep -c REDIRECT)" == 2 ]]
(
    iptables() {
        if [[ " $* " == *' -D '* ]]; then return 4; fi
        command iptables "$@"
    }
    if xray_agent_hysteria2_remove_hop_redirects "${ports}" 443; then
        echo 'Failed iptables deletion reported success' >&2
        exit 1
    fi
)
xray_agent_hysteria2_remove_hop_redirects "${ports}" 443
[[ "$(iptables -t nat -S PREROUTING)" != *REDIRECT* ]]
(
    iptables() {
        if [[ " $* " == *' -C '* ]]; then return 4; fi
        command iptables "$@"
    }
    if xray_agent_hysteria2_apply_hop_redirects "$ports" 443; then
        echo 'FAIL rule probe failure treated as missing'
        exit 1
    fi
    [[ "$(iptables -t nat -S PREROUTING)" != *REDIRECT* ]]
)
xray_agent_hysteria2_nft_apply_redirects "${ports}" 443
xray_agent_hysteria2_nft_redirects_present "${ports}" 443
nft add rule inet xray_agent prerouting udp dport 35000 redirect to :443
xray_agent_hysteria2_nft_remove_redirects
[[ "$(nft list chain inet xray_agent prerouting | grep -c redirect)" == 1 ]]
rm -f -- "${XRAY_AGENT_CHECK_ROOT}/state/hysteria2-hop.json"
printf '%s\n' '{"inbounds":[{"port":443,"streamSettings":{"finalmask":{"quicParams":{"udpHop":{"ports":"39000","interval":30}}}}}]}' >"${XRAY_AGENT_CHECK_ROOT}/xray/conf/09_Hysteria2_inbounds.json"
bash "${repo_root}/lib/hysteria2-check.sh"
[[ "$(iptables -t nat -S PREROUTING)" != *REDIRECT* ]]
echo 'Hysteria2 isolated REDIRECT checks passed'
(
    systemctl() { [[ "${!#}" == netfilter-persistent ]] || return 3; echo 'active (exited)'; }
    netfilter-persistent() { [[ "$1" == save ]]; }
    Hysteria2HopPorts="$ports"
    for attempt in 1 2; do
        allowPort 1443
        allowPort 443
        xray_agent_hysteria2_allow_hop_ports
    done
    for tool in iptables ip6tables; do
        [[ "$("$tool" -S INPUT | grep -c 'xray-agent')" == 4 ]] || { echo "FAIL $tool rule identity"; exit 1; }
    done
    iptables() { return 4; }
    if allowPort 8443; then echo 'FAIL netfilter error ignored'; exit 1; fi
)
(
    systemctl() { [[ "${!#}" == ufw ]] || return 3; echo 'active (exited)'; }
    ufw() {
        if [[ "$1" == status ]]; then printf 'Status: active\n1443/tcp ALLOW Anywhere\n'; else return 1; fi
    }
    sudo() { "$@"; }
    if (allowPort 443); then echo 'FAIL UFW partial port or ignored failure'; exit 1; fi
    if (allowPort 8443); then echo 'FAIL UFW exit success'; exit 1; fi
)
(
    systemctl() { [[ "${!#}" == firewalld ]] || return 3; echo 'active (running)'; }
    firewall-cmd() {
        local mode=runtime
        [[ " $* " != *' --permanent '* ]] || mode=permanent
        [[ " $* " == *' --zone=public '* ]] || return 2
        case "$*" in
            *--query-port=21000-21010/udp*) [[ -e "$mode" ]] ;;
            *--add-port=21000-21010/udp*) echo "$mode" >>"$mode" ;;
            *) return 2 ;;
        esac
    }
    cd "$XRAY_AGENT_CHECK_ROOT"
    Hysteria2HopPorts=21000-21010
    xray_agent_hysteria2_allow_hop_ports
    xray_agent_hysteria2_allow_hop_ports
    [[ "$(cat runtime)" == runtime && "$(cat permanent)" == permanent ]]
)
echo 'PASS firewall port, range, repeat and error handling'
EOF
