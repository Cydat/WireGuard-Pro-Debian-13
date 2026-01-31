#!/bin/bash

# 1. 环境准备：安装必要软件包
apt update && apt upgrade -y
apt install -y wireguard qrencode curl nftables iptables systemd-resolved bc iproute2

# 2. 增强型公网 IPv4 获取逻辑 (解决 Endpoint 获取不全问题)
echo "正在获取公网 IP..."
get_ip() {
    SERVER_IPv4=$(curl -s4 --connect-timeout 5 http://v4.ipv6-test.com/api/myip.php || \
                  curl -s4 --connect-timeout 5 http://api.ipify.org || \
                  curl -s4 --connect-timeout 5 http://ifconfig.me)
                  
    # 如果外部 API 均失败，尝试从本地网卡提取非私有 IP
    if [ -z "$SERVER_IPv4" ]; then
        SERVER_IPv4=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | \
        grep -vE '^(127\.|10\.|172\.(1[6-9]|2[0-9]|3[1-2])\.|192\.168\.)' | head -n1)
    fi
}
get_ip

if [ -z "$SERVER_IPv4" ]; then
    echo -e "\033[0;31m[警告] 无法自动获取 IP，请在 client.conf 中手动填写。\033[0m"
    SERVER_IPv4="YOUR_SERVER_IP"
fi

# 自动识别出口网卡
ETH_NAME=$(ip route get 8.8.8.8 | awk -- '{printf $5}')
WG_CONF="/etc/wireguard/wg0.conf"
MONITOR_PATH="/usr/local/bin/wg-monitor"

# 3. 开启内核转发
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-wireguard.conf
echo "net.ipv6.conf.all.forwarding=1" >> /etc/sysctl.d/99-wireguard.conf
sysctl --system

# 4. 生成密钥对与预共享密钥
mkdir -p /etc/wireguard && chmod 700 /etc/wireguard
SERVER_PRIV=$(wg genkey); SERVER_PUB=$(echo "$SERVER_PRIV" | wg pubkey)
CLIENT_PRIV=$(wg genkey); CLIENT_PUB=$(echo "$CLIENT_PRIV" | wg pubkey)
PSK=$(wg genpsk)

# 5. 生成服务端配置文件 (包含 MTU 1280 与 TCPMSS 锁定)
cat > $WG_CONF <<EOF
[Interface]
PrivateKey = $SERVER_PRIV
Address = 10.0.8.1/24, fd04:df36:422d::1/64
ListenPort = 50814
MTU = 1280
SaveConfig = true

# 转发规则与 MSS 锁定 (解决 Windows 端访问 Google 超时问题)
PostUp = nft add table ip nat; nft add chain ip nat postrouting { type nat hook postrouting priority 100 \; }; nft add rule ip nat postrouting oifname "$ETH_NAME" masquerade; iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PreDown = nft delete table ip nat; iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu

[Peer]
PublicKey = $CLIENT_PUB
PresharedKey = $PSK
AllowedIPs = 10.0.8.2/32, fd04:df36:422d::2/128
EOF
chmod 600 $WG_CONF

# 6. 写入自动监控脚本
cat > $MONITOR_PATH <<'EOF'
#!/bin/bash
BLUE='\033[0;34m'; GREEN='\033[0;32m'; RED='\033[0;31m'; NC='\033[0m'
format_bytes() {
    local bytes=$1
    if [ "$bytes" -lt 1024 ]; then echo "${bytes} B"
    elif [ "$bytes" -lt 1048576 ]; then echo "$(bc -l <<< "scale=2; $bytes/1024") KiB"
    elif [ "$bytes" -lt 1073741824 ]; then echo "$(bc -l <<< "scale=2; $bytes/1048576") MiB"
    else echo "$(bc -l <<< "scale=2; $bytes/1073741824") GiB"; fi
}
echo -e "${BLUE}--- WireGuard 实时监控 (wg0) ---${NC}"
if ! ip link show wg0 > /dev/null 2>&1; then
    echo -e "${RED}接口状态: 未启动${NC}"; exit
fi
wg show wg0 dump | tail -n +2 | while read -r line; do
    PK=$(echo "$line" | awk '{print $1}'); HS=$(echo "$line" | awk '{print $5}')
    RX=$(echo "$line" | awk '{print $6}'); TX=$(echo "$line" | awk '{print $7}')
    [ "$HS" -eq 0 ] && HT="从未连接" || HT=$(date -d "@$HS" "+%m-%d %H:%M:%S")
    echo -e "用户: ${GREEN}${PK:0:8}...${NC} | 握手: ${HT} | 下载: $(format_bytes $RX) | 上传: $(format_bytes $TX)"
done
EOF
chmod +x $MONITOR_PATH

# 7. 设置 SSH 登录自动执行监控
if ! grep -q "wg-monitor" /root/.bashrc; then
    echo -e "\n# 登录自动显示 WireGuard 状态\n[[ -f $MONITOR_PATH ]] && $MONITOR_PATH" >> /root/.bashrc
fi

# 8. 启动服务并生成客户端配置
systemctl enable wg-quick@wg0
systemctl restart wg-quick@wg0

cat > /root/client.conf <<EOF
[Interface]
PrivateKey = $CLIENT_PRIV
Address = 10.0.8.2/32
DNS = 1.1.1.1
MTU = 1280

[Peer]
PublicKey = $SERVER_PUB
PresharedKey = $PSK
Endpoint = $SERVER_IPv4:50814
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

# 9. 完结提示与 QR 码展示
clear
echo -e "${GREEN}部署完成！${NC}"
echo -e "服务器 IP: $SERVER_IPv4"
echo -e "客户端配置路径: /root/client.conf"
echo -e "\n--- 手机端扫描二维码 ---"
qrencode -t ansiutf8 < /root/client.conf
echo -e "\n${BLUE}提示：下次登录 SSH 时会自动显示监控。${NC}"
