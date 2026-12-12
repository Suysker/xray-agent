#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/install.sh"
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
XRAY_AGENT_ETC_DIR="${work}"
XRAY_AGENT_XRAY_CONF_DIR="${work}/conf"
initVar
mkdir -p "${configPath}"
printf '%s\n' '{"inbounds":[{"settings":{"clients":[{"id":"original"}]}}]}' >"$(xray_agent_xhttp_inbound_file)"
domain=demo.example.org
RealityServerNames=example.org,example.net
RealityPublicKey=testKey
RealityShortID='"abcd","0123"'
XRAY_AGENT_SUBSCRIPTION_REALITY_ADDRESS=2001:db8::1
Port=9443
RealityPort=8443
path='a.b-c'
XHTTPMode=packet-up
Hysteria2HopPorts=21000-21100,22000
Hysteria2HopInterval=26
XRAY_AGENT_SUBSCRIPTION_RULE_LINES='15|custom|example|domain|text|https://example.org/a?x=1&y=2|REJECT'
first='first"quoted\id'
second='第二位'
for layout in 1:08 2:78 3:078 1:089 2:789 3:0789; do
    coreInstallType="${layout%:*}"
    currentInstallProtocolType="${layout#*:}"
    for reuse443 in y n; do
        xray_agent_build_clash_subscription "${first}" "${second}" >"${work}/${currentInstallProtocolType}-${reuse443}.yaml"
    done
done
printf '%s\n' '{"inbounds":[{"settings":{"clients":[{"flow":"xtls-rprx-vision"}]}}]}' >"$(xray_agent_xhttp_inbound_file)"
RealityShortID=
VLESSEncryption='test.encryption'
xray_agent_build_clash_subscription "${second}" >"${work}/flow.yaml"
RealityPublicKey=
xray_agent_build_clash_subscription "${second}" >"${work}/skip.yaml"
currentInstallProtocolType=78
coreInstallType=2
if xray_agent_build_clash_subscription "${second}" >"${work}/empty" || [[ -s "${work}/empty" ]]; then
    echo 'Missing Reality key yielded a subscription without usable nodes' >&2
    exit 1
fi
python3 - "${work}" "${first}" "${second}" <<'PY'
import pathlib
import sys
import yaml

root, first, second = sys.argv[1:]
for file in sorted(pathlib.Path(root).glob("*.yaml")):
    config = yaml.safe_load(file.read_text())
    flags, _, shared = file.stem.partition("-")
    users = [first, second] if shared else [second]
    if not shared:
        flags = "089" if file.stem == "skip" else "0789"
    suffixes = [name for digit, name in [
        ("0", "VLESS-TCP-TLS"), ("7", "VLESS-TCP-Reality"),
        ("0", "VLESS-XHTTP-TLS"), ("7", "VLESS-XHTTP-Reality"), ("9", "Hysteria2")
    ] if digit in flags]
    names = [f"{user}-{suffix}" for user in users for suffix in suffixes]
    assert [node["name"] for node in config["proxies"]] == names, file
    select, auto = config["proxy-groups"]
    assert select["proxies"] == ["AUTO", "DIRECT", *names] and auto["proxies"] == names
    for node in config["proxies"]:
        if node["type"] == "hysteria2":
            assert node["ports"] == "21000-21100,22000" and node["hop-interval"] == 26
            assert node["password"] in users and node["port"] == 443
            continue
        reality = node["name"].endswith("Reality")
        assert node["uuid"] in users
        assert node["server"] == ("2001:db8::1" if reality else "demo.example.org")
        assert node["port"] == (443 if shared == "y" else 8443 if reality else 9443)
        if reality:
            assert node["reality-opts"]["public-key"] == "testKey"
            assert node["reality-opts"].get("short-id") == ("abcd" if shared else None)
        if node["network"] == "xhttp":
            assert node["xhttp-opts"] == {"path":"/a.b-c", "mode":"packet-up", "headers":{"Host":node["servername"]}}
            assert node.get("flow") == (None if shared else "xtls-rprx-vision")
            assert node["encryption"] == ("none" if shared else "test.encryption")
    assert config["rules"] == ["RULE-SET,example,REJECT", "MATCH,PROXY"]
    assert config["rule-providers"]["example"]["url"] == "https://example.org/a?x=1&y=2"
print("Clash subscription matrix passed")
PY
