#!/usr/bin/env bash

xray_agent_import_profile_state() {
    local source_root="$1" state_dir="$2" relative name source_file current_file
    for relative in nginx/reverse_proxies.custom.json subscription/custom_rules.json; do
        name="${relative##*/}"
        source_file="$source_root/profiles/$relative"
        [[ -e "$source_file" || -L "$source_file" ]] || continue
        current_file="$source_root/state/$name"
        if [[ ! -f "$source_file" || -L "$source_file" || -L "${source_file%/*}" ]]; then
            echo "用户配置路径无效：$source_file" >&2
            return 1
        fi
        if [[ -e "$current_file" || -L "$current_file" ]]; then
            if [[ ! -f "$current_file" || -L "$current_file" ]] ||
                ! jq -se 'length == 2 and .[0] == .[1]' "$source_file" "$current_file" >/dev/null; then
                echo "用户配置冲突，请先核对 $source_file 和 $current_file" >&2
                return 1
            fi
        else
            install -m 600 -- "$source_file" "$state_dir/$name" || return 1
        fi
    done
}
