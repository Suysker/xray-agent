#!/usr/bin/env bash

export LANG=en_US.UTF-8

SCRIPT_DIR="$(realpath -e -- "${BASH_SOURCE[0]}")" || { return 1 2>/dev/null || exit 1; }
SCRIPT_DIR="${SCRIPT_DIR%/*}"
export XRAY_AGENT_PROJECT_ROOT="${SCRIPT_DIR}"

XRAY_AGENT_PROJECT_REPO="${XRAY_AGENT_PROJECT_REPO:-https://github.com/Suysker/xray-agent}"
XRAY_AGENT_BOOTSTRAP_BRANCH="${XRAY_AGENT_BOOTSTRAP_BRANCH:-master}"
XRAY_AGENT_BOOTSTRAP_TARGET_ROOT="${XRAY_AGENT_BOOTSTRAP_TARGET_ROOT:-/etc/xray-agent}"
XRAY_AGENT_BOOTSTRAP_ARCHIVE_URL="${XRAY_AGENT_BOOTSTRAP_ARCHIVE_URL:-${XRAY_AGENT_PROJECT_REPO}/archive/refs/heads/${XRAY_AGENT_BOOTSTRAP_BRANCH}.tar.gz}"

xray_agent_prepend_path_once() {
    local candidate="$1"
    [[ -d "${candidate}" ]] || return 0
    case ":${PATH}:" in
        *":${candidate}:"*) ;;
        *) export PATH="${candidate}:${PATH}" ;;
    esac
}

xray_agent_to_unix_path() {
    local raw_path="$1"
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -u "${raw_path}"
        return 0
    fi
    raw_path="${raw_path//\\//}"
    if [[ "${raw_path}" =~ ^([A-Za-z]):(/.*)?$ ]]; then
        printf '/mnt/%s%s\n' "$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')" "${BASH_REMATCH[2]}"
        return 0
    fi
    printf '%s\n' "${raw_path}"
}

xray_agent_ensure_jq_on_path() {
    command -v jq >/dev/null 2>&1 && return 0

    local local_app_data unix_local_app_data winget_links_dir candidate_dir
    local_app_data="${LOCALAPPDATA:-}"
    if [[ -z "${local_app_data}" && -n "${USERPROFILE:-}" ]]; then
        local_app_data="${USERPROFILE}\\AppData\\Local"
    fi

    if [[ -n "${local_app_data}" ]]; then
        unix_local_app_data="$(xray_agent_to_unix_path "${local_app_data}")"
        winget_links_dir="${unix_local_app_data}/Microsoft/WinGet/Links"
        xray_agent_prepend_path_once "${winget_links_dir}"

        for candidate_dir in "${unix_local_app_data}"/Microsoft/WinGet/Packages/jqlang.jq_*/; do
            xray_agent_prepend_path_once "${candidate_dir%/}"
        done
    fi

    for winget_links_dir in /mnt/c/Users/*/AppData/Local/Microsoft/WinGet/Links /c/Users/*/AppData/Local/Microsoft/WinGet/Links; do
        xray_agent_prepend_path_once "${winget_links_dir}"
    done

    for candidate_dir in /mnt/c/Users/*/AppData/Local/Microsoft/WinGet/Packages/jqlang.jq_*/ /c/Users/*/AppData/Local/Microsoft/WinGet/Packages/jqlang.jq_*/; do
        xray_agent_prepend_path_once "${candidate_dir%/}"
    done
}

XRAY_AGENT_MODULES=(
    common network network_policy runtime system tls core egress xray_hardening
    nginx_state nginx_preflight nginx_render nginx features apps external
    routing protocols accounts backup subscription installer configuration cli
)

xray_agent_runtime_layout_complete() {
    local required_path module
    for module in "${XRAY_AGENT_MODULES[@]}"; do
        [[ -f "$SCRIPT_DIR/lib/$module.sh" && -r "$SCRIPT_DIR/lib/$module.sh" ]] || return 1
    done
    for required_path in \
        "${SCRIPT_DIR}/VERSION" \
        "${SCRIPT_DIR}/lib/clash.jq" \
        "${SCRIPT_DIR}/profiles/install" \
        "${SCRIPT_DIR}/profiles/protocol" \
        "${SCRIPT_DIR}/profiles/subscription/rules.json" \
        "${SCRIPT_DIR}/templates/xray/base" \
        "${SCRIPT_DIR}/templates/xray/inbounds" \
        "${SCRIPT_DIR}/templates/nginx" \
        "${SCRIPT_DIR}/templates/systemd" \
        "${SCRIPT_DIR}/templates/share" \
        "${SCRIPT_DIR}/packaging"; do
        [[ -e "${required_path}" ]] || return 1
    done
}

xray_agent_download_bootstrap_archive() {
    local archive_path="$1" archive_source="$2"
    if [[ -f "$archive_source" ]]; then
        cp -- "$archive_source" "$archive_path"
    elif declare -F xray_agent_download_url_to_file >/dev/null; then
        xray_agent_download_url_to_file "$archive_source" "$archive_path" "xray-agent 更新包"
    elif command -v curl >/dev/null 2>&1; then
        curl -fsSL "$archive_source" -o "$archive_path"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$archive_path" "$archive_source"
    else
        echo "curl or wget is required to bootstrap xray-agent" >&2
        return 1
    fi
}

xray_agent_install_archive() (
    local target_root="$1" archive_source="$2" temp_dir archive_path
    local -a installers
    temp_dir="$(mktemp -d)" || return 1
    trap 'rm -rf -- "$temp_dir"' EXIT
    archive_path="$temp_dir/xray-agent.tar.gz"
    xray_agent_download_bootstrap_archive "$archive_path" "$archive_source" || return 1
    tar -m -xzf "$archive_path" -C "$temp_dir" || return 1
    shopt -s nullglob
    installers=("$temp_dir"/*/packaging/install-layout.sh)
    if [[ "${#installers[@]}" != 1 || ! -f "${installers[0]}" ]]; then
        echo "xray-agent 安装包目录结构错误" >&2
        return 1
    fi
    bash "${installers[0]}" "$target_root"
)

xray_agent_bootstrap_full_layout() {
    local target_root="$XRAY_AGENT_BOOTSTRAP_TARGET_ROOT"
    xray_agent_install_archive "$target_root" "${XRAY_AGENT_BOOTSTRAP_ARCHIVE:-$XRAY_AGENT_BOOTSTRAP_ARCHIVE_URL}" || return 1
    if [[ "${XRAY_AGENT_BOOTSTRAP_NO_EXEC:-false}" == true ]]; then
        exit 0
    fi
    exec bash "$target_root/install.sh" "$@"
}

if ! xray_agent_runtime_layout_complete; then
    if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
        echo "xray-agent runtime layout is incomplete; execute install.sh to bootstrap the full layout" >&2
        return 1
    fi
    if [[ "${1:-}" == ValidateUpgrade || "${1:-}" == RefreshXrayService ]]; then
        echo "xray-agent 安装包不完整，无法执行 $1" >&2
        exit 1
    fi
    xray_agent_bootstrap_full_layout "$@" || exit 1
fi

xray_agent_ensure_jq_on_path

for module_file in "${XRAY_AGENT_MODULES[@]}"; do
    if ! source "$SCRIPT_DIR/lib/$module_file.sh"; then
        echo "无法加载模块：$module_file" >&2
        if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 1; fi
        exit 1
    fi
done

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    xray_agent_main "$@"
fi
