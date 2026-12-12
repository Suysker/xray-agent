#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_nginx_reverse_proxy_file() {
    printf '%s/state/reverse_proxies.custom.json\n' "${XRAY_AGENT_ETC_DIR}"
}

xray_agent_nginx_default_reverse_proxy_json() {
    jq -nc '{
      version:1,
      frontdoor:{proxy_protocol:"auto",last_reason:""},
      default_upstream:{url:"https://huggingface.co"},
      sites:[]
    }'
}

xray_agent_nginx_normalize_reverse_proxy_json() {
    jq -ecs --argjson defaults "$(xray_agent_nginx_default_reverse_proxy_json)" '
        def nonempty: type == "string" and length > 0;
        select(length == 1) | .[0]
        | select(.version == 1 and (.sites | type == "array") and (keys - ($defaults | keys) == []))
        | $defaults * .
        | select((.frontdoor.proxy_protocol | IN("auto","on","off")) and (.default_upstream.url | nonempty))
        | .sites |= map({enabled:true} + .)
        | select(all(.sites[]; (.server_name | test("^[A-Za-z0-9.-]+$")) and
            (.upstream | test("[[:space:]|;{}]") | not) and ((.host // "") | test("^[A-Za-z0-9.-]*$"))))
        | select(all(.sites[];
            (.enabled | type == "boolean") and (.server_name | nonempty) and (.upstream | nonempty)
            and (.mode | IN("stream_tls","http_fallback"))))
    '
}

xray_agent_nginx_reverse_proxy_json() {
    local proxy_file
    proxy_file="$(xray_agent_nginx_reverse_proxy_file)"
    if [[ ! -e "${proxy_file}" && ! -L "${proxy_file}" ]]; then
        xray_agent_nginx_default_reverse_proxy_json
    elif [[ ! -f "${proxy_file}" || -L "${proxy_file}" ]] || ! xray_agent_nginx_normalize_reverse_proxy_json <"${proxy_file}"; then
        echoContent red " ---> 无法读取反向代理配置，请检查 ${proxy_file}" >&2
        return 1
    fi
}

xray_agent_nginx_save_reverse_proxy_json() (
    local proxy_file normalized
    umask 077
    proxy_file="$(xray_agent_nginx_reverse_proxy_file)"
    normalized="$(xray_agent_nginx_normalize_reverse_proxy_json <<<"$1")" || return 1
    mkdir -p "${proxy_file%/*}" || return 1
    xray_agent_json_write "${proxy_file}" "${normalized}"
)

xray_agent_nginx_url_host() {
    local upstream_url="$1"
    upstream_url="${upstream_url#http://}"
    upstream_url="${upstream_url#https://}"
    upstream_url="${upstream_url%%/*}"
    upstream_url="${upstream_url%%:*}"
    printf '%s\n' "${upstream_url}"
}

xray_agent_nginx_active_site_enabled() {
    xray_agent_nginx_active_http_site_json | jq -e '.enabled == true and ((.upstream // "") | length > 0)' >/dev/null
}

xray_agent_nginx_active_http_site_json() {
    local proxy_json
    proxy_json="$(xray_agent_nginx_reverse_proxy_json)" || return 1
    printf '%s\n' "${proxy_json}" | jq -c --arg domain "${domain:-}" '
      [.sites[]? | select(.enabled == true and .mode == "http_fallback" and ((.upstream // "") | length > 0))] as $sites
      | (($sites | map(select(.server_name == $domain)) | .[0]) // $sites[0] // empty)
    '
}

xray_agent_nginx_active_upstream_url() {
    local fallback_url="${1:-https://huggingface.co}"
    local proxy_json active_site
    proxy_json="$(xray_agent_nginx_reverse_proxy_json)" || return 1
    active_site="$(xray_agent_nginx_active_http_site_json)"
    if [[ -n "${active_site}" ]]; then
        printf '%s\n' "${active_site}" | jq -r '.upstream'
        return 0
    fi
    printf '%s\n' "${proxy_json}" | jq -r --arg fallback "${fallback_url}" '(.default_upstream.url // "") as $url | if ($url | length) > 0 then $url else $fallback end'
}

xray_agent_nginx_active_host_header() {
    local upstream_url="$1"
    local active_site host_header
    active_site="$(xray_agent_nginx_active_http_site_json)"
    if [[ -n "${active_site}" ]]; then
        host_header="$(printf '%s\n' "${active_site}" | jq -r '.host // empty')"
        printf '%s\n' "${host_header:-${domain}}"
        return 0
    fi
    printf '$proxy_host\n'
}

xray_agent_nginx_active_tls_name() {
    local upstream_url="$1"
    local host_header="$2"
    if [[ "${host_header}" == "\$proxy_host" ]]; then
        printf '%s\n' "${host_header}"
        return 0
    fi
    printf '%s\n' "${host_header:-$(xray_agent_nginx_url_host "${upstream_url}")}"
}

xray_agent_nginx_public_masquerade_url_for_host() {
    local host="$1"
    [[ -n "${host}" && "${host}" != "\$proxy_host" ]] || return 0
    printf 'https://%s/\n' "${host}"
}

xray_agent_nginx_normalize_display_url() {
    local upstream_url="$1"
    [[ -n "${upstream_url}" ]] || return 0
    if [[ "${upstream_url}" != http://* && "${upstream_url}" != https://* ]]; then
        upstream_url="https://${upstream_url}"
    fi
    if [[ "${upstream_url}" != */ ]]; then
        upstream_url="${upstream_url}/"
    fi
    printf '%s\n' "${upstream_url}"
}

xray_agent_nginx_masquerade_context_json() {
    local fallback_url="${1:-https://huggingface.co}"
    local proxy_json active_site source upstream_url host_header tls_name masquerade_url
    proxy_json="$(xray_agent_nginx_reverse_proxy_json)" || return 1
    active_site="$(xray_agent_nginx_active_http_site_json)"
    if [[ -n "${active_site}" ]]; then
        source="real-site"
        upstream_url="$(printf '%s\n' "${active_site}" | jq -r '.upstream')"
        host_header="$(printf '%s\n' "${active_site}" | jq -r --arg domain "${domain:-}" '.host // $domain')"
        tls_name="${host_header:-${domain:-$(xray_agent_nginx_url_host "${upstream_url}")}}"
        masquerade_url="$(xray_agent_nginx_public_masquerade_url_for_host "${tls_name}")"
        masquerade_url="${masquerade_url:-$(xray_agent_nginx_normalize_display_url "${upstream_url}")}"
    else
        source="external-default"
        upstream_url="$(printf '%s\n' "${proxy_json}" | jq -r --arg fallback "${fallback_url}" '(.default_upstream.url // "") as $url | if ($url | length) > 0 then $url else $fallback end')"
        host_header='$proxy_host'
        tls_name="$(xray_agent_nginx_url_host "${upstream_url}")"
        masquerade_url="$(xray_agent_nginx_normalize_display_url "${upstream_url}")"
    fi
    jq -nc \
        --arg source "${source}" \
        --arg fallback_upstream "${upstream_url}" \
        --arg host "${host_header}" \
        --arg sni "${tls_name}" \
        --arg masquerade_url "${masquerade_url}" \
        '{
          source:$source,
          fallback_upstream:$fallback_upstream,
          host:$host,
          sni:$sni,
          masquerade_url:$masquerade_url
        }'
}

xray_agent_nginx_masquerade_source_label() {
    case "$(xray_agent_nginx_masquerade_context_json | jq -r '.source')" in
        real-site) printf '真实网站\n' ;;
        *) printf '外部兜底\n' ;;
    esac
}

xray_agent_nginx_real_site_masquerade_url() {
    xray_agent_nginx_masquerade_context_json | jq -r 'select(.source == "real-site") | .masquerade_url // empty'
}

xray_agent_nginx_reality_default_host() {
    xray_agent_nginx_masquerade_context_json | jq -r --arg own "${domain:-}" '
        select(.source == "real-site" and (.sni | ascii_downcase) != ($own | ascii_downcase)) | .sni // empty'
}

xray_agent_nginx_reality_default_target() {
    local host
    host="$(xray_agent_nginx_reality_default_host)"
    [[ -n "${host}" && "${host}" != "\$proxy_host" ]] || return 0
    printf '%s:443\n' "${host}"
}

xray_agent_nginx_stream_backend_count() {
    xray_agent_nginx_reverse_proxy_json | jq -r '[.sites[]? | select(.enabled == true and .mode == "stream_tls")] | length'
}

xray_agent_nginx_normalize_upstream_url() {
    local upstream_url="$1"
    if [[ "${upstream_url}" != http://* && "${upstream_url}" != https://* ]]; then
        upstream_url="https://${upstream_url}"
    fi
    printf '%s\n' "${upstream_url}"
}

xray_agent_nginx_validate_upstream_url() {
    [[ "$1" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/.*)?$ ]] &&
        [[ "$1" != *[[:space:]\;\{\}\$\\\"\'\#]* ]]
}

xray_agent_nginx_validate_host_header() {
    [[ -z "$1" || "$1" =~ ^[A-Za-z0-9.-]+$ ]]
}

xray_agent_nginx_validate_stream_target() {
    local host="${1%:*}" port="${1##*:}"
    [[ "$host" =~ ^([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])$ && "$1" == *:* && "$port" =~ ^[1-9][0-9]{0,4}$ ]] &&
        xray_agent_validate_port "$port" || return 1
    [[ "$port" != 443 || ! "${host,,}" =~ ^(localhost\.?|127\..*|0\.0\.0\.0|\[::1?\])$ ]]
}
