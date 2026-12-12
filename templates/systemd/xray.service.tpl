[Unit]
Description=Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
User=root
Environment=GODEBUG=multipathtcp=0
Nice=-20
${XRAY_SERVICE_EXEC_START_PRE}
ExecStart=${XRAY_SERVICE_EXEC_START}
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
