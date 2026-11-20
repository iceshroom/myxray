#!/bin/bash
#===============================================================================
# Xray + IPv6 自动更换 一键部署脚本 (动态获取 IPv6)
# 功能：安装Xray (VLESS+REALITY) + 部署流量监控服务 + 生成客户端TUN配置
# 适用系统：Ubuntu / Debian
# 运行方式：sudo bash deploy.sh
#===============================================================================

set -e

# --- 颜色 ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m'

# --- 可配置参数 (可根据需要修改) ---
GITHUB_REPO="iceshroom/myxray"            # 你的GitHub仓库
PYTHON_SCRIPT_NAME="ip_rotator.py"              # Python脚本文件名
XRAY_PORT=443                                   # Xray监听端口
REALITY_DEST="console.vultr.com:443"            # Reality伪装目标
SERVER_NAME="console.vultr.com" # SNI列表
SERVERS_JSON='["console.vultr.com"]'
SHORT_ID=""                                     # 留空自动生成
CLIENT_CONFIG_PATH="$HOME/myxray/client-config.json"          # 客户端配置输出路径


#!/bin/bash

# 展开 IPv6 地址为 8 组四位十六进制数（小写）
expand_ipv6() {
    local addr="$1"
    addr="${addr%/*}"          # 去掉前缀长度
    addr="${addr%\%*}"         # 去掉 zone 标识（如有）
    local parts=()
    local expanded=()

    if [[ "$addr" == *::* ]]; then
        IFS=: read -ra parts <<< "$addr"
        # 收集非空部分
        local nonempty=()
        for p in "${parts[@]}"; do
            [[ -n "$p" ]] && nonempty+=("$p")
        done
        local count=${#nonempty[@]}
        local missing=$((8 - count))
        # 按顺序填充
        for p in "${parts[@]}"; do
            if [[ -z "$p" ]]; then
                for ((j=0; j<missing; j++)); do
                    expanded+=("0000")
                done
            else
                printf -v p "%04s" "$p"
                expanded+=("${p// /0}")
            fi
        done
    else
        IFS=: read -ra parts <<< "$addr"
        for p in "${parts[@]}"; do
            printf -v p "%04s" "$p"
            expanded+=("${p// /0}")
        done
        # 补齐到 8 组（理论上无 :: 时应有 8 组）
        while [[ ${#expanded[@]} -lt 8 ]]; do
            expanded+=("0000")
        done
    fi
    echo "${expanded[@]}"
}

# 压缩 8 组 IPv6 地址（小写）为标准紧凑形式
compress_ipv6_groups() {
    local groups=("$@")
    local max_start=-1 max_len=0
    local cur_start=-1 cur_len=0

    # 寻找最长连续零组
    for i in "${!groups[@]}"; do
        if [[ "${groups[i]}" == "0000" ]]; then
            if [[ $cur_start -eq -1 ]]; then
                cur_start=$i
                cur_len=1
            else
                ((cur_len++))
            fi
        else
            if [[ $cur_len -gt $max_len ]]; then
                max_len=$cur_len
                max_start=$cur_start
            fi
            cur_start=-1
            cur_len=0
        fi
    done
    if [[ $cur_len -gt $max_len ]]; then
        max_len=$cur_len
        max_start=$cur_start
    fi

    local result=()
    if [[ $max_len -ge 2 ]]; then
        for ((i=0; i<${#groups[@]}; i++)); do
            if [[ $i -eq $max_start ]]; then
                result+=("")
                i=$((i + max_len - 1))
            else
                local trimmed="${groups[i]#${groups[i]%%[!0]*}}"
                [[ -z "$trimmed" ]] && trimmed="0"
                result+=("$trimmed")
            fi
        done
    else
        for g in "${groups[@]}"; do
            local trimmed="${g#${g%%[!0]*}}"
            [[ -z "$trimmed" ]] && trimmed="0"
            result+=("$trimmed")
        done
    fi

    local output
    output=$(IFS=:; echo "${result[*]}")
    # 处理开头或结尾的空段（生成 ::）
    [[ "${result[0]}" == "" ]] && output=":$output"
    [[ "${result[-1]}" == "" ]] && output="$output:"
    echo "$output"
}

# 主函数：输入 IPv6 地址，输出 /64 网络 CIDR
ipv6_to_cidr64() {
    local input="$1"
    # 展开为完整 8 组
    local expanded=($(expand_ipv6 "$input"))
    # 取前 4 组（64 位），后 4 组置零
    local prefix_groups=("${expanded[@]:0:4}")
    local all_groups=("${prefix_groups[@]}" "0000" "0000" "0000" "0000")
    # 压缩并输出
    local compressed=$(compress_ipv6_groups "${all_groups[@]}")
    echo "${compressed}/64"
}


# --- 检查root ---
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}错误：此脚本必须以root权限运行！${NC}" 
   exit 1
fi

# --- 获取网络信息 ---
DEFAULT_IFACE=$(ip route | grep default | awk '{print $5}' | head -n1)
if [[ -z "$DEFAULT_IFACE" ]]; then
    echo -e "${RED}无法获取默认网卡，请手动设置 INTERFACE 变量。${NC}"
    exit 1
fi
echo -e "${GREEN}默认网卡: $DEFAULT_IFACE${NC}"

# 获取第一个 scope global 的 IPv6 地址（公网IPv6）
IPV6_ADDR=$(ip -6 addr show dev "$DEFAULT_IFACE" | grep -E "inet6.*scope global" | awk '{print $2}' | cut -d'/' -f1 | head -n1)
if [[ -z "$IPV6_ADDR" ]]; then
    echo -e "${RED}错误：未找到公网 IPv6 地址，请确认网卡已配置 IPv6。${NC}"
    exit 1
fi
SERVERIPV6_CIDR=$(ipv6_to_cidr64 $IPV6_ADDR)
echo -e "${GREEN}当前 IPv6 地址: $IPV6_ADDR${NC}"
echo -e "${GREEN}当前 IPv6 CIDR: $SERVERIPV6_CIDR${NC}"

# 提取 /64 前缀（去掉最后一段，末尾加 ::）
IPV6_PREFIX=$(echo "$IPV6_ADDR" | sed 's/:[^:]*$//')":"
echo -e "${GREEN}IPv6 前缀: ${IPV6_PREFIX}${NC}"

# --- 1. 更新系统并安装依赖 ---
echo -e "${GREEN}>>> 更新系统并安装依赖...${NC}"
apt update -y && apt upgrade -y
apt install -y curl wget unzip python3 python3-pip git jq

# --- 2. 安装 Xray-core ---
echo -e "${GREEN}>>> 安装 Xray-core...${NC}"
bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

# --- 3. 生成 UUID 和 Reality 密钥 ---
echo -e "${GREEN}>>> 生成 UUID 和 Reality 密钥...${NC}"
UUID=$(/usr/local/bin/xray uuid)
KEYS=$(/usr/local/bin/xray x25519)
PRIVATE_KEY=$(echo "$KEYS" | head -n1 | awk '{print $2}')
PUBLIC_KEY=$(echo "$KEYS" | tail -n2 | head -n1 | awk '{print $3}')
if [[ -z "$SHORT_ID" ]]; then
    SHORT_ID=$(openssl rand -hex 8)
fi

# 执行命令并捕获完整输出（请将 ... 替换为实际参数）
output=$(xray vlessenc)

# 提取 ML-KEM-768 的解密密钥
decryption_key=$(echo "$output" | awk '/Authentication: ML-KEM-768, Post-Quantum/{p=1} p && /^"decryption":/{gsub(/^"decryption": "/,""); gsub(/"$/,""); print; exit}')

# 提取 ML-KEM-768 的加密密钥
encryption_key=$(echo "$output" | awk '/Authentication: ML-KEM-768, Post-Quantum/{p=1} p && /^"encryption":/{gsub(/^"encryption": "/,""); gsub(/"$/,""); print; exit}')

# 查看结果
echo -e "${YELLOW}UUID: $UUID${NC}"
echo -e "${YELLOW}Reality Private Key: $PRIVATE_KEY${NC}"
echo -e "${YELLOW}Reality Public Key: $PUBLIC_KEY${NC}"
echo -e "${YELLOW}Vless Decryption: $decryption_key${NC}"
echo -e "${YELLOW}Vless Encryption: $encryption_key${NC}"
echo -e "${YELLOW}Short ID: $SHORT_ID${NC}"

# --- 4. 配置 Xray 服务端 (VLESS+REALITY) ---
echo -e "${GREEN}>>> 配置 Xray 服务端...${NC}"
cat > /usr/local/etc/xray/config.json << EOF
{
  	"log": { "loglevel": "warning" },
	"api": {
		"tag": "api",
		"listen": "127.0.0.1:8081",
		"services": [
			"HandlerService",
			"LoggerService",
			"StatsService",
			"RoutingService"
		]
	},
	"inbounds": [
		{
			"listen": "0.0.0.0",
			"port": $XRAY_PORT,
			"protocol": "vless",
			"users": [
				{
					"id": "$UUID",
					"flow": "xtls-rprx-vision",
					"level": 0
				}
			],
			"settings": {
				"clients": [ { "id": "$UUID", "flow": "xtls-rprx-vision" } ],
				"decryption": "$decryption_key"
			},
			"streamSettings": {
				"network": "xhttp",
				"xhttpSettings": {
					"path": "/"
				},
				"security": "reality",
				"realitySettings": {
					"show": false,
					"target": "$REALITY_DEST",
					"xver": 0,
					"serverNames": $SERVERS_JSON,
					"privateKey": "$PRIVATE_KEY",
					"shortIds": ["$SHORT_ID"]
				}
			}
		}
	],
	"outbounds": [
		{
			"tag": "direct",
			"protocol": "freedom",
			"settings": { "domainStrategy": "UseIPv6" }
		},
		{
			"tag": "block",
			"protocol": "blackhole",
			"settings": {}
		}
	],
	"routing": {
		"rules": [
			{ "ip": ["geoip:private"], "outboundTag": "block" }
		]
	},
	"stats": {},
	"policy": {
		"levels": { "0": { "statsUserUplink": true, "statsUserDownlink": true } },
		"system": { "statsInboundUplink": true, "statsInboundDownlink": true }
	}
}
EOF

# --- 5. 配置 systemd 服务 ---
echo -e "${GREEN}>>> 配置 systemd 服务...${NC}"
cat > /etc/systemd/system/ip-rotator.service << EOF
[Unit]
Description=Xray IPv6 Rotator Service
After=network.target xray.service
Requires=xray.service

[Service]
Type=simple
User=root
WorkingDirectory=/root/myxray
ExecStart=/usr/bin/python3 /root/myxray/$PYTHON_SCRIPT_NAME
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable ip-rotator.service
systemctl start ip-rotator.service
systemctl restart xray

# --- 7. 生成客户端 TUN 配置 (config.json) ---
echo -e "${GREEN}>>> 生成客户端配置文件: $CLIENT_CONFIG_PATH${NC}"
# 获取公网IPv4
SERVER_IP=$(ip -4 -o addr show $(ip -4 route show default | awk 'NR==1{print $5}') | awk '{print $4}' | cut -d/ -f1)  


cat > "$CLIENT_CONFIG_PATH" << EOF
{
	"log": { "loglevel": "info" },
	"inbounds": [
		{
			"protocol": "tun",
			"settings": {
				"name": "xray0",
				"mtu": 1500,
				"gateway": ["10.0.0.1/16", "fc00::1/64"],
				"dns": [
					"2001:4860:4860:0:0:0:0:8888",
					"2001:4860:4860:0:0:0:0:8844",
					"1.1.1.1", 
					"8.8.8.8"
				],
				"userLevel": 0,
				"autoSystemRoutingTable": ["0.0.0.0/0", "::/0"],
				"autoOutboundsInterface": "enp3s0"
			},
			"sniffing": {
				"enabled": true,
				"destOverride": ["http", "tls", "fakedns"]
			}
		}
  	],
  	"outbounds": [
		{
			"tag": "proxy",
			"protocol": "vless",
			"settings": {
				"address": "$SERVER_IP",
				"port": $XRAY_PORT,
				"id": "$UUID",
				"encryption": "$encryption_key",
				"flow": "xtls-rprx-vision",
				"level": 0
			},
			"streamSettings": {
				"network": "xhttp",
				"xhttpSettings": {
					"path": "/"
				},
				"security": "reality",
				"realitySettings": {
					"serverName": "$SERVER_NAME",
					"fingerprint": "chrome",
					"publicKey": "$PUBLIC_KEY",
					"shortId": "$SHORT_ID"
				}
			}
		},
		{
			"tag": "direct",
			"protocol": "freedom",
			"settings": {}
		},
		{
			"tag": "block",
			"protocol": "blackhole",
			"settings": {
				"response": {
					"type": "none"
				}
      		}
    	}
  	],
  	"routing": {
		"rules": [
			{
				"outboundTag": "direct",
				"ip": ["geoip:private", "$SERVER_IP"],
				"domain": ["api.deepseek.com", "deepseek.com", "chat.deepseek.com", "platform.deepseek.com"]
			},
			{
				"outboundTag": "block",
				"domain": ["geosite:category-ads"]
			}
		]
	}
}
EOF

ufw allow $XRAY_PORT

# --- 9. 输出客户端配置信息 ---
echo -e "\n${GREEN}========== 部署完成！客户端配置 ==========${NC}"
echo -e "服务端地址: $SERVER_IP"
echo -e "端口: $XRAY_PORT"
echo -e "UUID: $UUID"
echo -e "Flow: xtls-rprx-vision"
echo -e "公钥: $PUBLIC_KEY"
echo -e "Short ID: $SHORT_ID"
echo -e "SNI: $SERVER_NAME"
echo -e "\n${YELLOW}客户端配置文件已生成: $CLIENT_CONFIG_PATH${NC}"
echo -e "${YELLOW}可直接复制该文件到客户端 Xray 目录使用。${NC}"
echo -e "\n${GREEN}监控服务状态：${NC}"
systemctl status ip-rotator --no-pager --lines=0

echo -e "\n${GREEN}部署完毕！${NC}"