#!/usr/bin/env bash
set -euo pipefail

export repo_root
repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unshare --mount --net --propagation private bash -euo pipefail <<'TEST'
mount -t tmpfs tmpfs /etc
mount -t tmpfs tmpfs /run
export work
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir -p bin package /etc/systemd/system
export PATH="$work/bin:$PATH"
cat >bin/systemctl <<'SH'
#!/bin/bash
[[ "$*" == daemon-reload ]] || exit 1
echo reload >>"$work/events"
SH
cat >bin/jq <<'SH'
#!/bin/bash
if [[ -n "${NO_JQ:-}" ]]; then
    touch "$work/jq-requested"
    exit 1
fi
exec /usr/bin/jq "$@"
SH
cat >bin/mv <<'SH'
#!/bin/bash
if [[ -n "${FAIL_SWITCH:-}" && ! -e "$work/interrupted" && "${!#}" == /etc/xray-agent/templates ]]; then
    touch "$work/interrupted"
    kill -TERM "$PPID"
    exit 1
fi
exec /usr/bin/mv "$@"
SH
chmod +x bin/*
cp -R "$repo_root"/{lib,profiles,templates,packaging,docs,install.sh,README.md,VERSION,LICENSE} package/
cp package/install.sh bootstrap.sh
cat >package/lib/cli.sh <<'SH'
xray_agent_main() {
    [[ "$XRAY_AGENT_PROJECT_ROOT" == "$PWD" || "$XRAY_AGENT_PROJECT_ROOT" == "$(dirname "$0")" ]] || return 1
    [[ "$XRAY_AGENT_VERSION" == "$(cat "$XRAY_AGENT_PROJECT_ROOT/VERSION")" ]] || return 1
    case "$1" in
        ValidateUpgrade)
            [[ "$2" == /etc/xray-agent && "$XRAY_AGENT_PROJECT_ROOT" != "$2" ]] || return 1
            echo validate >>"$work/events"
            [[ ! -e "$2/lib/obsolete" || -f "$2/profiles/subscription/custom_rules.json" ]] || return 1
            [[ ! -e "$work/declined" ]] ;;
        RefreshXrayService)
            [[ "$XRAY_AGENT_PROJECT_ROOT" == /etc/xray-agent ]] || return 1
            echo refresh >>"$work/events"
            echo new-service >/etc/systemd/system/xray.service
            echo migrated >/etc/xray-agent/xray/conf/09_Hysteria2_inbounds.json
            echo new >/etc/xray-agent/state/hysteria2-hop.json
            [[ ! -e "$work/refresh-failure" ]] ;;
        *) return 1 ;;
    esac
}
SH
tar -czf package.tar.gz package
export XRAY_AGENT_BOOTSTRAP_ARCHIVE="$work/package.tar.gz" XRAY_AGENT_BOOTSTRAP_NO_EXEC=true
export XRAY_AGENT_PROJECT_ROOT="$work/unrelated" XRAY_AGENT_VERSION=outdated
target=/etc/xray-agent
mkdir -p "$target/lib"
echo legacy >"$target/lib/obsolete"
if bash bootstrap.sh; then echo 'Unsupported installation accepted' >&2; exit 1; fi
[[ "$(find "$target" -type f)" == "$target/lib/obsolete" ]]
mv "$target" unsupported
: >events
NO_JQ=true bash bootstrap.sh
[[ "$(<events)" == validate && -x "$target/install.sh" && ! -e jq-requested ]]
ln -s "$target/install.sh" bin/vasma
(
    unset XRAY_AGENT_VERSION
    source bin/vasma
    [[ "$XRAY_AGENT_PROJECT_ROOT" == "$target" ]]
    export HOME="$work"
    ln() { return 1; }
    chmod() { return 1; }
    echo 'stale xray-agent' >"$HOME/install.sh"
    xray_agent_shortcuts install
    cmp package/install.sh "$target/install.sh"
    grep -Fxq 'stale xray-agent' "$HOME/install.sh"
)
echo 'PASS shortcut loads installed package without copying a stale bootstrap'
mkdir -p "$target"/{profiles/nginx,xray/conf,tls}
echo old >"$target/VERSION"
touch "$target/lib/obsolete" "$target/templates/obsolete" "$target/profiles/obsolete"
echo private >"$target/tls/example.key"
echo account >"$target/xray/conf/accounts.json"
echo original >"$target/xray/conf/09_Hysteria2_inbounds.json"
echo old-service >/etc/systemd/system/xray.service
echo data >"$target/state/unrelated"
echo '{"version":1,"sites":[]}' >"$target/profiles/nginx/reverse_proxies.custom.json"
head_rule='{"id":7,"name":"custom","behavior":"domain","format":"mrs","url":"https://example.org/rules"}'
printf '{"rules":[%s]}\n' "$head_rule" >"$target/profiles/subscription/custom_rules.json"
cp -a "$target" expected
check_intact() {
    diff -r expected "$target"
    [[ "$(< /etc/systemd/system/xray.service)" == old-service ]]
}
(
    exec 7<"$target"
    flock -n 7
    if bash bootstrap.sh; then echo 'Updated layout during account change' >&2; exit 1; fi
    check_intact
)
touch declined
: >events
if bash bootstrap.sh; then echo 'Declined validation ignored' >&2; exit 1; fi
[[ "$(<events)" == validate ]]
check_intact
rm declined
for conflict in '{"rules":[]}' 'invalid'; do
    echo "$conflict" >"$target/state/custom_rules.json"
    if bash bootstrap.sh; then echo 'Conflicting state overwritten' >&2; exit 1; fi
    [[ "$(<"$target/state/custom_rules.json")" == "$conflict" ]]
    rm "$target/state/custom_rules.json"
    check_intact
done
if FAIL_SWITCH=true bash bootstrap.sh; then echo 'Interrupted upgrade reported success' >&2; exit 1; fi
[[ -f interrupted ]]
check_intact
source "$repo_root/install.sh"
xray_agent_download_url_to_file() { cp "$work/package.tar.gz" "$2"; }
totalProgress=1
touch refresh-failure
: >events
if updateXRayAgent 1 >output 2>&1; then echo 'Failed refresh reported success' >&2; exit 1; fi
! grep -q '更新完成' output || exit 1
[[ "$(<events)" == $'validate\nrefresh\nreload' ]]
check_intact
rm refresh-failure
printf '{ "rules": [%s] }\n' "$head_rule" >"$target/state/custom_rules.json"
cp "$target/state/custom_rules.json" saved
for attempt in 1 2; do
    : >events
    updateXRayAgent 1 >output
    grep -q '更新完成' output
    [[ "$(<events)" == $'validate\nrefresh' ]]
    for path in lib/obsolete templates/obsolete profiles/obsolete profiles/subscription/custom_rules.json profiles/nginx/reverse_proxies.custom.json; do
        [[ ! -e "$target/$path" ]]
    done
    cmp saved "$target/state/custom_rules.json"
    cmp expected/profiles/nginx/reverse_proxies.custom.json "$target/state/reverse_proxies.custom.json"
    for path in tls/example.key xray/conf/accounts.json state/unrelated; do
        cmp "expected/$path" "$target/$path"
    done
    cmp package/VERSION "$target/VERSION"
done
rm package/lib/runtime.sh
tar -czf package.tar.gz package
if bash bootstrap.sh; then echo 'Incomplete archive accepted' >&2; exit 1; fi
[[ -f "$target/lib/runtime.sh" ]]
echo 'Layout upgrade and rollback checks passed'
TEST
