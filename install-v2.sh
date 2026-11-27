#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

if [ "$(id -u)" -ne 0 ]; then
    echo "Harap jalankan script ini sebagai root!"
    exit 1
fi

clear
echo "=========================================================="
echo "      SINGGAH VPN AUTO INSTALLER - UBUNTU 22.04 LTS       "
echo "=========================================================="
read -rp "Masukkan Domain Utama VPS (contoh: sg5.singgahvpn.web.id): " DOMAIN
read -rp "Masukkan Domain NS SlowDNS (contoh: ns-sg5.singgahvpn.web.id): " NS_DOMAIN

if [ -z "$DOMAIN" ] || [ -z "$NS_DOMAIN" ]; then
    echo "Domain utama dan Domain NS wajib diisi!"
    exit 1
fi

mkdir -p /etc/singgah /etc/xray /var/log/xray /etc/dnstt /etc/haproxy /etc/noobzvpns
echo "$DOMAIN" > /etc/singgah/domain
echo "$NS_DOMAIN" > /etc/singgah/nsdomain
touch /etc/singgah/accounts.db

# 1. Update Sistem & Install Dependensi
apt-get update -y
apt-get upgrade -y
apt-get install -y curl wget git jq unzip socat cron net-tools ufw lsof \
    python3 python3-pip dropbear openssl ca-certificates gnupg \
    iptables-persistent netfilter-persistent uuid-runtime

# 2. Optimasi Kernel (TCP BBR) & Swap 1GB
if ! grep -q "net.core.default_qdisc=fq" /etc/sysctl.conf; then
    cat << 'EOF' >> /etc/sysctl.conf
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.ip_forward=1
EOF
    sysctl -p || true
fi

if [ ! -f /swapfile ]; then
    fallocate -l 1G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=1024
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# 3. Konfigurasi Dropbear (Port 109 & 143)
cat << 'EOF' > /etc/default/dropbear
NO_START=0
DROPBEAR_PORT=143
DROPBEAR_EXTRA_ARGS="-p 109"
DROPBEAR_BANNER="/etc/issue.net"
DROPBEAR_RECEIVE_WINDOW=65536
EOF

echo "<b>Singgah VPN Server - High Speed Tunneling</b>" > /etc/issue.net
grep -qxF "/bin/false" /etc/shells || echo "/bin/false" >> /etc/shells
grep -qxF "/usr/sbin/nologin" /etc/shells || echo "/usr/sbin/nologin" >> /etc/shells
systemctl enable dropbear
systemctl restart dropbear

# 4. Install SSH WebSocket Proxy (Python Asyncio di Port 10015)
cat << 'EOF' > /usr/local/bin/ws-proxy.py
#!/usr/bin/env python3
import asyncio

LISTEN_HOST = '127.0.0.1'
LISTEN_PORT = 10015
TARGET_HOST = '127.0.0.1'
TARGET_PORT = 109

RESPONSE_101 = (
    b"HTTP/1.1 101 Switching Protocols\r\n"
    b"Upgrade: websocket\r\n"
    b"Connection: Upgrade\r\n\r\n"
)

async def pipe(reader, writer):
    try:
        while True:
            data = await reader.read(16384)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass

async def handle_client(client_reader, client_writer):
    try:
        initial = await asyncio.wait_for(client_reader.read(4096), timeout=10.0)
        if not initial:
            client_writer.close()
            return

        if initial.startswith((b"GET ", b"POST ", b"HEAD ", b"PUT ", b"DELETE ", b"OPTIONS ", b"PATCH ")):
            client_writer.write(RESPONSE_101)
            await client_writer.drain()

        target_reader, target_writer = await asyncio.open_connection(TARGET_HOST, TARGET_PORT)

        if not initial.startswith((b"GET ", b"POST ", b"HEAD ", b"PUT ", b"DELETE ", b"OPTIONS ", b"PATCH ")):
            target_writer.write(initial)
            await target_writer.drain()

        await asyncio.gather(
            pipe(client_reader, target_writer),
            pipe(target_reader, client_writer)
        )
    except Exception:
        try:
            client_writer.close()
        except Exception:
            pass

async def main():
    server = await asyncio.start_server(handle_client, LISTEN_HOST, LISTEN_PORT)
    async with server:
        await server.serve_forever()

if __name__ == '__main__':
    asyncio.run(main())
EOF
chmod +x /usr/local/bin/ws-proxy.py

cat << 'EOF' > /etc/systemd/system/ssh-ws.service
[Unit]
Description=Singgah SSH WebSocket Proxy
After=network.target dropbear.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/ws-proxy.py
Restart=always
RestartSec=2
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable ssh-ws
systemctl restart ssh-ws

# 5. Install Xray-Core + GeoIP/GeoSite Loyalsoldier
bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

mkdir -p /usr/local/share/xray /usr/local/bin /etc/xray /var/log/xray
wget -qO /usr/local/share/xray/geoip.dat https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat
wget -qO /usr/local/share/xray/geosite.dat https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat
cp -f /usr/local/share/xray/geoip.dat /usr/local/bin/geoip.dat
cp -f /usr/local/share/xray/geosite.dat /usr/local/bin/geosite.dat
cp -f /usr/local/share/xray/geoip.dat /etc/xray/geoip.dat
cp -f /usr/local/share/xray/geosite.dat /etc/xray/geosite.dat

touch /var/log/xray/access.log /var/log/xray/error.log
chmod -R 777 /var/log/xray

cat << 'EOF' > /etc/xray/config.json
{
  "log": {
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log",
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vmess-ws",
      "listen": "127.0.0.1",
      "port": 10001,
      "protocol": "vmess",
      "settings": { "clients": [] },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "/vmess" }
      }
    },
    {
      "tag": "vless-ws",
      "listen": "127.0.0.1",
      "port": 10002,
      "protocol": "vless",
      "settings": { "clients": [], "decryption": "none" },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "/vless" }
      }
    },
    {
      "tag": "trojan-ws",
      "listen": "127.0.0.1",
      "port": 10003,
      "protocol": "trojan",
      "settings": { "clients": [] },
      "streamSettings": {
        "network": "ws",
        "wsSettings": { "path": "/trojan" }
      }
    },
    {
      "tag": "vmess-grpc",
      "listen": "127.0.0.1",
      "port": 10004,
      "protocol": "vmess",
      "settings": { "clients": [] },
      "streamSettings": {
        "network": "grpc",
        "grpcSettings": { "serviceName": "vmess-grpc" }
      }
    },
    {
      "tag": "vless-grpc",
      "listen": "127.0.0.1",
      "port": 10005,
      "protocol": "vless",
      "settings": { "clients": [], "decryption": "none" },
      "streamSettings": {
        "network": "grpc",
        "grpcSettings": { "serviceName": "vless-grpc" }
      }
    },
    {
      "tag": "trojan-grpc",
      "listen": "127.0.0.1",
      "port": 10006,
      "protocol": "trojan",
      "settings": { "clients": [] },
      "streamSettings": {
        "network": "grpc",
        "grpcSettings": { "serviceName": "trojan-grpc" }
      }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "blocked" }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "blocked"
      }
    ]
  }
}
EOF

systemctl enable xray
systemctl restart xray

# 6. Install HAProxy & SSL Certificate (ACME + Fallback Self-Signed)
apt-get install -y haproxy
systemctl stop haproxy || true

curl -fsSL https://get.acme.sh | sh -s email="admin@${DOMAIN}" || true
if [ -f /root/.acme.sh/acme.sh ]; then
    /root/.acme.sh/acme.sh --set-default-ca --server letsencrypt || true
    if /root/.acme.sh/acme.sh --issue --standalone -d "$DOMAIN" --force; then
        /root/.acme.sh/acme.sh --install-cert -d "$DOMAIN" \
            --fullchain-file /etc/haproxy/fullchain.pem \
            --key-file /etc/haproxy/privkey.pem
        cat /etc/haproxy/fullchain.pem /etc/haproxy/privkey.pem > /etc/haproxy/hap.pem
    fi
fi

if [ ! -s /etc/haproxy/hap.pem ]; then
    openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
        -keyout /etc/haproxy/privkey.pem \
        -out /etc/haproxy/fullchain.pem \
        -subj "/CN=${DOMAIN}"
    cat /etc/haproxy/fullchain.pem /etc/haproxy/privkey.pem > /etc/haproxy/hap.pem
fi
chmod 600 /etc/haproxy/hap.pem

cat << 'EOF' > /etc/haproxy/haproxy.cfg
global
    log /dev/log local0
    log /dev/log local1 notice
    chroot /var/lib/haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin expose-fd listeners
    stats timeout 30s
    user haproxy
    group haproxy
    daemon
    tune.ssl.default-dh-param 2048

defaults
    log     global
    mode    http
    option  httplog
    option  dontlognull
    timeout connect 5s
    timeout client  300s
    timeout server  300s

frontend http_front
    bind *:80
    mode http
    acl is_vmess path_beg /vmess
    acl is_vless path_beg /vless
    acl is_trojan path_beg /trojan
    acl is_ws hdr(Upgrade) -i websocket

    use_backend be_vmess_ws if is_vmess
    use_backend be_vless_ws if is_vless
    use_backend be_trojan_ws if is_trojan
    use_backend be_ssh_ws if is_ws
    default_backend be_ssh_ws

frontend https_front
    bind *:443 ssl crt /etc/haproxy/hap.pem alpn h2,http/1.1
    mode http
    acl is_vmess_ws path_beg /vmess
    acl is_vless_ws path_beg /vless
    acl is_trojan_ws path_beg /trojan
    acl is_vmess_grpc path_beg /vmess-grpc
    acl is_vless_grpc path_beg /vless-grpc
    acl is_trojan_grpc path_beg /trojan-grpc
    acl is_ws hdr(Upgrade) -i websocket

    use_backend be_vmess_ws if is_vmess_ws
    use_backend be_vless_ws if is_vless_ws
    use_backend be_trojan_ws if is_trojan_ws
    use_backend be_vmess_grpc if is_vmess_grpc
    use_backend be_vless_grpc if is_vless_grpc
    use_backend be_trojan_grpc if is_trojan_grpc
    use_backend be_ssh_ws if is_ws
    default_backend be_ssh_ws

backend be_ssh_ws
    mode http
    server sshws 127.0.0.1:10015

backend be_vmess_ws
    mode http
    server vmessws 127.0.0.1:10001

backend be_vless_ws
    mode http
    server vlessws 127.0.0.1:10002

backend be_trojan_ws
    mode http
    server trojanws 127.0.0.1:10003

backend be_vmess_grpc
    mode http
    server vmessgrpc 127.0.0.1:10004 proto h2

backend be_vless_grpc
    mode http
    server vlessgrpc 127.0.0.1:10005 proto h2

backend be_trojan_grpc
    mode http
    server trojangrpc 127.0.0.1:10006 proto h2
EOF

systemctl enable haproxy
systemctl restart haproxy

# 7. Install DNSTT SlowDNS (UDP 53 -> 5300)
wget -qO /usr/local/bin/dnstt-server https://dnstt.network/dnstt-server-linux-amd64
chmod +x /usr/local/bin/dnstt-server

if [ ! -f /etc/dnstt/server.key ]; then
    /usr/local/bin/dnstt-server -gen-key -privkey-file /etc/dnstt/server.key -pubkey-file /etc/dnstt/server.pub
fi

cat << EOF > /etc/systemd/system/dnstt.service
[Unit]
Description=DNSTT SlowDNS Server
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/dnstt-server -udp :5300 -privkey-file /etc/dnstt/server.key ${NS_DOMAIN} 127.0.0.1:22
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

iptables -t nat -C PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5300 2>/dev/null || \
iptables -t nat -A PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5300
netfilter-persistent save || true

systemctl daemon-reload
systemctl enable dnstt
systemctl restart dnstt

# 8. Install NoobzVPNs (Port 8880)
wget -qO /usr/local/bin/noobzvpns https://github.com/noobz-id/noobzvpns/releases/latest/download/noobzvpns.linux-amd64 || true
if [ -s /usr/local/bin/noobzvpns ]; then
    chmod +x /usr/local/bin/noobzvpns
    cat << 'EOF' > /etc/noobzvpns/config.json
{
  "tcp_std": [8880],
  "tcp_ssl": [],
  "ssl_cert": "/etc/haproxy/fullchain.pem",
  "ssl_key": "/etc/haproxy/privkey.pem"
}
EOF
    cat << 'EOF' > /etc/systemd/system/noobzvpns.service
[Unit]
Description=NoobzVPNs Server
After=network.target

[Service]
Type=simple
WorkingDirectory=/etc/noobzvpns
ExecStart=/usr/local/bin/noobzvpns start-server
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable noobzvpns
    systemctl restart noobzvpns
fi

# 9. Buat CLI Script Integrasi Bot Telegram
cat << 'EOF' > /usr/local/sbin/addssh-bot
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
DOMAIN=$(cat /etc/singgah/domain)
NS_DOMAIN=$(cat /etc/singgah/nsdomain)
PUBKEY=$(cat /etc/dnstt/server.pub 2>/dev/null || echo "-")

USER="$1"
PASS="$2"
DAYS="$3"
IPLIMIT="${4:-2}"

if [ -z "$USER" ]; then
    read -rp "Username SSH: " USER
    read -rp "Password SSH: " PASS
    read -rp "Masa Aktif (hari): " DAYS
    read -rp "Limit IP: " IPLIMIT
fi

EXP=$(date -d "+${DAYS} days" +"%Y-%m-%d")
userdel -f "$USER" 2>/dev/null || true
useradd -e "$EXP" -s /bin/false -M "$USER"
echo "${USER}:${PASS}" | chpasswd

sed -i "/^ssh|${USER}|/d" /etc/singgah/accounts.db
echo "ssh|${USER}|${PASS}|${EXP}|${IPLIMIT}|0" >> /etc/singgah/accounts.db

cat << OUT
STATUS: SUCCESS
PROTOCOL: SSH
USERNAME: ${USER}
PASSWORD: ${PASS}
HOST: ${DOMAIN}
PORT_WS_HTTP: 80
PORT_WS_TLS: 443
PORT_DROPBEAR: 109, 143
SLOWDNS_NS: ${NS_DOMAIN}
SLOWDNS_KEY: ${PUBKEY}
LIMIT_IP: ${IPLIMIT}
EXPIRED: ${EXP}
OUT
EOF

cat << 'EOF' > /usr/local/sbin/addws-bot
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
DOMAIN=$(cat /etc/singgah/domain)

USER="$1"
DAYS="$2"
QUOTA="${3:-0}"
IPLIMIT="${4:-2}"

if [ -z "$USER" ]; then
    read -rp "Username VMESS: " USER
    read -rp "Masa Aktif (hari): " DAYS
    read -rp "Kuota (GB, 0=unlimited): " QUOTA
    read -rp "Limit IP: " IPLIMIT
fi

UUID=$(uuidgen)
EXP=$(date -d "+${DAYS} days" +"%Y-%m-%d")

jq --arg user "$USER" '
  (.inbounds[] | select(.tag == "vmess-ws" or .tag == "vmess-grpc") | .settings.clients) |= map(select(.email != $user))
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json

jq --arg user "$USER" --arg uuid "$UUID" '
  (.inbounds[] | select(.tag == "vmess-ws" or .tag == "vmess-grpc") | .settings.clients) += [{"id": $uuid, "alterId": 0, "email": $user}]
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json

systemctl restart xray

sed -i "/^vmess|${USER}|/d" /etc/singgah/accounts.db
echo "vmess|${USER}|${UUID}|${EXP}|${IPLIMIT}|${QUOTA}" >> /etc/singgah/accounts.db

JSON_TLS=$(cat << JEOF
{"v":"2","ps":"${USER}","add":"${DOMAIN}","port":"443","id":"${UUID}","aid":"0","net":"ws","path":"/vmess","type":"none","host":"${DOMAIN}","tls":"tls"}
JEOF
)
JSON_NTLS=$(cat << JEOF
{"v":"2","ps":"${USER}","add":"${DOMAIN}","port":"80","id":"${UUID}","aid":"0","net":"ws","path":"/vmess","type":"none","host":"${DOMAIN}","tls":"none"}
JEOF
)
JSON_GRPC=$(cat << JEOF
{"v":"2","ps":"${USER}","add":"${DOMAIN}","port":"443","id":"${UUID}","aid":"0","net":"grpc","path":"vmess-grpc","type":"gun","host":"${DOMAIN}","tls":"tls"}
JEOF
)

LINK_TLS="vmess://$(echo -n "$JSON_TLS" | base64 -w 0)"
LINK_NTLS="vmess://$(echo -n "$JSON_NTLS" | base64 -w 0)"
LINK_GRPC="vmess://$(echo -n "$JSON_GRPC" | base64 -w 0)"

cat << OUT
STATUS: SUCCESS
PROTOCOL: VMESS
USERNAME: ${USER}
UUID: ${UUID}
HOST: ${DOMAIN}
PATH_WS: /vmess
SERVICE_GRPC: vmess-grpc
LIMIT_IP: ${IPLIMIT}
QUOTA_GB: ${QUOTA}
EXPIRED: ${EXP}
LINK_TLS: ${LINK_TLS}
LINK_NTLS: ${LINK_NTLS}
LINK_GRPC: ${LINK_GRPC}
OUT
EOF

cat << 'EOF' > /usr/local/sbin/addvless-bot
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
DOMAIN=$(cat /etc/singgah/domain)

USER="$1"
DAYS="$2"
QUOTA="${3:-0}"
IPLIMIT="${4:-2}"

if [ -z "$USER" ]; then
    read -rp "Username VLESS: " USER
    read -rp "Masa Aktif (hari): " DAYS
    read -rp "Kuota (GB, 0=unlimited): " QUOTA
    read -rp "Limit IP: " IPLIMIT
fi

UUID=$(uuidgen)
EXP=$(date -d "+${DAYS} days" +"%Y-%m-%d")

jq --arg user "$USER" '
  (.inbounds[] | select(.tag == "vless-ws" or .tag == "vless-grpc") | .settings.clients) |= map(select(.email != $user))
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json

jq --arg user "$USER" --arg uuid "$UUID" '
  (.inbounds[] | select(.tag == "vless-ws" or .tag == "vless-grpc") | .settings.clients) += [{"id": $uuid, "email": $user}]
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json

systemctl restart xray

sed -i "/^vless|${USER}|/d" /etc/singgah/accounts.db
echo "vless|${USER}|${UUID}|${EXP}|${IPLIMIT}|${QUOTA}" >> /etc/singgah/accounts.db

LINK_TLS="vless://${UUID}@${DOMAIN}:443?path=%2Fvless&security=tls&encryption=none&host=${DOMAIN}&type=ws&sni=${DOMAIN}#${USER}"
LINK_NTLS="vless://${UUID}@${DOMAIN}:80?path=%2Fvless&security=none&encryption=none&host=${DOMAIN}&type=ws#${USER}"
LINK_GRPC="vless://${UUID}@${DOMAIN}:443?mode=gun&security=tls&encryption=none&type=grpc&serviceName=vless-grpc&sni=${DOMAIN}#${USER}"

cat << OUT
STATUS: SUCCESS
PROTOCOL: VLESS
USERNAME: ${USER}
UUID: ${UUID}
HOST: ${DOMAIN}
PATH_WS: /vless
SERVICE_GRPC: vless-grpc
LIMIT_IP: ${IPLIMIT}
QUOTA_GB: ${QUOTA}
EXPIRED: ${EXP}
LINK_TLS: ${LINK_TLS}
LINK_NTLS: ${LINK_NTLS}
LINK_GRPC: ${LINK_GRPC}
OUT
EOF

cat << 'EOF' > /usr/local/sbin/addtr-bot
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
DOMAIN=$(cat /etc/singgah/domain)

USER="$1"
DAYS="$2"
QUOTA="${3:-0}"
IPLIMIT="${4:-2}"

if [ -z "$USER" ]; then
    read -rp "Username TROJAN: " USER
    read -rp "Masa Aktif (hari): " DAYS
    read -rp "Kuota (GB, 0=unlimited): " QUOTA
    read -rp "Limit IP: " IPLIMIT
fi

UUID=$(uuidgen)
EXP=$(date -d "+${DAYS} days" +"%Y-%m-%d")

jq --arg user "$USER" '
  (.inbounds[] | select(.tag == "trojan-ws" or .tag == "trojan-grpc") | .settings.clients) |= map(select(.email != $user))
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json

jq --arg user "$USER" --arg pass "$UUID" '
  (.inbounds[] | select(.tag == "trojan-ws" or .tag == "trojan-grpc") | .settings.clients) += [{"password": $pass, "email": $user}]
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json

systemctl restart xray

sed -i "/^trojan|${USER}|/d" /etc/singgah/accounts.db
echo "trojan|${USER}|${UUID}|${EXP}|${IPLIMIT}|${QUOTA}" >> /etc/singgah/accounts.db

LINK_TLS="trojan://${UUID}@${DOMAIN}:443?path=%2Ftrojan&security=tls&host=${DOMAIN}&type=ws&sni=${DOMAIN}#${USER}"
LINK_NTLS="trojan://${UUID}@${DOMAIN}:80?path=%2Ftrojan&security=none&host=${DOMAIN}&type=ws#${USER}"
LINK_GRPC="trojan://${UUID}@${DOMAIN}:443?mode=gun&security=tls&type=grpc&serviceName=trojan-grpc&sni=${DOMAIN}#${USER}"

cat << OUT
STATUS: SUCCESS
PROTOCOL: TROJAN
USERNAME: ${USER}
PASSWORD: ${UUID}
HOST: ${DOMAIN}
PATH_WS: /trojan
SERVICE_GRPC: trojan-grpc
LIMIT_IP: ${IPLIMIT}
QUOTA_GB: ${QUOTA}
EXPIRED: ${EXP}
LINK_TLS: ${LINK_TLS}
LINK_NTLS: ${LINK_NTLS}
LINK_GRPC: ${LINK_GRPC}
OUT
EOF

cat << 'EOF' > /usr/local/sbin/addnoobz-bot
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
DOMAIN=$(cat /etc/singgah/domain)

USER="$1"
PASS="$2"
DAYS="$3"

if [ -z "$USER" ]; then
    read -rp "Username NoobzVPNs: " USER
    read -rp "Password NoobzVPNs: " PASS
    read -rp "Masa Aktif (hari): " DAYS
fi

EXP=$(date -d "+${DAYS} days" +"%Y-%m-%d")
noobzvpns --add-user "$USER" "$PASS" 2>/dev/null || true

sed -i "/^noobz|${USER}|/d" /etc/singgah/accounts.db
echo "noobz|${USER}|${PASS}|${EXP}|2|0" >> /etc/singgah/accounts.db

cat << OUT
STATUS: SUCCESS
PROTOCOL: NOOBZVPNS
USERNAME: ${USER}
PASSWORD: ${PASS}
HOST: ${DOMAIN}
PORT: 8880
EXPIRED: ${EXP}
OUT
EOF

cat << 'EOF' > /usr/local/sbin/delssh
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
USER="$1"
[ -z "$USER" ] && read -rp "Username SSH yang dihapus: " USER
userdel -f "$USER" 2>/dev/null || true
sed -i "/^ssh|${USER}|/d" /etc/singgah/accounts.db
echo "STATUS: DELETED | SSH: ${USER}"
EOF

cat << 'EOF' > /usr/local/sbin/delws
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
USER="$1"
[ -z "$USER" ] && read -rp "Username VMESS yang dihapus: " USER
jq --arg user "$USER" '
  (.inbounds[] | select(.tag == "vmess-ws" or .tag == "vmess-grpc") | .settings.clients) |= map(select(.email != $user))
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json
systemctl restart xray
sed -i "/^vmess|${USER}|/d" /etc/singgah/accounts.db
echo "STATUS: DELETED | VMESS: ${USER}"
EOF

cat << 'EOF' > /usr/local/sbin/delvless
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
USER="$1"
[ -z "$USER" ] && read -rp "Username VLESS yang dihapus: " USER
jq --arg user "$USER" '
  (.inbounds[] | select(.tag == "vless-ws" or .tag == "vless-grpc") | .settings.clients) |= map(select(.email != $user))
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json
systemctl restart xray
sed -i "/^vless|${USER}|/d" /etc/singgah/accounts.db
echo "STATUS: DELETED | VLESS: ${USER}"
EOF

cat << 'EOF' > /usr/local/sbin/deltr
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
USER="$1"
[ -z "$USER" ] && read -rp "Username TROJAN yang dihapus: " USER
jq --arg user "$USER" '
  (.inbounds[] | select(.tag == "trojan-ws" or .tag == "trojan-grpc") | .settings.clients) |= map(select(.email != $user))
' /etc/xray/config.json > /tmp/xray.tmp && mv /tmp/xray.tmp /etc/xray/config.json
systemctl restart xray
sed -i "/^trojan|${USER}|/d" /etc/singgah/accounts.db
echo "STATUS: DELETED | TROJAN: ${USER}"
EOF

cat << 'EOF' > /usr/local/sbin/delnoobz
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
USER="$1"
[ -z "$USER" ] && read -rp "Username NoobzVPNs yang dihapus: " USER
noobzvpns --remove-user "$USER" 2>/dev/null || true
sed -i "/^noobz|${USER}|/d" /etc/singgah/accounts.db
echo "STATUS: DELETED | NOOBZVPNS: ${USER}"
EOF

cat << 'EOF' > /usr/local/sbin/xp
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
TODAY=$(date +"%Y-%m-%d")
[ ! -f /etc/singgah/accounts.db ] && exit 0

while IFS='|' read -r PROTO USER SECRET EXP IPLIMIT QUOTA; do
    [ -z "$USER" ] && continue
    if [[ "$TODAY" > "$EXP" || "$TODAY" == "$EXP" ]]; then
        case "$PROTO" in
            ssh) delssh "$USER" >/dev/null ;;
            vmess) delws "$USER" >/dev/null ;;
            vless) delvless "$USER" >/dev/null ;;
            trojan) deltr "$USER" >/dev/null ;;
            noobz) delnoobz "$USER" >/dev/null ;;
        esac
    fi
done < /etc/singgah/accounts.db
EOF

cat << 'EOF' > /usr/local/sbin/menu
#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
clear
DOMAIN=$(cat /etc/singgah/domain)
NS_DOMAIN=$(cat /etc/singgah/nsdomain)
PUBKEY=$(cat /etc/dnstt/server.pub 2>/dev/null || echo "-")

check_svc() {
    systemctl is-active --quiet "$1" && echo -e "\e[32mRUNNING\e[0m" || echo -e "\e[31mSTOPPED\e[0m"
}

echo "=========================================================="
echo "               SINGGAH VPN SERVER DASHBOARD               "
echo "=========================================================="
echo " Domain       : $DOMAIN"
echo " SlowDNS NS   : $NS_DOMAIN"
echo " SlowDNS Key  : $PUBKEY"
echo "----------------------------------------------------------"
echo -e " HAProxy      : $(check_svc haproxy) | Xray      : $(check_svc xray)"
echo -e " SSH-WS       : $(check_svc ssh-ws) | Dropbear  : $(check_svc dropbear)"
echo -e " SlowDNS      : $(check_svc dnstt) | NoobzVPNs : $(check_svc noobzvpns)"
echo "=========================================================="
echo " [1] Buat Akun SSH WS        [6] Hapus Akun SSH"
echo " [2] Buat Akun VMESS         [7] Hapus Akun VMESS"
echo " [3] Buat Akun VLESS         [8] Hapus Akun VLESS"
echo " [4] Buat Akun TROJAN        [9] Hapus Akun TROJAN"
echo " [5] Buat Akun NoobzVPNs     [10] Hapus Akun NoobzVPNs"
echo " [11] List Semua Akun Aktif  [12] Bersihkan Akun Expired"
echo " [0] Keluar"
echo "=========================================================="
read -rp "Pilih menu [0-12]: " OPT
case "$OPT" in
    1) addssh-bot ;;
    2) addws-bot ;;
    3) addvless-bot ;;
    4) addtr-bot ;;
    5) addnoobz-bot ;;
    6) delssh ;;
    7) delws ;;
    8) delvless ;;
    9) deltr ;;
    10) delnoobz ;;
    11) column -t -s '|' /etc/singgah/accounts.db ;;
    12) xp && echo "Pembersihan selesai." ;;
    0) exit 0 ;;
esac
EOF

chmod +x /usr/local/sbin/{addssh-bot,addws-bot,addvless-bot,addtr-bot,addnoobz-bot,delssh,delws,delvless,deltr,delnoobz,xp,menu}

for cmd in addssh-bot addws-bot addvless-bot addtr-bot addnoobz-bot delssh delws delvless deltr delnoobz xp menu; do
    ln -sf "/usr/local/sbin/${cmd}" "/usr/bin/${cmd}"
done

# 10. Setup Cronjob Pembersih Expired (Setiap Jam 00:00 WIB)
echo "0 0 * * * root /usr/local/sbin/xp >/dev/null 2>&1" > /etc/cron.d/singgah-xp
systemctl restart cron

# 11. Konfigurasi Firewall UFW
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 109/tcp
ufw allow 143/tcp
ufw allow 8880/tcp
ufw allow 53/udp
ufw allow 5300/udp
ufw --force enable

clear
echo "=========================================================="
echo "            INSTALASI SINGGAH VPN SELESAI!                "
echo "=========================================================="
echo " Domain Utama  : $DOMAIN"
echo " SlowDNS NS    : $NS_DOMAIN"
echo " SlowDNS Key   : $(cat /etc/dnstt/server.pub)"
echo "----------------------------------------------------------"
echo " Ketik 'menu' untuk membuka panel manajemen di terminal."
echo "=========================================================="
