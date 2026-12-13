#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
target_root="$(realpath -m -- "${1:-/etc/xray-agent}")"
entries=(lib templates profiles docs packaging README.md LICENSE VERSION install.sh)
unit=/etc/systemd/system/xray.service
hop_config="$target_root/xray/conf/09_Hysteria2_inbounds.json"
hop_state="$target_root/state/hysteria2-hop.json"

if [[ "$target_root" == / || "$target_root" == "$project_root" || -L "${1:-/etc/xray-agent}" ]]; then
    echo "安装目标无效：$target_root" >&2
    exit 1
fi
parent="$(dirname -- "$target_root")"
mkdir -p -- "$parent"
exec 9<"$parent"
flock -n 9 || { echo "已有安装或更新正在运行" >&2; exit 1; }
shopt -s nullglob dotglob
existing=("$target_root"/*)
if ((${#existing[@]})); then
    exec 8<"$target_root"
    flock -sn 8 || { echo "入站配置正在变更，请稍后更新" >&2; exit 1; }
    for required in install.sh VERSION lib/runtime.sh profiles/install templates/xray; do
        if [[ ! -e "$target_root/$required" ]]; then
            echo "旧安装结构无法安全升级，请备份后重装：缺少 $target_root/$required" >&2
            exit 1
        fi
    done
fi
for path in "${entries[@]}" state xray xray/conf; do
    if [[ -L "$target_root/$path" ]]; then
        echo "安装路径不能是符号链接：$target_root/$path" >&2
        exit 1
    fi
done

rollback() {
    local entry path failed=false
    if [[ "$refreshing" == true ]]; then
        for path in "$hop_config" "$hop_state" "$unit"; do
            if [[ -f "$snapshot$path" ]]; then
                cp -p -- "$snapshot$path" "$path" || failed=true
            else
                rm -f -- "$path" || failed=true
            fi
        done
        if [[ -f "$snapshot$unit" ]]; then
            systemctl daemon-reload || failed=true
        fi
    fi
    for entry in "${entries[@]}"; do
        if [[ ! -e "$candidate/$entry" ]]; then
            mv -T -- "$target_root/$entry" "$candidate/$entry" || failed=true
        fi
        if [[ -e "$previous/$entry" ]]; then
            mv -T -- "$previous/$entry" "$target_root/$entry" || failed=true
        fi
    done
    for path in "$imports"/*; do
        if [[ "$path" -ef "$target_root/state/${path##*/}" ]]; then
            rm -- "$target_root/state/${path##*/}" || failed=true
        fi
    done
    if [[ "$new_state" == true ]]; then
        rmdir -- "$target_root/state" || failed=true
    fi
    [[ "$failed" == false ]]
}

finish() {
    local status=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [[ "$switching" == true ]] && ! rollback; then
        echo "更新回滚未完成，原文件保留在 $stage" >&2
        exit 1
    fi
    rm -rf -- "$stage"
    exit "$status"
}

stage="$(mktemp -d "$parent/.xray-agent.XXXXXXXX")"
candidate="$stage/current"
previous="$stage/previous"
imports="$stage/imports"
snapshot="$stage/snapshot"
switching=false
refreshing=false
new_state=false
trap finish EXIT
trap 'exit 1' HUP INT TERM
mkdir -- "$candidate" "$previous" "$imports" "$snapshot"
for entry in "${entries[@]}"; do
    cp -R -- "$project_root/$entry" "$candidate/"
done
chmod 700 "$candidate/install.sh"
for script in "$candidate/install.sh" "$candidate"/{lib,packaging}/*.sh; do
    bash -n "$script"
done

unset XRAY_AGENT_PROJECT_ROOT XRAY_AGENT_VERSION XRAY_AGENT_SERVICE_FILE
source "$candidate/packaging/upgrade.sh"
xray_agent_import_profile_state "$target_root" "$imports"
bash "$candidate/install.sh" ValidateUpgrade "$target_root"

refresh=false
if [[ "$target_root" == /etc/xray-agent && ( -f "$unit" || -f "$hop_config" ) ]]; then
    refresh=true
    for path in "$hop_config" "$hop_state" "$unit"; do
        [[ -e "$path" || -L "$path" ]] || continue
        if [[ ! -f "$path" || -L "$path" ]]; then
            echo "无法安全备份：$path" >&2
            exit 1
        fi
        mkdir -p -- "$snapshot${path%/*}"
        cp -p -- "$path" "$snapshot$path"
    done
fi

mkdir -p -- "$target_root"
switching=true
if [[ ! -d "$target_root/state" ]]; then
    mkdir -m 700 -- "$target_root/state"
    new_state=true
fi
for path in "$imports"/*; do
    ln -T -- "$path" "$target_root/state/${path##*/}"
done
for entry in "${entries[@]}"; do
    if [[ -e "$target_root/$entry" ]]; then
        mv -T -- "$target_root/$entry" "$previous/$entry"
    fi
    mv -T -- "$candidate/$entry" "$target_root/$entry"
done
if [[ "$refresh" == true ]]; then
    refreshing=true
    if ! bash "$target_root/install.sh" RefreshXrayService; then
        echo "xray.service 刷新失败，正在还原脚本和原配置" >&2
        exit 1
    fi
fi
switching=false
