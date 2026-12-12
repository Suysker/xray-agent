#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
old_core="${1:-${XRAY_AGENT_TEST_OLD_XRAY_BINARY:-}}"
new_core="${2:-${XRAY_AGENT_TEST_XRAY_BINARY:-}}"
if [[ ! -x "${old_core}" || ! -x "${new_core}" ]]; then
    printf 'usage: bash %s /path/to/old/xray /path/to/new/xray\n' "$0" >&2
    exit 2
fi
test_root="$(mktemp -d)"
export XRAY_AGENT_PROJECT_ROOT="${repo_root}"
source "${repo_root}/lib/common.sh"
source "${repo_root}/lib/runtime.sh"
source "${repo_root}/lib/system.sh"
source "${repo_root}/lib/core.sh"
source "${repo_root}/lib/xray_hardening.sh"
XRAY_AGENT_ETC_DIR="${test_root}/runtime"
XRAY_AGENT_XRAY_DIR="${XRAY_AGENT_ETC_DIR}/xray"
XRAY_AGENT_XRAY_CONF_DIR="${XRAY_AGENT_XRAY_DIR}/conf"
ctlPath="${XRAY_AGENT_XRAY_DIR}/xray"
configPath="${XRAY_AGENT_XRAY_CONF_DIR}/"
nginxConfigPath="${test_root}/nginx/"
xrayCoreCPUVendor=Xray-linux-64
totalProgress=1
prereleaseStatus=false
pid_file="${test_root}/pid"
events="${test_root}/events"
log="${test_root}/output"
mode=normal

stop_process() {
    if [[ -s "${pid_file}" ]]; then
        kill "$(<"${pid_file}")" 2>/dev/null || true
        rm -f "${pid_file}"
    fi
}
trap 'stop_process; rm -rf -- "${test_root}"' EXIT
trap 'cat "${log}" >&2' ERR
mkdir -p "${configPath}"
touch "${log}"
old_version="$("${old_core}" version | awk 'NR==1 {print $2}')"
new_version="$("${new_core}" version | awk 'NR==1 {print $2}')"
xray_agent_version_ge "${new_version}" 26.11.9
for binary in "${old_core}" "${new_core}"; do
    release="$("${binary}" version | awk 'NR==1 {print "v" $2}')"
    mkdir "${test_root}/${release}"
    cp "${binary}" "${test_root}/${release}/xray"
    (
        cd "${test_root}/${release}"
        printf bundled-site >geosite.dat
        printf bundled-ip >geoip.dat
        zip -q0 release.zip xray geosite.dat geoip.dat
        printf 'SHA1= ignored\nSHA2-256= %s\n' "$(sha256sum release.zip | cut -d' ' -f1)" >release.zip.dgst
    )
done

xray_agent_github_fetch_releases() {
    [[ "$1" == XTLS/Xray-core ]] || return 1
    printf '%s\n' "[{\"tag_name\":\"v99.1.1\",\"draft\":true,\"prerelease\":false},
        {\"tag_name\":\"v99.1.2\"},
        {\"tag_name\":\"v99.1.3\",\"prerelease\":true},
        {\"tag_name\":\"v${new_version}\",\"prerelease\":false},
        {\"tag_name\":\"v${old_version}\",\"prerelease\":false}]" >"$2"
}

xray_agent_download_url_to_file() {
    local url="$1" dest="$2" tag
    tag="${url%/*}"
    tag="${tag##*/}"
    printf 'download %s\n' "${tag}" >>"${events}"
    [[ "${url}" == "https://github.com/XTLS/Xray-core/releases/download/${tag}/Xray-linux-64.zip"* ]] || return 1
    if [[ "${mode}" == wrong-version ]]; then tag="v${old_version}"; fi
    case "${url}" in
        *.zip.dgst)
            case "${mode}" in
                no-hash) return 1 ;;
                bad-hash) printf 'SHA2-256= %064d\n' 0 >"${dest}" ;;
                malformed) printf 'SHA1= 1234\n' >"${dest}" ;;
                *) cp "${test_root}/${tag}/release.zip.dgst" "${dest}" ;;
            esac
            ;;
        *.zip) cp "${test_root}/${tag}/release.zip" "${dest}" ;;
        *) return 1 ;;
    esac
}

xray_agent_prepare_core_upgrade() {
    printf 'prepare\n' >>"${events}"
    [[ "${mode}" != cancel-upgrade ]]
}

xray_agent_stage_core_config() {
    local candidate="$1" target="$2"
    cmp -s "${new_core}" "${candidate}" || return 1
    printf 'stage\n' >>"${events}"
    [[ "${mode}" != fail-stage ]] || return 1
    cp -a "${configPath}" "${target}" || return 1
    printf '%s\n' '{"log":{"loglevel":"warning"}}' >"${target}/00_log.json"
    if [[ "${mode}" == invalid-candidate ]]; then
        printf '{' >"${target}/bad.json"
    fi
}

xray_agent_switch_core_config() {
    printf 'switch\n' >>"${events}"
    mv -T "${configPath%/}" "$2" || return 1
    [[ "${mode}" != fail-switch ]] || return 1
    mv -T "$1" "${configPath%/}"
}

xray_agent_restore_core_config() {
    printf 'restore\n' >>"${events}"
    [[ "${mode}" != fail-restore ]] || return 1
    if [[ -d "${configPath}" ]]; then
        mv -T "${configPath%/}" "${1}.failed" || return 1
    fi
    mv -T "$1" "${configPath%/}"
}

systemctl() {
    case "$1" in
        show)
            case "$*" in
                *MainPID*) cat "${pid_file}" ;;
                *ActiveState*) if [[ -s "${pid_file}" ]]; then echo active; else echo inactive; fi ;;
                *) return 1 ;;
            esac
            ;;
        is-active) [[ -s "${pid_file}" ]] && kill -0 "$(<"${pid_file}")" ;;
        stop)
            [[ "${mode}" != fail-stop ]] || return 1
            stop_process ;;
        reset-failed) return 0 ;;
        start | restart)
            [[ "$2" == xray.service ]] || return 1
            printf 'restart %s\n' "$(xray_agent_xray_version_number)" >>"${events}"
            stop_process
            if [[ "${mode}" == fail-both ]]; then return 1; fi
            if cmp -s "${new_core}" "${ctlPath}"; then
                case "${mode}" in
                    fail-start | fail-restore) return 1 ;;
                    wrong-pid) sleep 20 > /dev/null & echo "$!" >"${pid_file}"; return 0 ;;
                esac
            fi
            "${ctlPath}" run -confdir "${configPath}" >"${test_root}/service.log" 2>&1 &
            echo "$!" >"${pid_file}"
            ;;
        *) return 1 ;;
    esac
}

expect_failure() {
    if "$@" >"${log}" 2>&1; then
        printf 'unexpected success: %s (%s)\n' "$*" "${mode}" >&2
        return 1
    fi
    if grep -Eq '已(安装|更新到|切换到|重新安装)' "${log}"; then return 1; fi
}

cp "${old_core}" "${ctlPath}"
expect_failure xray_agent_require_supported_core
grep -q '26.11.9' "${log}"
unset XRAY_AGENT_TEST_RELEASES_JSON
[[ "$(xray_agent_xray_current_release_channel)" == stable ]]
for channel in stable prerelease unknown; do
    case "${channel}" in
        stable) value=false ;;
        prerelease) value=true ;;
        unknown) value=null ;;
    esac
    XRAY_AGENT_TEST_RELEASES_JSON="[{\"tag_name\":\"v${old_version}\",\"prerelease\":${value}}]"
    [[ "$(xray_agent_xray_current_release_channel)" == "${channel}" ]]
done
[[ "$(xray_agent_xray_latest_version false)" == "v${new_version}" ]]
[[ "$(xray_agent_xray_latest_version true)" == v99.1.3 ]]
printf 'release channels passed\n'

rm "${ctlPath}"
installXray 1 >"${log}" 2>&1
cmp "${new_core}" "${ctlPath}"
xray_agent_require_supported_core
: >"${events}"
installXray 1 >"${log}" 2>&1
[[ ! -s "${events}" ]]
[[ "$(<"${XRAY_AGENT_XRAY_DIR}/geoip.dat")" == bundled-ip ]]
[[ "$(<"${XRAY_AGENT_XRAY_DIR}/geosite.dat")" == bundled-site ]]
[[ ! -e "${pid_file}" ]]
expect_failure updateXray <<<y
printf 'first installation passed\n'

cp "${old_core}" "${ctlPath}"
cp "$(dirname "${old_core}")/geoip.dat" "${XRAY_AGENT_XRAY_DIR}/geoip.dat"
printf custom-site >"${XRAY_AGENT_XRAY_DIR}/geosite.dat"
conf="${configPath}02_VLESS_TCP_inbounds.json"
printf '%s\n' '{"routing":{"rules":[{"ip":["geoip:private"],"outboundTag":"block"}]}}' >"${conf}"
cp "${conf}" "${test_root}/original.json"
: >"${events}"
expect_failure installXray 1
expect_failure xray_agent_install_xray_release "v${old_version}"
expect_failure reloadCore
expect_failure xrayVersionManageMenu 1 <<<5
[[ ! -s "${events}" ]]
systemctl restart xray.service
old_pid="$(<"${pid_file}")"
: >"${events}"
mode=cancel-upgrade
expect_failure updateXray <<<y
[[ "$(<"${events}")" == prepare ]]
[[ "$(<"${pid_file}")" == "${old_pid}" ]]
cmp "${test_root}/original.json" "${conf}"
for mode in bad-hash no-hash malformed wrong-version fail-stage invalid-candidate invalid-config; do
    if [[ "${mode}" == invalid-config ]]; then printf '{' >"${configPath}bad.json"; fi
    expect_failure updateXray <<<y
    cmp "${old_core}" "${ctlPath}"
    cmp "${test_root}/original.json" "${conf}"
    [[ ! -e "${configPath}00_log.json" ]]
    [[ "$(<"${pid_file}")" == "${old_pid}" ]]
    if grep -Eq '^(restart|switch)' "${events}"; then exit 1; fi
done
rm "${configPath}bad.json"
mode=fail-switch
expect_failure updateXray <<<y
cmp "${old_core}" "${ctlPath}"
cmp "${test_root}/original.json" "${conf}"
[[ "$(<"${pid_file}")" == "${old_pid}" ]]
printf 'reinstall and preflight failures passed\n'

for mode in fail-start wrong-pid; do
    expect_failure xrayVersionManageMenu 1 <<<$'1\ny'
    cmp "${old_core}" "${ctlPath}"
    [[ "/proc/$(<"${pid_file}")/exe" -ef "${ctlPath}" ]]
    cmp "${test_root}/original.json" "${conf}"
    [[ ! -e "${configPath}00_log.json" ]]
    [[ "$(grep '^restart' "${events}" | tail -2)" == "restart ${new_version}"$'\n'"restart ${old_version}" ]]
done
mode=fail-both
expect_failure updateXray <<<y
cmp "${old_core}" "${ctlPath}"
grep -q '恢复.*失败' "${log}"
mode=fail-start
expect_failure updateXray <<<y
[[ ! -s "${pid_file}" ]]
cmp "${old_core}" "${ctlPath}"
printf 'service rollback passed\n'

mode=normal
expect_failure xrayVersionManageMenu 1 <<<$'2\ny'
[[ "${prereleaseStatus}" == false ]]
ln "${ctlPath}" "${test_root}/old-link"
xrayVersionManageMenu 1 <<<$'1\ny' >"${log}" 2>&1
cmp "${new_core}" "${ctlPath}"
cmp "${old_core}" "${test_root}/old-link"
cmp "${test_root}/original.json" "${conf}"
jq -e '.log.loglevel == "warning"' "${configPath}00_log.json" >/dev/null
[[ "/proc/$(<"${pid_file}")/exe" -ef "${ctlPath}" ]]
mode=bad-hash
expect_failure xrayVersionManageMenu 1 <<<$'1\ny'
cmp "${new_core}" "${ctlPath}"
mode=normal
: >"${events}"
expect_failure xrayVersionManageMenu 1 <<<$'3\n2\ny'
if grep -Fq "v${old_version}" "${log}"; then exit 1; fi
expect_failure updateXray "v${old_version}" <<<y
[[ ! -s "${events}" ]]
xrayVersionManageMenu 1 <<<$'1\ny' >"${log}" 2>&1
cmp "${new_core}" "${ctlPath}"
[[ "/proc/$(<"${pid_file}")/exe" -ef "${ctlPath}" ]]
cmp "$(dirname "${old_core}")/geoip.dat" "${XRAY_AGENT_XRAY_DIR}/geoip.dat"
[[ "$(<"${XRAY_AGENT_XRAY_DIR}/geosite.dat")" == custom-site ]]
stop_process
rm "${ctlPath}"
mode=wrong-version
expect_failure installXray 1
[[ ! -e "${ctlPath}" ]]
mode=normal
installXray 1 >"${log}" 2>&1
cmp "${new_core}" "${ctlPath}"
[[ ! -e "${pid_file}" ]]
mode=fail-start
expect_failure reloadCore
handleXray() { xray_agent_error "unexpected handleXray"; }
pgrep() { echo "$$"; }
expect_failure checkGFWStatue 1
expect_failure xrayVersionManageMenu 1 <<<5
mode=normal
reloadCore
[[ "/proc/$(<"${pid_file}")/exe" -ef "${ctlPath}" ]]
checkGFWStatue 1 >"${log}"
mode=fail-stop
expect_failure xrayVersionManageMenu 1 <<<4
mode=normal
xrayVersionManageMenu 1 <<<4 >"${log}"
[[ ! -e "${pid_file}" ]]
xrayVersionManageMenu 1 <<<5 >"${log}"
[[ "/proc/$(<"${pid_file}")/exe" -ef "${ctlPath}" ]]
[[ -z "$(find "${XRAY_AGENT_XRAY_DIR}" -maxdepth 1 -name '.xray-update.*' -print)" ]]
mode=fail-restore
expect_failure updateXray <<<y
failed_stage="$(find "${XRAY_AGENT_XRAY_DIR}" -maxdepth 1 -name '.xray-update.*' -print)"
cmp "${test_root}/original.json" "${failed_stage}/previous-conf/02_VLESS_TCP_inbounds.json"
grep -Fq "${failed_stage}" "${log}"
printf 'core upgrade tests passed: %s -> %s, downgrade blocked\n' "${old_version}" "${new_version}"
