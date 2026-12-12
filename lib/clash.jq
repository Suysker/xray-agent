def vless($network; $security; $port):
    select($port != "")
    | ($security == "Reality") as $isReality
    | (if $isReality then $sni else $domain end) as $host
    | {suffix: "VLESS-\($network)-\($security)",
       server: (if $isReality then $address else $domain end),
       port: $port, type: "vless", fields: [
        "    udp: true", "    tls: true",
        "    servername: \($host|@json)", "    client-fingerprint: chrome",
        if $network == "TCP" then
            "    flow: xtls-rprx-vision", "    packet-encoding: xudp",
            (if $isReality then empty else "    encryption: \"none\"" end),
            "    network: tcp"
        else
            "    encryption: \($encryption|@json)",
            (if $flow != "" then "    flow: \($flow|@json)" else empty end),
            "    network: xhttp", "    xhttp-opts:",
            "      path: \($path|@json)", "      mode: \((if $isReality then $mode else $tlsMode end)|@json)",
            "      headers:", "        Host: \($host|@json)"
        end,
        if $isReality then
            "    reality-opts:", "      public-key: \($key|@json)",
            (if $sid != "" then "      short-id: \($sid|@json)" else empty end)
        else empty end
    ]};

def hysteria:
    select($protocols | contains("9"))
    | {suffix:"Hysteria2", server:$hyDomain, port:443, type:"hysteria2", fields:[
        "    sni: \($hyDomain|@json)", "    skip-cert-verify: false", "    alpn:", "      - h3"
    ]};

def proxy:
    "  - name: \(.name|@json)", "    type: \(.type)",
    "    server: \(.server|@json)", "    port: \(.port)",
    (if .type == "vless" then "    uuid: \(.user|@json)"
     else
        (if $ports != "" then "    ports: \($ports|@json)", "    hop-interval: \($interval)" else empty end),
        "    password: \(.user|@json)"
     end), .fields[];

def provider:
    "  \(.[2]):", "    type: http", "    behavior: \(.[3])", "    format: \(.[4])",
    "    url: \(.[5]|@json)", "    path: ./ruleset/\(.[2]).\(.[4])", "    interval: 86400";

[vless("TCP"; "TLS"; $tls), vless("TCP"; "Reality"; $reality),
 vless("XHTTP"; "TLS"; $tlsHttp), vless("XHTTP"; "Reality"; $realityHttp), hysteria] as $variants
| if $variants == [] then error("未生成可用 Mihomo 节点") else . end
| [inputs as $user | $variants[] | . + {user:$user, name:"\($user)-\(.suffix)"}] as $nodes
| ($nodes | map("      - \(.name|@json)")) as $names
| ($rules | split("\n") | map(split("|") | select(.[2] != null and .[2] != ""))) as $sources
| "mixed-port: 7890", "allow-lan: false", "mode: rule", "log-level: info", "ipv6: true",
  "proxies:", ($nodes[] | proxy),
  "proxy-groups:", "  - name: PROXY", "    type: select", "    proxies:",
  "      - AUTO", "      - DIRECT", $names[],
  "  - name: AUTO", "    type: url-test", "    url: https://www.gstatic.com/generate_204",
  "    interval: 300", "    proxies:", $names[],
  "rule-providers:", ($sources[] | provider),
  "rules:", ($sources[] | "  - RULE-SET,\(.[2]),\(if (.[6] // "") == "" then "PROXY" else .[6] end)"),
  "  - MATCH,PROXY"
