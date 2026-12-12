#!/usr/bin/env bash

egress_test_vless_outbound() {
    local port="$1"
    local uuid="$2"
    jq -nc --argjson port "${port}" --arg uuid "${uuid}" '
      {protocol:"vless",tag:"server",settings:{address:"127.0.0.1",port:$port,id:$uuid,encryption:"none"}}
    '
}
