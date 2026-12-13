#!/usr/bin/env bash
# Public front door for IT-ILMS on a small VPS. The application itself keeps running on
# your own computer; this VPS only holds the domain, the HTTPS certificate and a
# WireGuard tunnel to that computer. No IT-ILMS code is installed here.
#
#   sudo DOMAIN=example.com LETSENCRYPT_EMAIL=you@example.com bash vps-tunnel-ubuntu.sh
#
# What it does (safe to run again):
#   1. installs WireGuard, nginx, certbot, ufw
#   2. creates the tunnel  VPS 10.8.0.1  <->  your computer 10.8.0.2  and a ready-made
#      client file for your computer: /root/itilms-pc-tunnel.conf
#   3. forwards LiveKit media (7881/tcp, 7882/udp) from the VPS's public address into the tunnel
#   4. nginx: https://DOMAIN -> your computer (over the tunnel), with a Let's Encrypt certificate
#   5. firewall: ssh, 80, 443, and the WireGuard port
#
# Before running: the domain's A record must already point at this VPS's public IPv4.
# Hostinger's own firewall (hPanel > VPS > Firewall), if switched on, must allow
# 22, 80, 443 (TCP), 7881 (TCP), and 7882 and 51820 (UDP).
#
# Variables:  DOMAIN (required)  LETSENCRYPT_EMAIL (required)
#             WG_PORT=51820  PC_HTTP_PORT=8081  SKIP_DNS_CHECK=1

set -Eeuo pipefail
log()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "stopped at line $LINENO (command: $BASH_COMMAND)"' ERR

[[ $EUID -eq 0 ]] || die "Run with sudo."
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "Ubuntu only (found ${PRETTY_NAME:-unknown})."

DOMAIN="${DOMAIN:-}"; EMAIL="${LETSENCRYPT_EMAIL:-}"
[[ -n "$DOMAIN" && -n "$EMAIL" ]] || die "Usage: sudo DOMAIN=example.com LETSENCRYPT_EMAIL=you@example.com bash $0"
WG_PORT="${WG_PORT:-51820}"
PC_HTTP_PORT="${PC_HTTP_PORT:-8081}"
VPS_WG_IP=10.8.0.1
PC_WG_IP=10.8.0.2
export DEBIAN_FRONTEND=noninteractive

PUBLIC_IP="$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)"
[[ -n "$PUBLIC_IP" ]] || die "Cannot find this server's public IP (no internet?)."
if [[ "${SKIP_DNS_CHECK:-0}" != "1" ]]; then
  DNS_IP="$(getent ahostsv4 "$DOMAIN" | awk '{print $1; exit}' || true)"
  if [[ "$DNS_IP" != "$PUBLIC_IP" ]]; then
    die "$DOMAIN resolves to '${DNS_IP:-nothing}', but this server is $PUBLIC_IP. Fix the A record in Hostinger DNS, wait a few minutes, and re-run (or SKIP_DNS_CHECK=1)."
  fi
fi
WAN_IF="$(ip -4 route show default | awk '{print $5; exit}')"
[[ -n "$WAN_IF" ]] || die "Cannot find the network interface."
echo "Domain: $DOMAIN   VPS: $PUBLIC_IP ($WAN_IF)   Tunnel: $VPS_WG_IP <-> $PC_WG_IP"

# --------------------------------------------------------------------- packages
log "Installing packages"
apt-get update -y
apt-get install -y wireguard nginx certbot ufw curl iptables openssl ca-certificates
modprobe wireguard 2>/dev/null || warn "Could not load the wireguard kernel module (is this a container VPS?)"

echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-itilms.conf
sysctl -p /etc/sysctl.d/99-itilms.conf >/dev/null

# -------------------------------------------------------------------- WireGuard
log "Configuring the WireGuard tunnel"
umask 077
mkdir -p /etc/wireguard
CLIENT_CONF=/root/itilms-pc-tunnel.conf
if [[ -f /etc/wireguard/wg0.conf ]]; then
  warn "/etc/wireguard/wg0.conf already exists: keeping the existing keys and tunnel."
else
  srv_priv="$(wg genkey)"; srv_pub="$(printf '%s' "$srv_priv" | wg pubkey)"
  pc_priv="$(wg genkey)";  pc_pub="$(printf '%s' "$pc_priv" | wg pubkey)"
  cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = ${VPS_WG_IP}/24
ListenPort = ${WG_PORT}
PrivateKey = ${srv_priv}
# Let tunnel traffic through, and send LiveKit media arriving on the public address into the tunnel.
PostUp = iptables -I FORWARD 1 -i wg0 -j ACCEPT
PostUp = iptables -I FORWARD 1 -o wg0 -j ACCEPT
PostUp = iptables -t nat -A POSTROUTING -o wg0 -j MASQUERADE
PostUp = iptables -t nat -A PREROUTING -i ${WAN_IF} -p udp --dport 7882 -j DNAT --to-destination ${PC_WG_IP}:7882
PostUp = iptables -t nat -A PREROUTING -i ${WAN_IF} -p tcp --dport 7881 -j DNAT --to-destination ${PC_WG_IP}:7881
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT
PostDown = iptables -D FORWARD -o wg0 -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -o wg0 -j MASQUERADE
PostDown = iptables -t nat -D PREROUTING -i ${WAN_IF} -p udp --dport 7882 -j DNAT --to-destination ${PC_WG_IP}:7882
PostDown = iptables -t nat -D PREROUTING -i ${WAN_IF} -p tcp --dport 7881 -j DNAT --to-destination ${PC_WG_IP}:7881

[Peer]
# your computer
PublicKey = ${pc_pub}
AllowedIPs = ${PC_WG_IP}/32
EOF
  cat > "$CLIENT_CONF" <<EOF
[Interface]
PrivateKey = ${pc_priv}
Address = ${PC_WG_IP}/32

[Peer]
PublicKey = ${srv_pub}
Endpoint = ${PUBLIC_IP}:${WG_PORT}
# Only the VPS's tunnel address goes through the tunnel; your normal internet is untouched.
AllowedIPs = ${VPS_WG_IP}/32
PersistentKeepalive = 25
EOF
  chmod 600 /etc/wireguard/wg0.conf "$CLIENT_CONF"
fi
systemctl enable wg-quick@wg0 >/dev/null 2>&1
systemctl restart wg-quick@wg0
wg show wg0 | sed 's/^/   /' | grep -v -i 'private' || true

# ------------------------------------------------------------------------ nginx
log "Configuring nginx"
SSL_DIR=/etc/nginx/itilms-ssl
mkdir -p "$SSL_DIR" /var/www/certbot
if [[ ! -f "$SSL_DIR/temp.crt" ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 -keyout "$SSL_DIR/temp.key" -out "$SSL_DIR/temp.crt" \
    -subj "/CN=${DOMAIN}" -addext "subjectAltName=DNS:${DOMAIN}" 2>/dev/null
fi

write_nginx_conf() {  # write_nginx_conf CERT KEY
  cat > /etc/nginx/sites-available/itilms-front <<'NGINX'
map $http_upgrade $connection_upgrade { default upgrade; '' close; }

server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name @DOMAIN@;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://$host$request_uri; }
}

# Any other name pointing at this server gets nothing.
server {
    listen 80;
    listen [::]:80;
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name _;
    ssl_certificate     @CERT@;
    ssl_certificate_key @KEY@;
    return 444;
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name @DOMAIN@;

    ssl_certificate     @CERT@;
    ssl_certificate_key @KEY@;
    ssl_protocols       TLSv1.2 TLSv1.3;
    server_tokens off;
    client_max_body_size 210m;
    add_header X-Content-Type-Options nosniff always;
    add_header Strict-Transport-Security "max-age=31536000" always;

    # Everything goes to your computer through the tunnel. Its own nginx decides what is
    # reachable (/, /api/, /livekit/). If the computer or the tunnel is down: 502.
    location / {
        proxy_pass http://@PC_IP@:@PC_PORT@;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 3600s;
        proxy_request_buffering off;
    }
}
NGINX
  sed -i -e "s|@DOMAIN@|${DOMAIN}|g" -e "s|@CERT@|$1|g" -e "s|@KEY@|$2|g" \
         -e "s|@PC_IP@|${PC_WG_IP}|g" -e "s|@PC_PORT@|${PC_HTTP_PORT}|g" /etc/nginx/sites-available/itilms-front
}

write_nginx_conf "$SSL_DIR/temp.crt" "$SSL_DIR/temp.key"
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/itilms-front /etc/nginx/sites-enabled/itilms-front
nginx -t
systemctl enable nginx >/dev/null 2>&1
systemctl restart nginx

log "Requesting the Let's Encrypt certificate for $DOMAIN"
certbot certonly --webroot -w /var/www/certbot -d "$DOMAIN" \
  --non-interactive --agree-tos -m "$EMAIL" --keep-until-expiring
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
write_nginx_conf "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" "/etc/letsencrypt/live/${DOMAIN}/privkey.pem"
nginx -t
systemctl reload nginx

# --------------------------------------------------------------------- firewall
log "Configuring the firewall (ufw)"
SSH_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)"; SSH_PORT="${SSH_PORT:-22}"
ufw allow "${SSH_PORT}/tcp" >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw allow "${WG_PORT}/udp" >/dev/null
ufw --force enable >/dev/null
ufw status | sed 's/^/   /'

cat <<DONE

====================================================================
 The VPS side is ready.
--------------------------------------------------------------------
 Domain       : https://${DOMAIN}   (certificate: Let's Encrypt, renews itself)
 VPS address  : ${PUBLIC_IP}
 Tunnel file  : ${CLIENT_CONF}      (contains your computer's private key)

 On your Windows computer:
   1. Copy the tunnel file:      scp root@${PUBLIC_IP}:${CLIENT_CONF} .
      then delete it from the VPS:   shred -u ${CLIENT_CONF}
   2. Open PowerShell as Administrator in the repository and run:
        .\deploy\scripts\windows-tunnel.ps1 -Domain ${DOMAIN} -VpsIp ${PUBLIC_IP} -ConfPath .\itilms-pc-tunnel.conf
   3. Open https://${DOMAIN}

 Check from here once the PC is connected:
   sudo wg show            (a recent "latest handshake" means the tunnel is up)
   curl -s -o /dev/null -w '%{http_code}\n' http://${PC_WG_IP}:${PC_HTTP_PORT}/    (200)
====================================================================
DONE
