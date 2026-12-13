#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

XRAY_AGENT_ACME_CURVE=P-384

xray_agent_cert_normalize_domain() {
    local raw_domain="$1"
    raw_domain="${raw_domain#http://}"
    raw_domain="${raw_domain#https://}"
    raw_domain="${raw_domain%%/*}"
    raw_domain="${raw_domain%%:*}"
    raw_domain="${raw_domain#.}"
    if [[ "${raw_domain}" == \*.* ]]; then
        raw_domain="${raw_domain#\*.}"
    fi
    printf '%s\n' "${raw_domain}"
}

xray_agent_cert_domain_valid() {
    [[ "${#1}" -le 253 && "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}

xray_agent_acme_record() {
    printf '%s/.acme.sh/%s_ecc/%s.conf\n' "$HOME" "$1" "$1"
}

xray_agent_cert_days_left() {
    local cert_file="$1"
    local end_date end_epoch now_epoch
    [[ -f "${cert_file}" ]] || return 1
    command -v openssl >/dev/null 2>&1 || return 1
    end_date="$(openssl x509 -in "${cert_file}" -noout -enddate 2>/dev/null | awk -F= '{print $2}')"
    [[ -n "${end_date}" ]] || return 1
    end_epoch="$(date -d "${end_date}" +%s 2>/dev/null || true)"
    [[ -n "${end_epoch}" ]] || return 1
    now_epoch="$(date +%s)"
    printf '%s\n' "$(((end_epoch - now_epoch) / 86400))"
}

xray_agent_cert_key_match_status() {
    local cert_file="$1"
    local key_file="$2"
    local cert_pub key_pub
    [[ -f "${cert_file}" && -f "${key_file}" ]] || {
        printf '缺失\n'
        return 0
    }
    command -v openssl >/dev/null 2>&1 || {
        printf '未检测(openssl缺失)\n'
        return 0
    }
    if cert_pub="$(openssl x509 -in "${cert_file}" -pubkey -noout 2>/dev/null)" &&
        key_pub="$(openssl pkey -in "${key_file}" -passin pass: -pubout 2>/dev/null)" &&
        [[ -n "${cert_pub}" && "${cert_pub}" == "${key_pub}" ]]; then
        printf '匹配\n'
    else
        printf '不匹配\n'
    fi
}

xray_agent_cert_inventory_domains() {
    local cert_file acme_dir
    {
        for cert_file in "${XRAY_AGENT_TLS_DIR}"/*.crt; do
            [[ -f "${cert_file}" ]] && basename "${cert_file}" .crt
        done
        for acme_dir in "$HOME/.acme.sh"/*_ecc; do
            [[ -d "${acme_dir}" ]] && basename "${acme_dir}" _ecc
        done
    } | sed '/^\*$/d;/^$/d' | sort -u
}

xray_agent_cert_public_keys() (
    set -o pipefail
    openssl crl2pkcs7 -nocrl -certfile "$1" |
        openssl pkcs7 -print_certs -text -noout |
        awk '
            /^ *Public Key Algorithm:/ { keys[++count] = $NF }
            /^ *NIST CURVE:/ { keys[count] = $NF }
            END {
                if (!count) exit 1
                for (idx=1; idx<=count; idx++) printf "%s%s", (idx>1 ? " → " : ""), keys[idx]
            }
        '
)

xray_agent_cert_inventory() {
    local cert_domain cert_file key_file days_left match_status acme_status keys has_cert=false
    echoContent skyBlue "-------------------------证书库存-----------------------------"
    while IFS= read -r cert_domain; do
        [[ -n "${cert_domain}" ]] || continue
        has_cert=true
        cert_file="${XRAY_AGENT_TLS_DIR}/${cert_domain}.crt"
        key_file="${XRAY_AGENT_TLS_DIR}/${cert_domain}.key"
        if days_left="$(xray_agent_cert_days_left "${cert_file}" 2>/dev/null)"; then
            :
        else
            days_left="未知"
        fi
        match_status="$(xray_agent_cert_key_match_status "${cert_file}" "${key_file}")"
        if xray_agent_acme_method "$cert_domain" >/dev/null; then
            acme_status=已托管
        elif [[ -e "$(xray_agent_acme_record "$cert_domain")" ]]; then
            acme_status=未托管
        else
            acme_status=缺失
        fi
        echoContent yellow "${cert_domain}: 到期剩余=${days_left}天 文件=$([[ -f "${cert_file}" && -f "${key_file}" ]] && printf '完整' || printf '缺失') 私钥=${match_status} acme记录=${acme_status}"
        if keys="$(xray_agent_cert_public_keys "$cert_file" 2>/dev/null)"; then
            echoContent yellow "  文件公钥（叶证书 → 中间 CA）：$keys"
            if [[ "$keys" == *P-256* ]]; then
                if [[ "$acme_status" == 已托管 ]]; then
                    echoContent yellow "  包含 P-256，请通过菜单 5 → 1 重新签发，确认签发链也已切换。"
                else
                    echoContent yellow "  包含 P-256，请联系原证书管理方重新签发。"
                fi
            fi
        fi
    done < <(xray_agent_cert_inventory_domains)
    if [[ "${has_cert}" != "true" ]]; then
        echoContent yellow "暂无证书文件或 acme 记录"
    fi
}

xray_agent_cert_primary_domain() {
    if [[ -n "${TLSDomain:-}" ]]; then
        printf '%s\n' "${TLSDomain}"
    elif [[ -n "${domain:-}" ]]; then
        printf '%s\n' "$(xray_agent_cert_normalize_domain "${domain}")"
    fi
}

xray_agent_cert_primary_status() {
    local cert_domain cert_file days_left match_status
    cert_domain="$(xray_agent_cert_primary_domain)"
    [[ -n "${cert_domain}" ]] || {
        printf '无证书域名\n'
        return 0
    }
    cert_file="${XRAY_AGENT_TLS_DIR}/${cert_domain}.crt"
    if [[ ! -f "${cert_file}" ]]; then
        printf '%s 缺失\n' "${cert_domain}"
        return 0
    fi
    if days_left="$(xray_agent_cert_days_left "${cert_file}" 2>/dev/null)"; then
        match_status="$(xray_agent_cert_key_match_status "${cert_file}" "${XRAY_AGENT_TLS_DIR}/${cert_domain}.key")"
        if [[ "${match_status}" != 匹配 ]] || ! openssl x509 -in "${cert_file}" -noout -checkend 0 >/dev/null 2>&1; then
            printf '%s 不可用(剩余%s天) 私钥%s\n' "${cert_domain}" "${days_left}" "${match_status}"
        elif (( days_left <= 14 )); then
            printf '%s 临期(%s天) 私钥%s\n' "${cert_domain}" "${days_left}" "${match_status}"
        else
            printf '%s 正常(%s天) 私钥%s\n' "${cert_domain}" "${days_left}" "${match_status}"
        fi
    else
        printf '%s 存在，到期未知\n' "${cert_domain}"
    fi
}

xray_agent_cert_resolved_records() {
    local record_type="$1"
    local cert_domain="$2"
    command -v dig >/dev/null 2>&1 || return 0
    dig +short "${record_type}" "${cert_domain}" 2>/dev/null | awk '/^[0-9a-fA-F:.]+$/ && !/\.$/' | sort -u
}

xray_agent_cert_records_match_public() {
    local records="$1"
    local csv="$2"
    local record
    while IFS= read -r record; do
        [[ -n "${record}" ]] || continue
        [[ ",${csv}," == *",${record},"* ]] || return 1
    done <<<"${records}"
    return 0
}

xray_agent_validate_reuse_domain() {
    local raw_domain="$1"
    local normalized_domain a_records aaaa_records port80_owner port443_owner
    local status="ok" reason="域名语法正确"
    XRAY_AGENT_REUSE_DOMAIN_NORMALIZED=

    normalized_domain="$(xray_agent_cert_normalize_domain "${raw_domain}")"
    XRAY_AGENT_REUSE_DOMAIN_NORMALIZED="${normalized_domain}"
    echoContent skyBlue "-------------------------旧域名检测-----------------------------"
    echoContent yellow "识别域名: ${raw_domain} -> ${normalized_domain:-空}"
    xray_agent_cert_inventory

    if ! xray_agent_cert_domain_valid "${normalized_domain}"; then
        xray_agent_reuse_result block "域名语法不合法"
        return 1
    fi

    xray_agent_detect_network_capabilities --refresh >/dev/null 2>&1 || true
    a_records="$(xray_agent_cert_resolved_records A "${normalized_domain}")"
    aaaa_records="$(xray_agent_cert_resolved_records AAAA "${normalized_domain}")"
    port80_owner="$(xray_agent_port_owner TCP 80)"
    port443_owner="$(xray_agent_port_owner TCP 443)"

    echoContent yellow "DNS A: ${a_records:-未解析到}"
    echoContent yellow "DNS AAAA: ${aaaa_records:-未解析到}"
    echoContent yellow "端口占用: TCP/80=${port80_owner} TCP/443=${port443_owner}"

    if [[ -z "${a_records}${aaaa_records}" ]]; then
        status="warn"
        reason="未检测到 A/AAAA 解析，证书申请可能失败"
    fi
    case "${port80_owner}" in
        空闲) ;;
        *)
            status="warn"
            reason="TCP/80 当前由 ${port80_owner} 占用，HTTP-01 可能不可用"
            ;;
    esac
    case "${port443_owner}" in
        空闲 | xray/* | Xray/*) ;;
        *)
            status="warn"
            reason="TCP/443 当前由 ${port443_owner} 占用，安装会受现有前置影响"
            ;;
    esac

    xray_agent_reuse_result "${status}" "${reason}"
    [[ "${status}" != "block" ]]
}

xray_agent_cert_preflight() {
    local input_domain="$1"
    local want_wildcard="${2:-false}"
    local normalized_domain a_records aaaa_records port80_owner port443_owner
    normalized_domain="$(xray_agent_cert_normalize_domain "${input_domain}")"
    if ! xray_agent_cert_domain_valid "${normalized_domain}"; then
        echoContent red " ---> 域名不合法: ${input_domain}"
        return 1
    fi

    domain="${normalized_domain}"
    TLSDomain="${normalized_domain}"

    xray_agent_detect_network_capabilities --refresh
    a_records="$(xray_agent_cert_resolved_records A "${normalized_domain}")"
    aaaa_records="$(xray_agent_cert_resolved_records AAAA "${normalized_domain}")"
    port80_owner="$(xray_agent_port_owner TCP 80)"
    port443_owner="$(xray_agent_port_owner TCP 443)"

    echoContent skyBlue "-------------------------申请前预检-----------------------------"
    echoContent yellow "申请域名: ${domain}  证书域名: ${TLSDomain}"
    echoContent yellow "网络栈: $(xray_agent_route_mode_label)"
    echoContent yellow "公网IPv4: ${publicIPv4CSV:-未检测到}"
    echoContent yellow "公网IPv6: ${publicIPv6CSV:-未检测到}"
    echoContent yellow "DNS A: ${a_records:-未解析到}"
    echoContent yellow "DNS AAAA: ${aaaa_records:-未解析到}"
    echoContent yellow "端口: TCP/80=${port80_owner} TCP/443=${port443_owner}"
    if [[ "${warpDefaultIPv4}" == "true" || "${warpDefaultIPv6}" == "true" ]]; then
        echoContent yellow "提示: 系统默认路由存在 WARP 接管，公网探测结果可能是 WARP 出口。"
    fi

    xray_agent_cert_recommend_method "${want_wildcard}" "${a_records}" "${aaaa_records}" "${port80_owner}"
}

xray_agent_cert_recommend_method() {
    local want_wildcard="$1"
    local a_records="$2"
    local aaaa_records="$3"
    local port80_owner="$4"
    certRecommendMethod="dns"
    certRecommendReason="DNS 解析或端口条件不适合 standalone"

    if [[ "${want_wildcard}" == "true" ]]; then
        certRecommendMethod="dns"
        certRecommendReason="通配证书必须使用 DNS-01"
    elif [[ "${routeIPv4}" != "true" && "${routeIPv6}" != "true" ]]; then
        certRecommendMethod="dns"
        certRecommendReason="当前没有可用默认路由，HTTP-01 不可靠"
    elif [[ -n "${a_records}${aaaa_records}" ]] &&
        xray_agent_cert_records_match_public "${a_records}" "${publicIPv4CSV}" &&
        xray_agent_cert_records_match_public "${aaaa_records}" "${publicIPv6CSV}"; then
        if [[ "${port80_owner}" == "空闲" ]]; then
            certRecommendMethod="http"
            certRecommendReason="解析匹配当前公网，TCP/80 空闲"
        else
            certRecommendMethod="dns"
            certRecommendReason="80 端口被 ${port80_owner} 占用，DNS-01 更稳"
        fi
    fi

    if [[ "${certRecommendMethod}" == "http" ]]; then
        echoContent green "推荐方式: HTTP-01 standalone。原因: ${certRecommendReason}"
    else
        echoContent yellow "推荐方式: DNS-01。原因: ${certRecommendReason}"
    fi
}

xray_agent_cert_explain_failure() {
    local log_file="${1:-${XRAY_AGENT_TLS_DIR}/acme.log}"
    if [[ ! -f "${log_file}" ]]; then
        echoContent yellow "暂无 acme 日志: ${log_file}"
        return 0
    fi
    echoContent skyBlue "-------------------------失败原因分析-----------------------------"
    if grep -qiE "validate email|Could not validate email" "${log_file}"; then
        echoContent red "邮箱错误: 请重新输入有效邮箱。"
    elif grep -qiE "rate limit|too many certificates|too many failed authorizations" "${log_file}"; then
        echoContent red "CA 限流: 等待限流窗口恢复，或切换 CA/减少重复申请。"
    elif grep -qiE "TXT value|No TXT record|dns manual" "${log_file}"; then
        echoContent yellow "TXT 未生效: 确认 _acme-challenge 记录和值一致，并等待 DNS 传播。"
    elif grep -qiE "Invalid status|unauthorized|Verify error|timeout|connection refused" "${log_file}"; then
        echoContent red "验证失败: 检查域名 A/AAAA 是否指向本机、公网 80 是否可达、防火墙和云安全组是否放行。"
    elif grep -qiE "eab|EAB|access_key|invalid api" "${log_file}"; then
        echoContent red "EAB/API 错误: 检查 ZeroSSL API Key 或 DNS 服务商 API 权限。"
    else
        echoContent yellow "未匹配到已知错误类型，最近日志如下:"
        tail -n 20 "${log_file}"
    fi
}

xray_agent_cert_select_apply_method() {
    local selected_method
    if [[ "${certRecommendMethod:-dns}" == "http" ]]; then
        xray_agent_prompt_yes_no "使用推荐的 HTTP-01 standalone？" "y" && {
            installSSLType=3
            return 0
        }
    else
        xray_agent_prompt_yes_no "使用推荐的 DNS-01？" "y" && {
            installSSLType=1
            return 0
        }
    fi

    echoContent yellow "1.HTTP-01 standalone"
    echoContent yellow "2.DNS-01 API"
    echoContent yellow "3.DNS-01 手动TXT"
    read -r -p "请选择申请方式:" selected_method || return 1
    case "${selected_method}" in
        1) installSSLType=3 ;;
        3) installSSLType=2 ;;
        2) installSSLType=1 ;;
        *) return 1 ;;
    esac
}

xray_agent_acme_setting() {
    awk -v key="$2=" -v quote="'" '
        index($0,key)==1 {
            if (seen++) exit 1
            value=substr($0,length(key)+1)
            if (substr(value,1,1)==quote && substr(value,length(value))==quote)
                value=substr(value,2,length(value)-2)
            print value
        }
    ' "$1"
}

xray_agent_acme_provider() {
    local api
    api="$(xray_agent_acme_setting "$1" Le_API)" || return 1
    case "$api" in
        https://acme-v02.api.letsencrypt.org/directory) echo letsencrypt ;;
        https://acme.zerossl.com/v2/DV90) echo zerossl ;;
        *) return 1 ;;
    esac
}

xray_agent_cert_apply() {
    local domain TLSDomain installSSLType= sslType= saved_method= method provider record
    local input_domain="$1"
    local want_wildcard="${2:-false}"
    xray_agent_cert_preflight "${input_domain}" "${want_wildcard}" || return 1
    record="$(xray_agent_acme_record "$TLSDomain")"
    if method="$(xray_agent_acme_method "$TLSDomain")" &&
        provider="$(xray_agent_acme_provider "$record")" &&
        xray_agent_prompt_yes_no "沿用 $provider 和原验证方式 ${method/#no/HTTP-01} 重新签发 $XRAY_AGENT_ACME_CURVE？" y; then
        sslType="$provider"
        saved_method="$method"
        case "$method" in
            no) installSSLType=3 ;;
            dns) installSSLType=2 ;;
            *) installSSLType=1 ;;
        esac
    else
        xray_agent_cert_select_apply_method || return 1
    fi
    echoContent yellow "即将申请/安装证书: ${TLSDomain}，方式: $([[ "${installSSLType}" == "3" ]] && printf 'HTTP-01' || printf 'DNS-01')"
    if ! xray_agent_prompt_yes_no "确认继续？" "y"; then
        echoContent yellow " ---> 已取消"
        return 0
    fi
    installTLS 1 apply "$saved_method" || return 1
    installCronTLS 1
}

switchSSLType() {
    local selectSSLType
    if [[ -z "${sslType}" ]]; then
        xray_agent_blank
        echoContent red "=============================================================="
        echoContent yellow "1. Let's Encrypt [默认]"
        echoContent yellow "2. ZeroSSL"
        echoContent red "=============================================================="
        read -r -p "请选择[回车]使用默认:" selectSSLType || return 1
        case ${selectSSLType} in
            ""|1) sslType=letsencrypt ;;
            2) sslType=zerossl ;;
            *) echoContent red " ---> 无效的证书机构选项"; return 1 ;;
        esac
    fi
}

acmeInstallSSL() (
    local dnsType selectDNS sslEmail token result kid hmac log offset value answers record alt
    local -a names=(-d "${TLSDomain}") options=(-k "ec-${XRAY_AGENT_ACME_CURVE#P-}" --server "${sslType}")
    local -a manual=(--yes-I-know-dns-manual-mode-enough-go-ahead-please)
    record="$(xray_agent_acme_record "$TLSDomain")"
    if [[ -f "$record" ]]; then
        alt="$(xray_agent_acme_setting "$record" Le_Alt)" || return 1
        if [[ -n "$alt" && "$alt" != no ]] && [[ "$want_wildcard" != true || "$alt" != "*.$TLSDomain" ]]; then
            echoContent red " ---> 原记录包含其他域名，不能缩减域名范围。请保留通配域名或由原管理方处理。" >&2
            return 1
        fi
        options+=(--force)
    fi
    if [[ "${sslType}" != letsencrypt && -z "${saved_method:-}" ]] && ! grep -q '^ACCOUNT_EMAIL=' "${HOME}/.acme.sh/account.conf" 2>/dev/null; then
        read -r -p "请输入邮箱地址:" sslEmail || return 1
        [[ "${sslEmail}" == ?*@?* ]] || return 1
        options+=(--accountemail "${sslEmail}")
    fi
    if [[ "${want_wildcard}" == true ]]; then
        [[ "${installSSLType}" != 3 ]] || { echoContent red " ---> 通配证书必须使用 DNS-01"; return 1; }
        names+=(-d "*.${TLSDomain}")
    fi
    case "${installSSLType}" in
        1)
            if [[ "${saved_method:-}" == dns_* ]]; then
                dnsType="$saved_method"
            else
                echoContent yellow "1.Cloudflare [默认]  2.DNSPod  3.Aliyun  4.其他"
                read -r -p "请选择DNS服务商 [默认: 1]：" selectDNS || return 1
                case "${selectDNS:-1}" in
                    1)
                        read -rs -p "请输入Cloudflare API Token:" CF_Token || return 1
                        export CF_Token
                        dnsType=dns_cf ;;
                    2)
                        read -rs -p "请输入DNSPod API Key:" DP_Key || return 1
                        read -r -p "请输入DNSPod API ID:" DP_Id || return 1
                        export DP_Key DP_Id
                        dnsType=dns_dp ;;
                    3)
                        read -rs -p "请输入Aliyun API Key:" Ali_Key || return 1
                        read -rs -p "请输入Aliyun Secret:" Ali_Secret || return 1
                        export Ali_Key Ali_Secret
                        dnsType=dns_ali ;;
                    4)
                        read -r -p "请输入DNS服务商:" dnsType || return 1
                        [[ "${dnsType}" =~ ^dns_[A-Za-z0-9_]+$ ]] || return 1 ;;
                    *) return 1 ;;
                esac
            fi
            if [[ "${sslType}" == zerossl && -z "${saved_method:-}" ]]; then
                read -rs -p "请输入ZeroSSL后台控制面板拿到的API Key:" token || return 1
                result="$(curl -fsS -X POST "https://api.zerossl.com/acme/eab-credentials?access_key=${token}")" || return 1
                kid="$(jq -er .eab_kid <<<"${result}")" || return 1
                hmac="$(jq -er .eab_hmac_key <<<"${result}")" || return 1
                xray_agent_acme_run --register-account --server zerossl --eab-kid "${kid}" --eab-hmac-key "${hmac}" || return 1
            fi
            xray_agent_acme_run --issue "${names[@]}" --dns "${dnsType}" "${options[@]}" ;;
        2)
            log="${XRAY_AGENT_TLS_DIR}/acme.log"
            touch "${log}" || return 1
            offset="$(stat -c %s "${log}")" || return 1
            if xray_agent_acme_run --issue "${names[@]}" --dns "${manual[@]}" "${options[@]}"; then
                return 0
            fi
            value="$(tail -c "+$((offset + 1))" "${log}" | awk -F "'" '/TXT value/ {print $2}')"
            [[ -n "${value}" ]] || return 1
            echoContent green "_acme-challenge.${TLSDomain} 需要添加以下 TXT 记录："
            printf '%s\n' "${value}"
            xray_agent_prompt_yes_no "是否添加完成？" y || return 1
            answers="$(dig +short TXT "_acme-challenge.${TLSDomain}")" || return 1
            while IFS= read -r token; do
                grep -Fxq "\"${token}\"" <<<"${answers}" || return 1
            done <<<"${value}"
            xray_agent_acme_run --renew -d "${TLSDomain}" "${manual[@]}" --ecc --server "${sslType}" --force ;;
        3)
            xray_agent_acme_http --issue "${names[@]}" --standalone "${options[@]}" ;;
        *) return 1 ;;
    esac
)

initTLSNginxConfig() {
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : 初始化Nginx申请证书配置"
    local previous_domain input_domain normalized_domain
    previous_domain="${domain:-}"
    domain=

    if [[ -n "${previous_domain}" ]]; then
        xray_agent_validate_reuse_domain "${previous_domain}" || true
        normalized_domain="${XRAY_AGENT_REUSE_DOMAIN_NORMALIZED:-${previous_domain}}"
        xray_agent_print_reuse_check_result "TLS域名" "${normalized_domain}" "$(xray_agent_reuse_status)" "$(xray_agent_reuse_reason)"
        if xray_agent_reuse_can_prompt && xray_agent_prompt_yes_no "是否继续使用该域名？" "y"; then
            domain="${normalized_domain}"
            xray_agent_blank
            echoContent yellow " ---> 使用上次TLS域名: ${domain}"
        else
            echoContent yellow " ---> 下一步: 重新输入 TLS 域名"
        fi
    fi

    while [[ -z "${domain}" ]]; do
        echoContent yellow "请输入要配置的域名 例: www.xray-agent.com --->"
        read -r -p "域名:" input_domain || return 1
        normalized_domain="$(xray_agent_cert_normalize_domain "${input_domain}")"
        if [[ -z "${normalized_domain}" ]]; then
            echoContent red "域名不可为空"
        elif ! xray_agent_cert_domain_valid "${normalized_domain}"; then
            echoContent red " ---> 域名不合法，请重新输入"
        else
            domain="${normalized_domain}"
            echoContent yellow " ---> TLS域名: ${domain}"
        fi
    done
}

xray_agent_validate_reuse_path() {
    local candidate="$1"
    if [[ -z "${candidate}" ]]; then
        xray_agent_reuse_result block "path 为空"
        return 1
    fi
    if [[ "${candidate}" == "/" || "${candidate}" == *"/"* ]]; then
        xray_agent_reuse_result block "path 只需要路径段，不允许包含斜杠"
        return 1
    fi
    if [[ "${candidate}" =~ [[:space:]] ]]; then
        xray_agent_reuse_result block "path 包含空白字符"
        return 1
    fi
    if ! xray_agent_validate_path_segment "${candidate}"; then
        xray_agent_reuse_result block "path 只能包含字母、数字、点、下划线和横线"
        return 1
    fi
    xray_agent_reuse_result ok "path 格式可用"
}

xray_agent_random_path_segment() {
    local chars="abcdefghijklmnopqrtuxyz"
    local generated=""
    for _i in {1..4}; do
        generated+="${chars:RANDOM%${#chars}:1}"
    done
    printf '%s\n' "${generated}"
}

randomPathFunction() {
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : 生成随机路径"
    local previous_path input_path
    previous_path="${path:-}"
    path=

    if [[ -n "${previous_path}" ]]; then
        xray_agent_validate_reuse_path "${previous_path}" || true
        xray_agent_print_reuse_check_result "path路径" "${previous_path}" "$(xray_agent_reuse_status)" "$(xray_agent_reuse_reason)"
        if xray_agent_reuse_can_prompt && xray_agent_prompt_yes_no "是否继续使用该path路径？" "y"; then
            path="${previous_path}"
        else
            echoContent yellow " ---> 下一步: 重新输入或随机生成 path"
        fi
    fi

    while [[ -z "${path}" ]]; do
        echoContent yellow "请输入自定义路径[例: alone]，不需要斜杠，[回车]随机路径"
        read -r -p '路径:' input_path
        if [[ -z "${input_path}" ]]; then
            path="$(xray_agent_random_path_segment)"
        elif xray_agent_validate_reuse_path "${input_path}"; then
            path="${input_path}"
        else
            xray_agent_print_reuse_check_result "path路径" "${input_path}" "$(xray_agent_reuse_status)" "$(xray_agent_reuse_reason)"
            echoContent yellow " ---> 下一步: 重新输入 path，或回车让脚本随机生成"
            path=
        fi
    done
    echoContent yellow " ---> path路径: ${path}"
}

xray_agent_cert_pair_valid() {
    local cert="$1.crt" key="$1.key" host="$2"
    [[ -s "${cert}" && -s "${key}" && ! -L "${cert}" && ! -L "${key}" ]] || return 1
    [[ "$(xray_agent_cert_key_match_status "${cert}" "${key}")" == 匹配 ]] || return 1
    local record
    record="$(xray_agent_acme_record "${1##*/}")"
    if [[ "${3:-}" == acme || -e "$record" || -L "$record" ]]; then
        if [[ "${3:-}" != acme ]]; then
            xray_agent_acme_method "${1##*/}" >/dev/null || return 1
        fi
        xray_agent_cert_trusted "${cert}" "${host}"
        return $?
    fi
    openssl verify -purpose sslserver -verify_hostname "${host}" -trusted "${cert}" -partial_chain "${cert}" >/dev/null 2>&1
}

xray_agent_cert_trusted() {
    openssl verify -purpose sslserver -verify_hostname "$2" -untrusted "$1" "$1" >/dev/null 2>&1
}

xray_agent_cert_in_use() {
    local file
    for file in "${configPath}"*.json; do
        [[ -f "${file}" ]] || continue
        jq -e --arg path "$1" 'all(.inbounds[]?.streamSettings.tlsSettings.certificates[]?;
            .certificateFile != ($path+".crt") and .keyFile != ($path+".key"))' "${file}" >/dev/null || return 0
    done
    return 1
}

xray_agent_cert_publish() (
    local candidate="$1" live="${XRAY_AGENT_TLS_DIR}/${TLSDomain}" host="$2"
    local stage suffix primary keys alt state=inactive switched=false restarting=false failed=false
    if ! xray_agent_cert_pair_valid "${candidate}" "${host}" acme; then
        echoContent red " ---> 候选证书无效，请检查有效期、域名、完整证书链和私钥: ${host}" >&2
        return 1
    fi
    keys="$(xray_agent_cert_public_keys "$candidate.crt")" || return 1
    if [[ "${keys%% *}" != "$XRAY_AGENT_ACME_CURVE" || "$keys" == *P-256* ]]; then
        echoContent red " ---> 候选公钥链：$keys。需要 $XRAY_AGENT_ACME_CURVE 叶证书且链中不能含 P-256，请通过菜单 5 → 1 重新签发。" >&2
        return 1
    fi
    alt="$(xray_agent_acme_setting "$(xray_agent_acme_record "$TLSDomain")" Le_Alt)" || return 1
    if [[ "${want_wildcard:-}" == true || "$alt" == "*.$TLSDomain" ]] &&
        ! xray_agent_cert_trusted "$candidate.crt" "*.$TLSDomain"; then
        echoContent red " ---> 新证书未覆盖通配域名: *.$TLSDomain" >&2
        return 1
    fi
    if xray_agent_cert_in_use "${live}"; then
        if [[ "$(xray_agent_tls_domain_from_inbound "$(xray_agent_tls_inbound_file)")" == "${TLSDomain}" ]]; then
            primary="$(xray_agent_nginx_server_name)" || return 1
            if [[ -n "${primary}" && "${primary}" != "${host}" ]] && ! xray_agent_cert_trusted "${candidate}.crt" "${primary}"; then
                echoContent red " ---> 新证书未覆盖正在使用的域名: ${primary}" >&2
                return 1
            fi
        fi
        state="$(systemctl show -p ActiveState --value xray.service)" || return 1
        [[ "${state}" =~ ^(active|inactive|failed)$ ]] || return 1
    fi
    umask 077
    stage="$(mktemp -d "${XRAY_AGENT_TLS_DIR}/.rotate.XXXXXX")" || return 1
    printf '%s\n' "${TLSDomain}" >"${stage}/domain" || return 1
    trap 'exit 1' HUP INT TERM
    trap '
        trap "" HUP INT TERM
        if [[ "${switched}" == true ]]; then
            for suffix in crt key; do
                if [[ -e "${stage}/old.${suffix}" ]]; then
                    mv -fT -- "${stage}/old.${suffix}" "${live}.${suffix}" || failed=true
                else
                    rm -f -- "${live}.${suffix}" || failed=true
                fi
            done
            if [[ "${failed}" == false && "${restarting}" == true ]]; then
                xray_agent_restore_service_state active || failed=true
            fi
            if [[ "${failed}" == true ]]; then
                echoContent red " ---> 证书恢复不完整，请检查服务和 ${stage}" >&2
                exit 1
            fi
            echoContent red " ---> 未提交证书变更，已恢复原文件" >&2
        fi
        rm -rf -- "${stage}"
    ' EXIT
    for suffix in crt key; do
        [[ ! -L "${live}.${suffix}" ]] || return 1
        if [[ -e "${live}.${suffix}" ]]; then
            [[ -f "${live}.${suffix}" ]] && cp -p -- "${live}.${suffix}" "${stage}/old.${suffix}" || return 1
        fi
        install -m 600 -- "${candidate}.${suffix}" "${stage}/new.${suffix}" || return 1
    done
    switched=true
    for suffix in crt key; do
        mv -fT -- "${stage}/new.${suffix}" "${live}.${suffix}" || return 1
    done
    if [[ "${state}" == active ]]; then
        xray_agent_xray_config_test || return 1
        restarting=true
        xray_agent_restart_xray_verified || return 1
    fi
    trap - EXIT
    rm -rf -- "${stage}" || echoContent yellow " ---> 请检查残留证书目录 ${stage}" >&2
    echoContent green " ---> 已安装 ${TLSDomain} 证书，使用旧指纹的客户端需刷新订阅"
)

xray_agent_http_nginx_master() {
    local listeners
    [[ -z "$(xray_agent_nginx_external_managers)" ]] || return 1
    listeners="$(ss -H -lntp 'sport = :80')" || return 1
    xray_agent_nginx_listener_master "$listeners"
}

xray_agent_acme_pause_nginx() (
    local master="$1"
    shift
    xray_agent_confirm_danger "这会中断 nginx.service 下所有网站（含 HTTPS），恢复时将加载磁盘配置。确认临时停站？" || return 1
    if ! nginx -t || [[ "$(xray_agent_http_nginx_master)" != "$master" ]]; then
        echoContent red " ---> 配置检查失败或监听归属已变化，未停止网站。" >&2
        return 1
    fi
    trap 'exit 1' HUP INT TERM
    trap '
        trap "" HUP INT TERM
        if ! systemctl start nginx.service || ! xray_agent_http_nginx_master >/dev/null; then
            echoContent red " ---> 无法确认 nginx.service 恢复监听 TCP/80，请立即检查服务和网站！" >&2
            exit 1
        fi
    ' EXIT
    systemctl stop nginx.service || return 1
    if [[ "$(xray_agent_port_owner TCP 80)" != 空闲 ]]; then
        echoContent red " ---> 停站后仍无法确认 80 空闲，取消验证。" >&2
        return 1
    fi
    xray_agent_acme_standalone "$@"
)

xray_agent_acme_standalone() {
    if [[ "$1" == --issue ]]; then allowPort 80 || return 1; fi
    xray_agent_acme_run "$@"
}

xray_agent_acme_run() (
    umask 077
    "${HOME}/.acme.sh/acme.sh" "$@" >>"${XRAY_AGENT_TLS_DIR}/acme.log" 2>&1
)

xray_agent_acme_http() (
    local owner choice master
    while true; do
        owner="$(xray_agent_port_owner TCP 80)" || return 1
        if [[ "$owner" == 空闲 ]]; then
            xray_agent_acme_standalone "$@"
            return
        fi
        echoContent yellow " ---> ${TLSDomain} 的 HTTP-01 需要 TCP/80，当前：$owner。" >&2
        if [[ "${renewal_mode:-}" == unattended ]]; then
            echoContent red " ---> 无人值守续签不停止网站，请在菜单 5 处理。" >&2
            return 1
        fi
        echoContent yellow "1.自行释放 80 后复检"
        if master="$(xray_agent_http_nginx_master)"; then
            echoContent yellow "2.临时停止 nginx.service 验证，结束后恢复"
        fi
        echoContent yellow "3.改用 DNS-01 API 重新签发（消耗 CA 配额）   0.取消（默认）"
        read -r -p "请选择:" choice || return 1
        case "$choice" in
            1) continue ;;
            2)
                [[ -n "$master" ]] || return 1
                xray_agent_acme_pause_nginx "$master" "$@"
                return ;;
            3)
                local installSSLType=1 want_wildcard=false sslType="${sslType:-}" saved_method=
                switchSSLType || return 1
                acmeInstallSSL || return 1
                return 0 ;;
            *) return 1 ;;
        esac
    done
)

xray_agent_acme_export() {
    xray_agent_acme_run --install-cert -d "${TLSDomain}" --ecc \
        --fullchain-file "$1.crt" --key-file "$1.key"
}

xray_agent_acme_method() {
    local name="$1" record
    record="$(xray_agent_acme_record "$name")"
    local live="${XRAY_AGENT_TLS_DIR}/${name}" candidate="${XRAY_AGENT_TLS_DIR}/.acme-${name}/candidate"
    [[ -f "$record" && ! -L "$record" && ! -L "${record%/*}" ]] || return 1
    awk -v live="${live}" -v candidate="${candidate}" -v quote="'" '
        /^Le_Webroot=/ {
            method = $0
            sub(/^Le_Webroot=/, "", method)
            if (substr(method,1,1) == quote && substr(method,length(method)) == quote)
                method = substr(method,2,length(method)-2)
            if (seen++) exit 1
            count = split(method, methods, ",")
            if (!count || methods[1] !~ /^(no|dns(_[a-zA-Z0-9_]+)?)$/) exit 1
            for (idx=2; idx<=count; idx++) if (methods[idx] != methods[1]) exit 1
        }
        /^Le_(Real.*Path|ReloadCmd|.*Hook)=/ {
            key = $0; sub(/=.*/, "", key)
            value = substr($0,length(key)+2)
            if (value == quote quote || value == "") next
            if (key == "Le_RealKeyPath") ext = ".key"
            else if (key == "Le_RealFullChainPath") ext = ".crt"
            else exit 1
            if (value == quote live ext quote) path = live
            else if (value == quote candidate ext quote) path = candidate
            else exit 1
            if (paths[ext] != "") exit 1
            paths[ext] = path
        }
        END {
            if (!seen || !paths[".key"] || paths[".key"] != paths[".crt"]) exit 1
            print methods[1]
        }
    ' "${record}"
}

xray_agent_cert_obtain() (
    local action="$1" host="$2" renew_command=xray_agent_acme_run
    local record method=
    record="$(xray_agent_acme_record "$TLSDomain")"
    local output="${XRAY_AGENT_TLS_DIR}/.acme-${TLSDomain}" live="${XRAY_AGENT_TLS_DIR}/${TLSDomain}"
    local candidate="${output}/candidate" status=0
    local -a force=()
    umask 077
    [[ -x "${HOME}/.acme.sh/acme.sh" && ! -L "${output}" ]] || return 1
    if [[ -e "${record}" || -L "${record}" ]] && ! method="$(xray_agent_acme_method "$TLSDomain")"; then
        echoContent red " ---> ACME 记录无法确认归属、验证方式不支持或含外部钩子，拒绝覆盖: ${record}" >&2
        return 1
    fi
    mkdir -p -m 700 -- "${output}" || return 1
    [[ ! -L "${candidate}.crt" && ! -L "${candidate}.key" ]] || return 1
    rm -f -- "${candidate}.crt" "${candidate}.key" || return 1
    trap 'rm -f -- "${candidate}.crt" "${candidate}.key"' EXIT
    if [[ "${action}" == issue ]]; then
        if [[ "$installSSLType" == 2 && -f "$record" ]]; then
            xray_agent_acme_export "$candidate" || return 1
        fi
        acmeInstallSSL || return 1
    else
        [[ -f "${record}" ]] || return 1
        if ! xray_agent_acme_provider "$record" >/dev/null; then
            echoContent red " ---> 原签发机构不受支持，请用菜单 5 → 1 选择签发机构重新签发。" >&2
            return 1
        fi
        xray_agent_acme_export "${candidate}" || return 1
        if [[ "${action}" == renew ]] &&
            openssl x509 -in "${candidate}.crt" -noout -checkend 1209600 >/dev/null 2>&1; then
            xray_agent_cert_publish "${candidate}" "${host}"
            return $?
        fi
        if [[ "$method" == dns ]]; then
            echoContent red " ---> ${TLSDomain} 使用手动 TXT，请用菜单 5 重新签发，无法无人值守续签" >&2
            return 1
        fi
        if [[ "$method" == no ]]; then renew_command=xray_agent_acme_http; fi
        [[ "${action}" != force ]] || force=(--force)
        "$renew_command" --renew -d "${TLSDomain}" --ecc "${force[@]}" || status=$?
        if [[ "${status}" == 2 && "${action}" == renew ]] &&
            xray_agent_cert_pair_valid "${live}" "${host}"; then
            echoContent yellow " ---> ${TLSDomain} 仍在有效期内，acme.sh 本次跳过续签"
            return 0
        fi
        [[ "${status}" == 0 ]] || return 1
    fi
    xray_agent_acme_export "${candidate}" || return 1
    xray_agent_cert_publish "${candidate}" "${host}"
)

installTLS() {
    local host="${domain}" name candidate saved_method="${3:-}"
    local -a names=("${host}" "${TLSDomain:-}")
    if [[ "${2:-}" != hysteria2 ]]; then
        names+=("${host#*.}")
    fi
    local installSSLType="${installSSLType:-}" sslType="${sslType:-}"
    local want_wildcard="${want_wildcard:-false}"
    xray_agent_cert_domain_valid "${host}" || return 1
    mkdir -p -- "${XRAY_AGENT_TLS_DIR}" || return 1
    if [[ "${2:-}" != apply ]]; then
        for name in "${names[@]}"; do
            xray_agent_cert_domain_valid "${name}" || continue
            candidate="${XRAY_AGENT_TLS_DIR}/${name}"
            if xray_agent_cert_pair_valid "${candidate}" "${host}"; then
                TLSDomain="${name}"
                updateTLSCertificate "${name}" renew "${host}"
                return $?
            fi
        done
        TLSDomain="${host}"
        if [[ -f "$(xray_agent_acme_record "$host")" ]]; then
            xray_agent_cert_obtain renew "${host}"
            return $?
        fi
        if [[ -e "${XRAY_AGENT_TLS_DIR}/${host}.crt" || -e "${XRAY_AGENT_TLS_DIR}/${host}.key" ]]; then
            echoContent red " ---> 本地证书无效，请用菜单 5 重新申请或修复 ${host}" >&2
            return 1
        fi
        if [[ -z "${installSSLType}" ]]; then
            xray_agent_cert_preflight "${host}" false || return 1
            xray_agent_cert_select_apply_method || return 1
        fi
    fi
    xray_agent_ensure_acme_tools || return 1
    switchSSLType || return 1
    if ! xray_agent_cert_obtain issue "${host}"; then
        echoContent red " ---> 签发或安装失败，请检查 ${XRAY_AGENT_TLS_DIR}/acme.log" >&2
        return 1
    fi
}

updateTLSCertificate() {
    local TLSDomain="$1" action="${2:-renew}" host="${3:-$1}"
    local live="${XRAY_AGENT_TLS_DIR}/${TLSDomain}"
    xray_agent_cert_domain_valid "${TLSDomain}" || return 1
    if [[ "${action}" == renew ]] && xray_agent_cert_pair_valid "${live}" "${host}" &&
        openssl x509 -in "${live}.crt" -noout -checkend 1209600 >/dev/null 2>&1; then
        return 0
    fi
    if [[ ! -f "$(xray_agent_acme_record "$TLSDomain")" ]]; then
        echoContent yellow " ---> ${TLSDomain} 没有 ACME 记录，请手动维护证书" >&2
        xray_agent_cert_pair_valid "${live}" "${host}"
        return $?
    fi
    if ! xray_agent_cert_obtain "${action}" "${host}"; then
        echoContent red " ---> ${TLSDomain} 续签失败，请检查 ${XRAY_AGENT_TLS_DIR}/acme.log" >&2
        return 1
    fi
}

xray_agent_cert_recovery_clear() {
    local pending
    for pending in "${XRAY_AGENT_TLS_DIR}"/.rotate.*; do
        [[ -d "${pending}" ]] || continue
        echoContent red " ---> 请先核对未完成的证书切换及旧文件：${pending}" >&2
        return 1
    done
}

renewalTLS() (
    local file name host failed=false renewal_mode="${3:-interactive}"
    local -A names=()
    xray_agent_runtime_lock -x || return 1
    xray_agent_cert_recovery_clear || return 1
    for file in "${XRAY_AGENT_TLS_DIR}"/*.crt; do
        [[ -f "${file}" ]] || continue
        name="${file##*/}"
        xray_agent_cert_domain_valid "${name%.crt}" || { echoContent red " ---> 无效证书文件名: ${file}" >&2; failed=true; continue; }
        names["${name%.crt}"]=1
    done
    for file in "$(xray_agent_tls_inbound_file)" "$(xray_agent_hysteria2_inbound_file)"; do
        [[ -f "${file}" ]] || continue
        name="$(xray_agent_tls_domain_from_inbound "${file}")" || return 1
        xray_agent_cert_domain_valid "${name}" || return 1
        names["${name}"]=1
    done
    for name in "${!names[@]}"; do
        [[ "$1" == all || "$1" == "${name}" ]] || continue
        host="${name}"
        if [[ "${name}" == "${TLSDomain:-}" && -n "${domain:-}" ]]; then
            host="${domain}"
        fi
        updateTLSCertificate "${name}" "${2:-renew}" "${host}" || failed=true
    done
    [[ "${failed}" == false ]]
)

xray_agent_cert_force_renew_all() {
    if ! xray_agent_confirm_danger "强制续签会触发 CA 频率限制风险，确认继续？"; then
        echoContent yellow " ---> 已取消"
        return 0
    fi
    renewalTLS all force
}

removeCert() {
    local -a certificates=()
    local file selected index
    for file in "${XRAY_AGENT_TLS_DIR}"/*.crt; do
        [[ -f "${file}" ]] || continue
        file="${file##*/}"
        certificates+=("${file%.crt}")
        echo "${#certificates[@]}: ${file%.crt}"
    done
    if (( ! ${#certificates[@]} )); then
        echoContent yellow " ---> 暂无可删除证书"
        return 0
    fi
    read -r -p "请选择要删除的证书编号[仅支持单个删除]:" index || return 1
    if ! xray_agent_positive_integer "${index}" || (( index > ${#certificates[@]} )); then
        echoContent red " ---> 选择错误"
        return 1
    fi
    selected="${certificates[index-1]}"
    file="${XRAY_AGENT_TLS_DIR}/${selected}"
    if xray_agent_cert_in_use "${file}"; then
        echoContent red " ---> 证书仍被配置引用或配置不可读，不能删除" >&2
        return 1
    fi
    xray_agent_confirm_action "确认删除本地证书 ${selected} 和私钥？" "n" || return 0
    rm -f -- "${file}.crt" "${file}.key"
}

manageCert() {
    xray_agent_runtime_lock -x || return 1
    xray_agent_cert_recovery_clear || return 1
    local manageCertStatus input_domain default_domain wildcard_status
    xray_agent_tool_status_header "证书管理"
    xray_agent_cert_inventory
    xray_agent_blank
    echoContent red "=============================================================="
    echoContent yellow "1.智能申请/重装证书"
    echoContent yellow "2.更新临期证书"
    echoContent yellow "3.强制续签全部证书"
    echoContent yellow "4.删除证书"
    echoContent yellow "5.解释最近一次申请失败"
    echoContent red "=============================================================="
    read -r -p "请输入:" manageCertStatus
    case "${manageCertStatus}" in
        1)
            default_domain="${domain:-${TLSDomain:-}}"
            if [[ -n "${default_domain}" ]]; then
                read -r -p "域名[回车使用 ${default_domain}]:" input_domain
                input_domain="${input_domain:-${default_domain}}"
            else
                read -r -p "域名:" input_domain
            fi
            if xray_agent_prompt_yes_no "是否同时申请通配证书(*.$(xray_agent_cert_normalize_domain "${input_domain}"))？" "n"; then
                wildcard_status="y"
            else
                wildcard_status="n"
            fi
            xray_agent_cert_apply "${input_domain}" "$([[ "${wildcard_status}" == "y" ]] && printf true || printf false)"
            ;;
        2)
            echoContent yellow "将只续签到期/14天内临期证书。"
            renewalTLS "all"
            ;;
        3)
            xray_agent_cert_force_renew_all
            ;;
        4)
            removeCert
            ;;
        5)
            xray_agent_cert_explain_failure "${XRAY_AGENT_TLS_DIR}/acme.log"
            ;;
    esac
}

xray_agent_tls_warning_for_target() {
    local target="$1"
    if [[ "${target}" != *":443" ]]; then
        echoContent yellow " ---> 提示: REALITY 目标未使用 443，后续兼容性可能较差"
    fi
}

xray_agent_tls_warning_for_xhttp_port() {
    local target_port="$1"
    if [[ -n "${target_port}" ]] && [[ "${target_port}" != "443" ]]; then
        echoContent yellow " ---> 提示: 当前端口不是 443，部分 XHTTP/REALITY 组合可能触发客户端兼容告警"
    fi
}

xray_agent_reality_server_names_quote_csv() {
    local server_names="$1"
    server_names="$(printf '%s' "${server_names}" | tr -d '"' | tr -d '[:space:]')"
    [[ -n "${server_names}" ]] || return 1
    printf '"%s"\n' "${server_names//,/\",\"}"
}

xray_agent_reality_tls_ping_allowed_domains_from_output() {
    awk '
        BEGIN { IGNORECASE = 1 }
        /allowed domains:/ { line = $0 }
        END {
            if (line != "") {
                sub(/^.*allowed domains:[[:space:]]*\[/, "", line)
                sub(/\].*$/, "", line)
                print line
            }
        }
    ' <<<"$1" |
        tr ' ' '\n' |
        sed '/^$/d' |
        sort -u |
        paste -sd, -
}

xray_agent_reality_tls_ping_field() {
    awk -v field="$1:" '
        index($0, field) {
            value = substr($0, index($0, field) + length(field))
            sub(/^[[:space:]]+/, "", value)
            if (value != "") last = value
        }
        END { if (last != "") print last }
    ' <<<"$2"
}

xray_agent_reality_tls_ping_summary() {
    local target="${1:-${XRAY_AGENT_REALITY_TLS_PING_TARGET:-}}"
    local tls_ping_output="${2:-${XRAY_AGENT_REALITY_TLS_PING_OUTPUT:-}}"
    local resolved_ip handshake_status tls_version pq_status cert_length san_count success_count failure_count

    resolved_ip="$(awk -F 'Using IP:[[:space:]]*' 'NF > 1 {print $2; exit}' <<<"${tls_ping_output}")"
    success_count="$(grep -ci "Handshake succeeded" <<<"${tls_ping_output}" || true)"
    failure_count="$(grep -Eci "Handshake failed|TLS ping failed|failed" <<<"${tls_ping_output}" || true)"
    if [[ "${success_count}" -gt 0 ]]; then
        handshake_status="成功(${success_count})"
    elif [[ "${failure_count}" -gt 0 ]]; then
        handshake_status="失败"
    else
        handshake_status="未知"
    fi
    tls_version="$(xray_agent_reality_tls_ping_field 'TLS Version' "${tls_ping_output}")"
    pq_status="$(xray_agent_reality_tls_ping_field 'TLS Post-Quantum key exchange' "${tls_ping_output}")"
    cert_length="$(xray_agent_reality_tls_ping_certificate_length_from_output <<<"${tls_ping_output}")"
    san_count="$(xray_agent_csv_to_lines "${XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS:-}" | awk 'END {print NR + 0}')"

    echoContent yellow " ---> Xray 官方 TLS 检查摘要:"
    echoContent yellow "     目标站点: ${target:-未知}"
    echoContent yellow "     解析IP: ${resolved_ip:-未识别}"
    echoContent yellow "     握手: ${handshake_status}"
    echoContent yellow "     TLS版本: ${tls_version:-未识别}"
    echoContent yellow "     后量子状态: ${pq_status:-未识别}"
    echoContent yellow "     证书链长度: ${cert_length:-未识别}"
    echoContent yellow "     证书域名数量: ${san_count}"
}

xray_agent_print_reality_allowed_domains() {
    local allowed_domains="$1"
    local allowed_count
    [[ -n "${allowed_domains}" ]] || return 0
    allowed_count="$(xray_agent_csv_to_lines "${allowed_domains}" | awk 'END {print NR + 0}')"
    echoContent yellow " ---> 目标证书允许的域名: ${allowed_count} 个"
    while IFS= read -r allowed_domain; do
        [[ -n "${allowed_domain}" ]] && echoContent yellow "     - ${allowed_domain}"
    done < <(xray_agent_csv_to_lines "${allowed_domains}")
}

xray_agent_reality_tls_ping_run() {
    XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS=
    XRAY_AGENT_REALITY_TLS_PING_TARGET="$1"
    XRAY_AGENT_REALITY_TLS_PING_OUTPUT="$(xray_agent_reality_tls_ping_output "$1")" || return 1
    XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS="$(xray_agent_reality_tls_ping_allowed_domains_from_output "${XRAY_AGENT_REALITY_TLS_PING_OUTPUT}")"
    [[ -n "${XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS}" ]]
}

xray_agent_reality_certificate_flight_probe() {
    local host="$1"
    local target_port="$2"
    local server_name="${3:-$1}"
    local timeout_seconds="${XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_TIMEOUT:-8}"
    local probe_output probe_status=0 probe_summary test_status
    local first_length first_type hrr second_client_hello certificate_seen protocol_alert received_records
    XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_BYTES=
    XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON=

    if [[ -n "${XRAY_AGENT_TEST_REALITY_CERTIFICATE_FLIGHT_STATUS+x}" ]]; then
        test_status="${XRAY_AGENT_TEST_REALITY_CERTIFICATE_FLIGHT_STATUS}"
        first_length="${XRAY_AGENT_TEST_REALITY_CERTIFICATE_FLIGHT_BYTES:-0}"
        XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_BYTES="${first_length}"
        case "${test_status}" in
            ok)
                XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="Reality 目标站点握手检查通过"
                return 0
                ;;
            hrr | retry | short | block)
                XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="Reality 目标站点不适合使用：TLS 握手触发 HelloRetryRequest，首个服务端握手包长度=${first_length}。请更换目标站点。"
                return 1
                ;;
            *)
                XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="Reality 目标站点握手检查未完成，测试状态=${test_status}"
                return 2
                ;;
        esac
    fi

    if ! command -v openssl >/dev/null 2>&1; then
        XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="未检测到 openssl，无法完成 Reality 目标站点握手补充检查"
        return 2
    fi

    if command -v timeout >/dev/null 2>&1; then
        probe_output="$(timeout "${timeout_seconds}" openssl s_client -trace -tls1_3 -servername "${server_name}" -connect "${host}:${target_port}" -alpn "h2,http/1.1" </dev/null 2>&1 | tr -d '\000')" || probe_status=$?
    else
        probe_output="$(openssl s_client -trace -tls1_3 -servername "${server_name}" -connect "${host}:${target_port}" -alpn "h2,http/1.1" </dev/null 2>&1 | tr -d '\000')" || probe_status=$?
    fi

    probe_summary="$(awk '
        BEGIN {
            first_received = 0
            in_first_received = 0
            in_sent_record = 0
            sent_client_hello_count = 0
            hrr = 0
            second_client_hello = 0
            certificate_seen = 0
            protocol_alert = 0
            received_records = 0
            first_length = ""
            first_type = ""
        }
        /Received Record/ {
            received_records++
            if (first_received == 0) {
                first_received = 1
                in_first_received = 1
            } else {
                in_first_received = 0
            }
            in_sent_record = 0
            next
        }
        /Sent Record/ {
            in_sent_record = 1
            in_first_received = 0
            next
        }
        in_sent_record && /ClientHello/ {
            sent_client_hello_count++
            if (first_received && !certificate_seen && sent_client_hello_count >= 2) {
                second_client_hello = 1
            }
            in_sent_record = 0
        }
        in_first_received && /Content Type =/ {
            line = $0
            sub(/^.*Content Type = /, "", line)
            first_type = line
        }
        in_first_received && /Length =/ && first_length == "" {
            line = $0
            sub(/^.*Length = /, "", line)
            sub(/[^0-9].*$/, "", line)
            first_length = line
        }
        /gmt_unix_time=0xCF21AD74/ {
            hrr = 1
        }
        /random_bytes \(len=28\): E59A6111BE1D8C021E65B891C2A211167ABB8C5E079E09E2C8A8339C/ {
            hrr = 1
        }
        /Certificate, Length=/ {
            certificate_seen = 1
        }
        /alert protocol version|description=protocol version/ {
            protocol_alert = 1
        }
        END {
            print "received_records=" received_records
            print "first_length=" first_length
            print "first_type=" first_type
            print "hrr=" hrr
            print "second_client_hello=" second_client_hello
            print "certificate_seen=" certificate_seen
            print "protocol_alert=" protocol_alert
        }
    ' <<<"${probe_output}")"

    received_records="$(awk -F= '$1=="received_records"{print $2}' <<<"${probe_summary}")"
    first_length="$(awk -F= '$1=="first_length"{print $2}' <<<"${probe_summary}")"
    first_type="$(awk -F= '$1=="first_type"{print $2}' <<<"${probe_summary}")"
    hrr="$(awk -F= '$1=="hrr"{print $2}' <<<"${probe_summary}")"
    second_client_hello="$(awk -F= '$1=="second_client_hello"{print $2}' <<<"${probe_summary}")"
    certificate_seen="$(awk -F= '$1=="certificate_seen"{print $2}' <<<"${probe_summary}")"
    protocol_alert="$(awk -F= '$1=="protocol_alert"{print $2}' <<<"${probe_summary}")"
    [[ -n "${first_length}" ]] || first_length="未知"
    XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_BYTES="${first_length}"

    if [[ "${protocol_alert}" == "1" ]]; then
        XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="Reality 目标站点不适合使用：目标站点拒绝 TLS 1.3。请更换目标站点。"
        return 1
    fi
    if [[ "${received_records:-0}" -eq 0 ]]; then
        XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="Reality 目标站点握手检查未完成，openssl 状态=${probe_status}"
        return 2
    fi
    if [[ "${hrr}" == "1" || "${second_client_hello}" == "1" ]]; then
        XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="Reality 目标站点不适合使用：TLS 握手触发 HelloRetryRequest，首个服务端握手包=${first_type:-未知}/${first_length} bytes。请更换目标站点。"
        return 1
    fi
    if [[ "${certificate_seen}" != "1" ]]; then
        XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="Reality 目标站点握手检查未能确认收到证书，首个服务端握手包=${first_type:-未知}/${first_length} bytes"
        return 2
    fi

    XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON="Reality 目标站点握手检查通过"
    return 0
}

xray_agent_validate_reuse_reality_target() {
    local target="$1"
    local host="${target%%:*}"
    local target_port="${target##*:}"
    local tls_ping_output tls_version pq_status certificate_flight_status status="ok" reason="Reality 目标站点检查通过"
    XRAY_AGENT_REALITY_TLS_PING_OUTPUT=
    XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS=

    if [[ -z "${target}" || "${target}" != *:* ]]; then
        xray_agent_reuse_result block "Reality 目标站点必须写成 域名:端口，例如 addons.mozilla.org:443"
        return 1
    fi
    if [[ "${target}" != "${host}:${target_port}" ]] || ! xray_agent_cert_domain_valid "${host}" || ! xray_agent_validate_port "${target_port}"; then
        xray_agent_reuse_result block "Reality 目标站点格式不正确，请检查域名和端口"
        return 1
    fi

    if ! xray_agent_reality_tls_ping_run "${target}"; then
        xray_agent_reuse_result block "Xray TLS 检查未能确认带 SNI 的握手及证书域名，请检查核心、目标站点和端口"
        return 1
    fi
    tls_ping_output="${XRAY_AGENT_REALITY_TLS_PING_OUTPUT}"
    tls_version="$(xray_agent_reality_tls_ping_field 'TLS Version' "${tls_ping_output}")"
    if [[ "${tls_version}" != "TLS 1.3" ]]; then
        xray_agent_reuse_result block "Reality 目标站点必须支持 TLS 1.3，当前识别为 ${tls_version:-未知}"
        return 1
    fi

    certificate_flight_status=0
    xray_agent_reality_certificate_flight_probe "${host}" "${target_port}" "${host}" || certificate_flight_status=$?
    if [[ "${certificate_flight_status}" -eq 1 ]]; then
        xray_agent_reuse_result block "${XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON}"
        return 1
    fi
    if [[ "${certificate_flight_status}" -eq 2 ]]; then
        status="warn"
        reason="${XRAY_AGENT_REALITY_CERTIFICATE_FLIGHT_REASON}"
    fi

    pq_status="$(xray_agent_reality_target_pq_status_json "$target")" || return 1
    if ! jq -e '.summary == "complete"' <<<"$pq_status" >/dev/null; then
        [[ "$status" == warn ]] || reason=
        status=warn
        reason="${reason:+$reason；}$(jq -r '.reason' <<<"$pq_status")"
    fi

    xray_agent_reuse_result "${status}" "${reason}"
}

xray_agent_domain_matches_allowed_name() {
    local server_name="${1,,}" allowed_name="${2,,}"
    [[ "${server_name}" == "${allowed_name}" || "*.${server_name#*.}" == "${allowed_name}" ]]
}

xray_agent_validate_reuse_server_names() {
    local server_names="$1"
    local allowed_domains_csv="${2:-${XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS:-}}"
    local normalized_csv server_name allowed_name matched

    normalized_csv="$(printf '%s' "${server_names}" | tr -d '"' | tr -d '[:space:]')"
    if [[ -z "${normalized_csv}" ]]; then
        xray_agent_reuse_result block "serverNames/SNI 不能为空"
        return 1
    fi
    while IFS= read -r server_name; do
        if ! xray_agent_cert_domain_valid "${server_name}"; then
            xray_agent_reuse_result block "serverName/SNI 不合法: ${server_name}"
            return 1
        fi
    done < <(xray_agent_csv_to_lines "${normalized_csv}")

    if [[ -z "${allowed_domains_csv}" ]]; then
        xray_agent_reuse_result block "未能识别目标证书允许的域名，无法自动核对 serverNames/SNI"
        return 1
    fi

    while IFS= read -r server_name; do
        matched=false
        while IFS= read -r allowed_name; do
            if xray_agent_domain_matches_allowed_name "${server_name}" "${allowed_name}"; then
                matched=true
                break
            fi
        done < <(xray_agent_csv_to_lines "${allowed_domains_csv}")
        if [[ "${matched}" != "true" ]]; then
            xray_agent_reuse_result block "serverName/SNI ${server_name} 不在目标证书允许的域名内: ${allowed_domains_csv}"
            return 1
        fi
    done < <(xray_agent_csv_to_lines "${normalized_csv}")

    xray_agent_reuse_result ok "serverNames/SNI 与目标证书域名匹配"
}

xray_agent_reality_print_tls_ping() {
    local target="$1"
    local host="${target%%:*}"
    local target_port="${target##*:}"
    local tls_ping_result

    echoContent yellow " ---> Reality 目标站点: ${target}"
    if ! xray_agent_validate_domain "${host}" || ! xray_agent_validate_port "${target_port}"; then
        echoContent red " ---> Reality 目标站点格式异常，示例: addons.mozilla.org:443"
        return 1
    fi

    if [[ -z "${ctlPath:-}" || ! -x "${ctlPath}" ]]; then
        echoContent yellow " ---> Xray-core 文件缺失，跳过 Reality 目标站点 TLS 检查"
        return 0
    fi

    if [[ "${XRAY_AGENT_REALITY_TLS_PING_TARGET:-}" != "${target}" || -z "${XRAY_AGENT_REALITY_TLS_PING_OUTPUT:-}" ]]; then
        xray_agent_reality_tls_ping_run "${target}" || true
    fi
    tls_ping_result="${XRAY_AGENT_REALITY_TLS_PING_OUTPUT}"

    if [[ -n "${tls_ping_result}" ]]; then
        if [[ "${XRAY_AGENT_VERBOSE_TLS_PING:-false}" == "true" ]]; then
            echoContent yellow " ---> Xray 官方 TLS 检查结果:"
            while IFS= read -r line; do
                [[ -n "${line}" ]] && echoContent yellow "     ${line}"
            done <<<"${tls_ping_result}"
        else
            xray_agent_reality_tls_ping_summary "${target}" "${tls_ping_result}"
        fi
    else
        echoContent yellow " ---> Xray 官方 TLS 检查未返回结果，请确认目标站点可从本机访问"
    fi
}

initTLSRealityConfig() {
    xray_agent_blank
    echoContent skyBlue "进度  $1/${totalProgress} : 初始化Reality目标配置"
    local default_reality_target default_reality_server_name historyDestStatus inputRealityDestDomain
    local previous_reality_target previous_reality_server_names reuse_status reuse_reason allowed_domains server_names_input
    previous_reality_target="${RealityDestDomain:-}"
    previous_reality_server_names="${RealityServerNames:-}"
    default_reality_target="$(xray_agent_nginx_reality_default_target)"
    default_reality_server_name="$(xray_agent_nginx_reality_default_host)"
    while true; do
        historyDestStatus="n"
        if [[ -n "${previous_reality_target}" ]]; then
            xray_agent_validate_reuse_reality_target "${previous_reality_target}" || true
            reuse_status="$(xray_agent_reuse_status)"
            reuse_reason="$(xray_agent_reuse_reason)"
            xray_agent_reality_print_tls_ping "${previous_reality_target}" || true
            xray_agent_print_reuse_check_result "Reality 目标站点" "${previous_reality_target}" "${reuse_status}" "${reuse_reason}"
            if xray_agent_reuse_can_prompt "${reuse_status}" && xray_agent_prompt_yes_no "是否继续使用上次 Reality 目标站点？" "y"; then
                RealityDestDomain="${previous_reality_target}"
                historyDestStatus="y"
                xray_agent_blank
                echoContent green " ---> 使用上次 Reality 目标站点: ${RealityDestDomain}"
                break
            else
                previous_reality_target=
                xray_agent_blank
                echoContent yellow " ---> 上次 Reality 目标站点未通过检查，或你选择重新填写"
                continue
            fi
        else
            xray_agent_blank
            if [[ -n "${default_reality_target:-}" ]]; then
                echoContent skyBlue " ---> 检测到已注册真实网站，Reality 目标站点默认使用 ${default_reality_target}"
            else
                echoContent skyBlue " ---> 请输入 Reality 目标站点，例如: addons.mozilla.org:443"
            fi
            xray_agent_blank
            read -r -p '请输入:' inputRealityDestDomain || return 1
            RealityDestDomain="${inputRealityDestDomain:-${default_reality_target:-}}"
        fi

        if [[ -z "${RealityDestDomain}" ]]; then
            echoContent red "域名不可为空"
        elif [[ "${RealityDestDomain}" != *:* ]]; then
            xray_agent_blank
            echoContent red " ---> 域名不合规范，请重新输入 (示例: addons.mozilla.org:443)"
        elif ! xray_agent_validate_reuse_reality_target "${RealityDestDomain}"; then
            xray_agent_print_reuse_check_result "Reality 目标站点" "${RealityDestDomain}" "$(xray_agent_reuse_status)" "$(xray_agent_reuse_reason)"
            echoContent yellow " ---> 下一步: 重新选择 Reality 目标站点"
            RealityDestDomain=
        else
            break
        fi
    done

    xray_agent_blank
    if [[ "$RealityDestDomain" != "$default_reality_target" ]]; then
        default_reality_server_name=
    fi
    echoContent skyBlue " >配置客户端可用的 serverNames/SNI"
    xray_agent_blank
    allowed_domains="${XRAY_AGENT_REALITY_TLS_PING_ALLOWED_DOMAINS:-}"
    if [[ -n "${allowed_domains}" ]]; then
        xray_agent_print_reality_allowed_domains "${allowed_domains}"
    fi
    while true; do
        if [[ "${historyDestStatus}" == "y" ]] && [[ -n "${previous_reality_server_names}" ]]; then
            xray_agent_validate_reuse_server_names "${previous_reality_server_names}" "${allowed_domains}" || true
            reuse_status="$(xray_agent_reuse_status)"
            reuse_reason="$(xray_agent_reuse_reason)"
            xray_agent_print_reuse_check_result "serverNames/SNI" "${previous_reality_server_names}" "${reuse_status}" "${reuse_reason}"
            if xray_agent_reuse_can_prompt "${reuse_status}" && xray_agent_prompt_yes_no "是否继续使用上次 serverNames/SNI？" "y"; then
                RealityServerNames="$(xray_agent_reality_server_names_quote_csv "${previous_reality_server_names}")"
                echoContent yellow " ---> 使用上次 serverNames/SNI: ${previous_reality_server_names}"
                break
            fi
            echoContent yellow " ---> 下一步: 重新输入 serverNames/SNI"
            previous_reality_server_names=
        fi

        if [[ -n "${default_reality_server_name:-}" ]]; then
            echoContent yellow " ---> 已注册真实网站默认 serverNames/SNI: ${default_reality_server_name}"
        fi
        xray_agent_blank
        read -r -p "serverNames/SNI[回车使用 ${default_reality_server_name:-${RealityDestDomain%%:*}}]:" server_names_input || return 1
        server_names_input="${server_names_input:-${default_reality_server_name:-${RealityDestDomain%%:*}}}"
        if xray_agent_validate_reuse_server_names "${server_names_input}" "${allowed_domains}"; then
            RealityServerNames="$(xray_agent_reality_server_names_quote_csv "${server_names_input}")"
            echoContent yellow " ---> serverNames/SNI: ${RealityServerNames//\"/}"
            break
        else
            xray_agent_print_reuse_check_result "serverNames/SNI" "${server_names_input}" "$(xray_agent_reuse_status)" "$(xray_agent_reuse_reason)"
            echoContent yellow " ---> 下一步: 重新输入 serverNames/SNI，必须与目标证书允许的域名匹配"
        fi
    done
}
