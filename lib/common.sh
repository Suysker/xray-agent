#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

XRAY_AGENT_VERSION="${XRAY_AGENT_VERSION:-$(tr -d '\r\n' <"${XRAY_AGENT_PROJECT_ROOT}/VERSION" 2>/dev/null)}"
XRAY_AGENT_PROJECT_NAME="${XRAY_AGENT_PROJECT_NAME:-xray-agent}"
XRAY_AGENT_PROJECT_OWNER="${XRAY_AGENT_PROJECT_OWNER:-Suysker}"
XRAY_AGENT_PROJECT_REPO="${XRAY_AGENT_PROJECT_REPO:-https://github.com/Suysker/xray-agent}"
XRAY_AGENT_PROJECT_BRANCH="${XRAY_AGENT_PROJECT_BRANCH:-master}"
XRAY_AGENT_PROJECT_RAW_INSTALL_URL="${XRAY_AGENT_PROJECT_RAW_INSTALL_URL:-https://raw.githubusercontent.com/Suysker/xray-agent/${XRAY_AGENT_PROJECT_BRANCH}/install.sh}"
XRAY_AGENT_PROJECT_ARCHIVE_URL="${XRAY_AGENT_PROJECT_ARCHIVE_URL:-${XRAY_AGENT_PROJECT_REPO}/archive/refs/heads/${XRAY_AGENT_PROJECT_BRANCH}.tar.gz}"

xray_agent_color_code() {
    case "$1" in
        red) printf '31' ;;
        skyBlue) printf '36' ;;
        green) printf '32' ;;
        white) printf '37' ;;
        magenta) printf '35' ;;
        yellow) printf '33' ;;
        *) printf '0' ;;
    esac
}

xray_agent_println() {
    local color="$1"
    local message="${2:-}"
    printf '\033[%sm%s\033[0m\n' "$(xray_agent_color_code "${color}")" "${message}"
}

xray_agent_print_inline() {
    local color="$1"
    local message="${2:-}"
    printf '\033[%sm%s\033[0m' "$(xray_agent_color_code "${color}")" "${message}"
}

xray_agent_blank() {
    printf '\n'
}

echoContent() {
    xray_agent_println "$1" "${2:-}"
}

xray_agent_normalize_yes_no_prompt() {
    local prompt="$1"
    if [[ "${prompt}" =~ ^(.*)\[[Yy]/[Nn]\]:?$ ]]; then
        prompt="${BASH_REMATCH[1]}"
    fi
    printf '%s' "${prompt}"
}

xray_agent_prompt_yes_no() {
    local prompt="$1"
    local default_value="${2:-y}"
    local answer suffix
    prompt="$(xray_agent_normalize_yes_no_prompt "${prompt}")"
    default_value="$(printf '%s' "${default_value}" | tr '[:upper:]' '[:lower:]')"
    [[ "${default_value}" == "n" ]] || default_value="y"
    if [[ "${default_value}" == "y" ]]; then
        suffix="[Y/n]:"
    else
        suffix="[y/N]:"
    fi
    while true; do
        read -r -p "${prompt}${suffix}" answer
        answer="${answer:-${default_value}}"
        answer="$(printf '%s' "${answer}" | tr '[:upper:]' '[:lower:]')"
        case "${answer}" in
            y | yes) return 0 ;;
            n | no) return 1 ;;
            *) echoContent red " ---> 请输入 y 或 n" ;;
        esac
    done
}

xray_agent_confirm_action() {
    local prompt="$1"
    local default_value="${2:-y}"
    if xray_agent_prompt_yes_no "${prompt}" "${default_value}"; then
        return 0
    fi
    echoContent yellow " ---> 已取消"
    return 1
}

xray_agent_confirm_danger() {
    xray_agent_prompt_yes_no "$1" "n"
}

xray_agent_error() {
    echoContent red "$1" >&2
    exit 1
}

xray_agent_urlencode() {
    local value="$1"
    if command -v jq >/dev/null 2>&1; then
        jq -nr --arg value "${value}" '$value | @uri' | tr -d '\r'
        return 0
    fi
    value="${value//'%'/%25}"
    value="${value//' '/%20}"
    value="${value//\"/%22}"
    value="${value//'#'/%23}"
    value="${value//'&'/%26}"
    value="${value//'+'/%2B}"
    value="${value//','/%2C}"
    value="${value//'/'/%2F}"
    value="${value//':'/%3A}"
    value="${value//';'/%3B}"
    value="${value//'='/%3D}"
    value="${value//'?'/%3F}"
    value="${value//'@'/%40}"
    echo "${value}"
}

xray_agent_uri_authority_host() {
    local host="$1"
    if [[ "${host}" == *:* && "${host}" != \[*\] ]]; then
        printf '[%s]\n' "${host}"
        return 0
    fi
    printf '%s\n' "${host}"
}

xray_agent_json_write() {
    local target_path="$1"
    local json_content="$2"
    local temp_path="${target_path}.tmp"
    printf '%s\n' "${json_content}" | jq . >"${temp_path}" && mv "${temp_path}" "${target_path}"
}

xray_agent_json_update_file() {
    local target_path="$1"
    local jq_filter="$2"
    local temp_path="${target_path}.tmp"
    shift 2
    jq "$@" "${jq_filter}" "${target_path}" >"${temp_path}" && mv "${temp_path}" "${target_path}"
}

xray_agent_json_string() {
    jq -Rn --arg value "$1" '$value' | tr -d '\r'
}

xray_agent_render_template_stdout() {
    local template_content
    template_content="$(cat -- "$1")" || return 1
    eval "cat <<__XRAY_AGENT_TEMPLATE__
${template_content}
__XRAY_AGENT_TEMPLATE__"
}

xray_agent_render_template() {
    local content
    content="$(xray_agent_render_template_stdout "$1")" || return 1
    printf '%s\n' "$content" >"$2"
}

xray_agent_join_by() {
    local separator="$1"
    shift
    local first="$1"
    shift || true
    printf '%s' "${first}"
    for item in "$@"; do
        printf '%s%s' "${separator}" "${item}"
    done
}

xray_agent_validate_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 ))
}

xray_agent_validate_domain() {
    [[ "$1" =~ ^[A-Za-z0-9.-]+$ ]] && [[ "$1" == *.* ]]
}

XRAY_AGENT_UUID_PATTERN='^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$'

xray_agent_validate_uuid() {
    [[ "$1" =~ ${XRAY_AGENT_UUID_PATTERN} ]]
}

xray_agent_validate_path_segment() {
    [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]
}

xray_agent_reuse_result() {
    XRAY_AGENT_REUSE_STATUS="$1"
    XRAY_AGENT_REUSE_REASON="$2"
}

xray_agent_reuse_status() {
    printf '%s\n' "${XRAY_AGENT_REUSE_STATUS:-block}"
}

xray_agent_reuse_reason() {
    printf '%s\n' "${XRAY_AGENT_REUSE_REASON:-未完成检测}"
}

xray_agent_reuse_can_prompt() {
    local status="${1:-${XRAY_AGENT_REUSE_STATUS:-block}}"
    [[ "${status}" == "ok" || "${status}" == "warn" ]]
}

xray_agent_reuse_status_label() {
    case "$1" in
        ok) printf '可继续使用\n' ;;
        warn) printf '可继续使用，但有风险\n' ;;
        block) printf '不可继续使用\n' ;;
        *) printf '未知\n' ;;
    esac
}

xray_agent_print_reuse_check_result() {
    local label="$1"
    local value="$2"
    local status="${3:-${XRAY_AGENT_REUSE_STATUS:-block}}"
    local reason="${4:-${XRAY_AGENT_REUSE_REASON:-未完成检测}}"
    echoContent yellow " ---> 识别到上次${label}: ${value}"
    case "${status}" in
        ok) echoContent green " ---> ${label}检测结果: $(xray_agent_reuse_status_label "${status}")。原因: ${reason}" ;;
        warn) echoContent yellow " ---> ${label}检测结果: $(xray_agent_reuse_status_label "${status}")。原因: ${reason}" ;;
        *) echoContent red " ---> ${label}检测结果: $(xray_agent_reuse_status_label "${status}")。原因: ${reason}" ;;
    esac
}

xray_agent_mask_secret() {
    local value="$1"
    local length="${#value}"
    if ((length <= 8)); then
        printf '****\n'
    else
        printf '%s****%s\n' "${value:0:4}" "${value: -4}"
    fi
}

xray_agent_positive_integer() {
    [[ "$1" =~ ^[1-9][0-9]*$ && "$1" == "$(( $1 ))" ]]
}

xray_agent_require_account_recovery_clear() {
    local pending
    for pending in "$1"/.{accounts,settings}.*; do
        [[ -d "${pending}" ]] || continue
        echoContent red " ---> 请先核对上次入站变更的恢复目录：${pending}" >&2
        return 1
    done
    return 0
}

xray_agent_runtime_lock() {
    if [[ -z "${runtime_lock_fd:-}" ]]; then
        exec {runtime_lock_fd}<"${XRAY_AGENT_ETC_DIR}" || return 1
    fi
    flock -n "$1" "${runtime_lock_fd}" || {
        echoContent red " ---> 其他管理会话正在使用配置，请退出后重试" >&2
        return 1
    }
}
