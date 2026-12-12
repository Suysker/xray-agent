#!/usr/bin/env bash

if [[ -z "${XRAY_AGENT_PROJECT_ROOT:-}" ]]; then
    XRAY_AGENT_PROJECT_ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

xray_agent_print_banner() {
    xray_agent_blank
    echoContent red "=============================================================="
    echoContent green "项目:xray-agent"
    echoContent green "维护者:${XRAY_AGENT_PROJECT_OWNER}"
    echoContent green "当前版本:${XRAY_AGENT_VERSION}"
    echoContent green "Github:${XRAY_AGENT_PROJECT_REPO}"
    xray_agent_print_inline green "描述:Xray profile 构建脚本"
    showInstallStatus
    xray_agent_blank
    xray_agent_warn_inbound_safety
    echoContent red "=============================================================="
}

xray_agent_print_install_menu_items() {
    if xray_agent_tls_suite_installed; then
        echoContent yellow "1.重新安装TLS套餐(VLESS-TCP/XHTTP/Hysteria2)"
    else
        echoContent yellow "1.安装TLS套餐(VLESS-TCP/XHTTP/Hysteria2)"
    fi
    if xray_agent_reality_suite_installed; then
        echoContent yellow "2.重新安装Reality套餐(VLESS-TCP/XHTTP Reality，可选Hysteria2)"
    else
        echoContent yellow "2.安装Reality套餐(VLESS-TCP/XHTTP Reality，可选Hysteria2)"
    fi
}

xray_agent_print_management_menu_items() {
    echoContent skyBlue "-------------------------工具管理-----------------------------"
    echoContent yellow "3.账号管理"
    echoContent yellow "4.网站/反代管理"
    echoContent yellow "5.证书管理"
    echoContent yellow "6.默认 Xray 出站（提供者/IPv4/IPv6）"
    echoContent yellow "7.访问阻断（黑名单/中国大陆）"
    echoContent yellow "8.WARP 分流（域名名单/中国大陆）"
    echoContent yellow "9.添加新端口"
    echoContent yellow "10.流量嗅探管理"
    echoContent yellow "11.sockopt 高级选项"
    echoContent yellow "12.Hysteria2 管理"
}

xray_agent_print_version_menu_items() {
    echoContent skyBlue "-------------------------版本管理-----------------------------"
    echoContent yellow "13.订阅管理"
    echoContent yellow "14.Xray-core 管理"
    echoContent yellow "15.更新脚本"
}

xray_agent_print_script_menu_items() {
    echoContent skyBlue "-------------------------脚本管理-----------------------------"
    echoContent yellow "16.备份与恢复管理"
    echoContent yellow "17.查看日志"
    echoContent yellow "18.卸载脚本"
}

xray_agent_print_external_menu_items() {
    echoContent skyBlue "-------------------------其他功能-----------------------------"
    echoContent yellow "19.AdGuardHome 管理[$(xray_agent_adguard_status_label)]"
    echoContent yellow "20.WARP"
    echoContent yellow "21.内核管理及 BBR 优化"
    echoContent yellow "22.五网测速 + IPv6"
    echoContent yellow "23.三网回程路由测试"
    echoContent yellow "24.流媒体解锁检测"
    echoContent yellow "25.VPS 基本信息"
    echoContent red "=============================================================="
}

xray_agent_render_menu() {
    xray_agent_print_banner
    xray_agent_print_install_menu_items
    xray_agent_print_management_menu_items
    xray_agent_print_version_menu_items
    xray_agent_print_script_menu_items
    xray_agent_print_external_menu_items
}

xray_agent_dispatch_menu_selection() {
    local selected_item="$1"
    case "${selected_item}" in
        3|4|5|6|7|8|9|10|11|12|13|20)
            if [[ -e "${ctlPath}" ]]; then
                xray_agent_require_supported_core || return 1
            fi
            if xray_agent_has_retired_inbounds; then
                echoContent yellow " ---> 请先使用菜单 14 升级并确认迁移 WS/VMess，或用菜单 16 备份。" >&2
                return 1
            fi ;;
    esac
    case "${selected_item}" in
        1) xray_agent_run_install_profile tls_vision_xhttp ;;
        2) xray_agent_run_install_profile reality_vision_xhttp ;;
        3) manageAccount 1 ;;
        4) updateNginxBlog 1 ;;
        5) manageCert 1 ;;
        6) ipv6Routing 1 ;;
        7) blacklist 1 ;;
        8) warpRouting 1 ;;
        9) addCorePort 1 ;;
        10) manageSniffing 1 ;;
        11) manageSockopt 1 ;;
        12) xray_agent_hysteria2_manage_menu ;;
        13) xray_agent_subscription_menu ;;
        14) xrayVersionManageMenu 1 ;;
        15) updateXRayAgent 1 ;;
        16) xray_agent_backup_menu ;;
        17) checkLog 1 ;;
        18) unInstall 1 ;;
        19) AdguardManageMenu 1 ;;
        20) xray_agent_external_warp_menu ;;
        21) xray_agent_external_kernel_bbr ;;
        22) xray_agent_external_hyperspeed ;;
        23) xray_agent_external_backtrace ;;
        24) xray_agent_external_unlock_media ;;
        25) xray_agent_external_vps_info ;;
    esac
}

menu() {
    local selected_item
    cd "$HOME" || exit
    xray_agent_render_menu
    mkdirTools
    xray_agent_shortcuts install || echoContent yellow " ---> 快捷方式安装失败，请直接运行 $XRAY_AGENT_ETC_DIR/install.sh"
    read -r -p "请选择:" selected_item
    xray_agent_dispatch_menu_selection "${selected_item}"
}

xray_agent_route_args() {
    case "${1:-}" in
        RenewTLS)
            renewalTLS all renew unattended </dev/null
            exit $?
            ;;
        RefreshXrayService)
            xray_agent_refresh_xray_service
            exit $?
            ;;
    esac
}

xray_agent_prepare_runtime() {
    xray_agent_require_account_recovery_clear "${XRAY_AGENT_XRAY_DIR}" || return 1
    if [[ "${1:-}" == RefreshXrayService ]]; then
        xray_agent_hysteria2_migrate_hop_state || return 1
    fi
    xray_agent_bootstrap_state
}

xray_agent_main() (
    local runtime_lock_fd=
    initVar
    if [[ "${1:-}" == ValidateUpgrade ]]; then
        xray_agent_require_account_recovery_clear "$2/xray" || return 1
        xray_agent_validate_upgrade_root "$2"
        return $?
    fi
    checkSystem
    checkCPUVendor
    mkdir -p -- "${XRAY_AGENT_ETC_DIR}" || return 1
    xray_agent_runtime_lock -s || return 1
    if ! xray_agent_prepare_runtime "$@"; then
        echoContent red " ---> 运行状态初始化失败，已停止常规操作。" >&2
        [[ $# == 0 ]] || return 1
        local recovery_item
        read -r -p "输入 16 进入备份与恢复管理，其他输入退出: " recovery_item || return 1
        [[ "${recovery_item}" == 16 ]] || return 1
        xray_agent_backup_menu recovery
        return $?
    fi
    xray_agent_route_args "$@"
    menu
)
