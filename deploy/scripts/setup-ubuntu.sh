#!/usr/bin/env bash
# IT-ILMS one-shot installer for Ubuntu 22.04 / 24.04.
#
#   sudo bash deploy/scripts/setup-ubuntu.sh
#
# What it does, in order (safe to run again; it only fills in what is missing):
#   1. installs Docker, JDK 21, Maven, nginx, ufw, openssl and curl
#   2. adds swap if the machine has little memory
#   3. creates deploy/docker/.env with random secrets and the public URLs
#   4. builds every backend jar, then builds and starts the whole Docker stack
#   5. puts nginx in front (HTTPS, one address: /, /api, /livekit)
#   6. opens the firewall (ssh, 80, 443, 7881/tcp, 7882/udp)
#   7. waits for every container to be healthy and tests an admin login
#
# Options (environment variables; pass with  sudo PUBLIC_HOST=... bash ...):
#   PUBLIC_HOST         the address users will type: a domain or a public IP.
#                       Default: this machine's public IP, looked up from the internet.
#   LETSENCRYPT_EMAIL   set this together with a real domain in PUBLIC_HOST to get a
#                       free trusted certificate. Without it a self-signed certificate
#                       is used and each browser shows a one-time warning.
#   WITH_PISTON=0       skip the optional Piston code runner (saves about 1 GB of RAM).
#   --skip-build        reuse existing jars (faster re-run).
#
# Cloud servers (Azure, AWS, ...): the provider's own firewall / security group must also
# allow 22, 80, 443 (TCP), 7881 (TCP) and 7882 (UDP). This script cannot change that.

set -Eeuo pipefail

SKIP_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (try --help)"; exit 2 ;;
  esac
done

log()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "stopped at line $LINENO (command: $BASH_COMMAND)"' ERR

[[ $EUID -eq 0 ]] || die "Run with sudo:  sudo bash $0"

# ---------------------------------------------------------------- environment
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "This script supports Ubuntu only (found: ${PRETTY_NAME:-unknown})."
case "${VERSION_ID:-}" in
  22.04|24.04|25.*|26.*) ;;
  *) die "Ubuntu 22.04 or newer is required (found ${VERSION_ID:-unknown})." ;;
esac

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
COMPOSE_FILE="$REPO_ROOT/deploy/docker/docker-compose.yml"
ENV_FILE="$REPO_ROOT/deploy/docker/.env"
ENV_EXAMPLE="$REPO_ROOT/deploy/docker/.env.example"
[[ -f "$COMPOSE_FILE" && -f "$ENV_EXAMPLE" ]] || die "Cannot find the repository at $REPO_ROOT"
cd "$REPO_ROOT"

OWNER="${SUDO_USER:-root}"
export DEBIAN_FRONTEND=noninteractive

is_ip() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

PUBLIC_HOST="${PUBLIC_HOST:-}"
if [[ -z "$PUBLIC_HOST" ]]; then
  PUBLIC_HOST="$(curl -4 -fsS --max-time 10 https://api.ipify.org 2>/dev/null || true)"
  [[ -n "$PUBLIC_HOST" ]] || PUBLIC_HOST="$(hostname -I | awk '{print $1}')"
  warn "PUBLIC_HOST not set; using $PUBLIC_HOST"
fi
[[ -n "$PUBLIC_HOST" ]] || die "Could not work out the public address. Run: sudo PUBLIC_HOST=<ip-or-domain> bash $0"

if is_ip "$PUBLIC_HOST"; then
  NODE_IP="$PUBLIC_HOST"
else
  NODE_IP="$(getent ahostsv4 "$PUBLIC_HOST" | awk '{print $1; exit}' || true)"
  [[ -n "$NODE_IP" ]] || { NODE_IP="$(curl -4 -fsS --max-time 10 https://api.ipify.org 2>/dev/null || true)"; warn "$PUBLIC_HOST does not resolve yet; LiveKit will advertise $NODE_IP"; }
fi

USE_LE=0
if ! is_ip "$PUBLIC_HOST" && [[ -n "${LETSENCRYPT_EMAIL:-}" ]]; then USE_LE=1; fi

echo "Repository : $REPO_ROOT"
echo "Public host: $PUBLIC_HOST   (media address: $NODE_IP)"
echo "Certificate: $([[ $USE_LE -eq 1 ]] && echo "Let's Encrypt" || echo "self-signed")"

# ------------------------------------------------------------------ resources
mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
swap_mb=$(awk '/SwapTotal/ {print int($2/1024)}' /proc/meminfo)
log "Memory: ${mem_mb} MB RAM, ${swap_mb} MB swap"
if (( mem_mb < 5500 )); then
  warn "The stack wants roughly 6 GB of RAM; ${mem_mb} MB may lead to containers being killed."
fi
if (( mem_mb + swap_mb < 8000 )) && [[ ! -f /swapfile ]]; then
  log "Adding a 4 GB swap file"
  fallocate -l 4G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=4096
  chmod 600 /swapfile; mkswap /swapfile >/dev/null; swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
free_gb=$(df -BG --output=avail "$REPO_ROOT" | tail -1 | tr -dc 0-9)
(( free_gb >= 15 )) || warn "Only ${free_gb} GB of disk free; the images and builds need about 15 GB."

# ------------------------------------------------------------------- packages
log "Installing packages"
apt-get update -y
apt-get install -y ca-certificates curl gnupg openssl ufw nginx git \
  openjdk-21-jdk-headless maven
if [[ $USE_LE -eq 1 ]]; then apt-get install -y certbot; fi

JAVA_HOME="$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")"
export JAVA_HOME
java -version 2>&1 | head -1
mvn -v | head -1

if ! command -v docker >/dev/null 2>&1; then
  log "Installing Docker"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
systemctl enable --now docker
docker compose version >/dev/null 2>&1 || die "The 'docker compose' plugin is missing. Install docker-compose-plugin and re-run."
if [[ "$OWNER" != "root" ]]; then usermod -aG docker "$OWNER" || true; fi

# ------------------------------------------------------------------------ .env
log "Preparing deploy/docker/.env"
NEW_ENV=0
if [[ ! -f "$ENV_FILE" ]]; then cp "$ENV_EXAMPLE" "$ENV_FILE"; NEW_ENV=1; fi
chmod 640 "$ENV_FILE"

get_env() { grep -E "^$1=" "$ENV_FILE" | head -1 | cut -d= -f2- || true; }

set_env() {  # set_env KEY VALUE : replace the live line, else the commented one, else append
  local k="$1" v="$2"
  if grep -qE "^${k}=" "$ENV_FILE"; then
    awk -v k="$k" -v v="$v" 'BEGIN{d=0} { if(!d && index($0,k"=")==1){print k"="v; d=1} else print }' "$ENV_FILE" > "$ENV_FILE.tmp"
  elif grep -qE "^#[[:space:]]*${k}=" "$ENV_FILE"; then
    awk -v k="$k" -v v="$v" 'BEGIN{d=0} { if(!d && $0 ~ "^#[ \t]*"k"="){print k"="v; d=1} else print }' "$ENV_FILE" > "$ENV_FILE.tmp"
  else
    { cat "$ENV_FILE"; echo "$k=$v"; } > "$ENV_FILE.tmp"
  fi
  mv "$ENV_FILE.tmp" "$ENV_FILE"; chmod 640 "$ENV_FILE"
}

fill_secret() {  # fill_secret KEY VALUE : only when the key is empty or still CHANGE_ME
  local cur; cur="$(get_env "$1")"
  if [[ -z "$cur" || "$cur" == "CHANGE_ME" ]]; then set_env "$1" "$2"; return 0; fi
  return 1
}

ADMIN_PW_NEW=""
fill_secret POSTGRES_PASSWORD "$(openssl rand -hex 16)" || true
fill_secret JWT_SECRET "$(openssl rand -base64 48 | tr -d '\n')" || true
fill_secret LIVEKIT_API_SECRET "$(openssl rand -hex 20)" || true
ADMIN_PW_CANDIDATE="A$(openssl rand -hex 8)a#9"
if fill_secret BOOTSTRAP_ADMIN_PASSWORD "$ADMIN_PW_CANDIDATE"; then ADMIN_PW_NEW="$ADMIN_PW_CANDIDATE"; fi

set_env FRONTEND_URL "https://${PUBLIC_HOST}"
set_env VITE_API_BASE_URL "https://${PUBLIC_HOST}"
set_env LIVEKIT_WS_URL "wss://${PUBLIC_HOST}/livekit"
set_env LIVEKIT_NODE_IP "$NODE_IP"
set_env LIVEKIT_BIND_ADDRESS "0.0.0.0"
# Everything else stays on 127.0.0.1: only nginx and the LiveKit media ports are public.
set_env BIND_ADDRESS "127.0.0.1"

ADMIN_EMAIL="$(get_env BOOTSTRAP_ADMIN_EMAIL)"; ADMIN_EMAIL="${ADMIN_EMAIL:-admin@itinstitute.local}"

# ------------------------------------------------------------------ build & up
if [[ $SKIP_BUILD -eq 0 ]]; then
  log "Building all backend jars (a few minutes)"
  mvn -B -ntp -DskipTests clean package
else
  warn "--skip-build: reusing existing jars"
fi

PROFILE_ARGS=()
if [[ "${WITH_PISTON:-1}" != "0" ]]; then PROFILE_ARGS=(--profile piston); fi

log "Building images and starting the stack"
docker compose -f "$COMPOSE_FILE" "${PROFILE_ARGS[@]}" up -d --build

wait_healthy() {
  local waited=0 bad
  while :; do
    bad="$(docker ps -a --filter "label=com.docker.compose.project=itilms" \
            --filter health=starting --filter health=unhealthy --format '{{.Names}}' | tr '\n' ' ')"
    [[ -z "$bad" ]] && return 0
    if (( waited >= 1500 )); then warn "Still not healthy after 25 minutes: $bad"; return 1; fi
    sleep 10; waited=$((waited + 10))
  done
}
log "Waiting for every container to become healthy"
HEALTHY=1; wait_healthy || HEALTHY=0

# ------------------------------------------------------------------------ nginx
log "Configuring nginx"
SSL_DIR=/etc/nginx/itilms-ssl
mkdir -p "$SSL_DIR" /var/www/certbot
SS_CRT="$SSL_DIR/selfsigned.crt"; SS_KEY="$SSL_DIR/selfsigned.key"
if [[ ! -f "$SS_CRT" || ! -f "$SS_KEY" ]] || ! openssl x509 -in "$SS_CRT" -noout -ext subjectAltName 2>/dev/null | grep -q "$PUBLIC_HOST"; then
  if is_ip "$PUBLIC_HOST"; then SAN="IP:${PUBLIC_HOST}"; else SAN="DNS:${PUBLIC_HOST}"; fi
  openssl req -x509 -newkey rsa:2048 -nodes -days 825 -keyout "$SS_KEY" -out "$SS_CRT" \
    -subj "/CN=${PUBLIC_HOST}" -addext "subjectAltName=${SAN}" -addext "extendedKeyUsage=serverAuth" 2>/dev/null
  chmod 600 "$SS_KEY"
fi

write_nginx_conf() {  # write_nginx_conf CERT KEY HSTS_LINE
  cat > /etc/nginx/sites-available/itilms <<'NGINX'
map $http_upgrade $connection_upgrade { default upgrade; '' close; }

server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://$host$request_uri; }
}

server {
    listen 443 ssl http2 default_server;
    listen [::]:443 ssl http2 default_server;
    server_name _;

    ssl_certificate     @CERT@;
    ssl_certificate_key @KEY@;
    ssl_protocols       TLSv1.2 TLSv1.3;
    server_tokens off;
    client_max_body_size 210m;            # lesson videos go up to 200 MB
    add_header X-Content-Type-Options nosniff always;
    @HSTS@

    # API: the gateway. Only /api is forwarded; actuator, swagger and the rest stay private.
    location /api/ {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 180s;          # the gateway allows 180 s on file uploads
        proxy_request_buffering off;
    }

    # LiveKit signalling (WebSocket). Media uses 7881/tcp and 7882/udp directly.
    location /livekit/ {
        proxy_pass http://127.0.0.1:7880/;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_set_header Host $host;
        proxy_read_timeout 3600s;
    }

    # Web app.
    location / {
        proxy_pass http://127.0.0.1:5173;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-Proto https;
    }
}
NGINX
  sed -i -e "s|@CERT@|$1|" -e "s|@KEY@|$2|" -e "s|@HSTS@|$3|" /etc/nginx/sites-available/itilms
}

write_nginx_conf "$SS_CRT" "$SS_KEY" ""
rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/itilms /etc/nginx/sites-enabled/itilms
nginx -t
systemctl enable nginx
systemctl restart nginx

CERT_KIND="self-signed (browsers warn once)"
if [[ $USE_LE -eq 1 ]]; then
  log "Requesting a Let's Encrypt certificate for $PUBLIC_HOST"
  if certbot certonly --webroot -w /var/www/certbot -d "$PUBLIC_HOST" \
       --non-interactive --agree-tos -m "$LETSENCRYPT_EMAIL" --keep-until-expiring; then
    mkdir -p /etc/letsencrypt/renewal-hooks/deploy
    printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
    chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
    write_nginx_conf "/etc/letsencrypt/live/${PUBLIC_HOST}/fullchain.pem" \
                     "/etc/letsencrypt/live/${PUBLIC_HOST}/privkey.pem" \
                     'add_header Strict-Transport-Security "max-age=31536000" always;'
    nginx -t && systemctl reload nginx
    CERT_KIND="Let's Encrypt (auto-renews)"
  else
    warn "Let's Encrypt failed (is $PUBLIC_HOST pointing at this server, and is port 80 open?). Staying on the self-signed certificate."
  fi
fi

# --------------------------------------------------------------------- firewall
log "Configuring the firewall (ufw)"
SSH_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)"; SSH_PORT="${SSH_PORT:-22}"
ufw allow "${SSH_PORT}/tcp" >/dev/null
ufw allow 80/tcp  >/dev/null
ufw allow 443/tcp >/dev/null
ufw allow 7881/tcp >/dev/null
ufw allow 7882/udp >/dev/null
ufw --force enable >/dev/null
ufw status | sed 's/^/   /'

# ------------------------------------------------------------------------ tests
log "Checking the result"
ok()   { printf '   \033[1;32mOK\033[0m   %s\n' "$*"; }
fail() { printf '   \033[1;31mFAIL\033[0m %s\n' "$*"; CHECKS_FAILED=1; }
CHECKS_FAILED=0

code=$(curl -ks -o /dev/null -w '%{http_code}' https://127.0.0.1/ || true)
[[ "$code" == "200" ]] && ok "web app via nginx (https) -> 200" || fail "web app via nginx -> $code"

code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/actuator/health || true)
[[ "$code" == "200" ]] && ok "gateway health -> 200" || fail "gateway health -> $code"

ADMIN_PW="$(get_env BOOTSTRAP_ADMIN_PASSWORD)"
resp=$(curl -ks -w '\n%{http_code}' -H 'Content-Type: application/json' \
        -d "{\"identifier\":\"${ADMIN_EMAIL}\",\"password\":\"${ADMIN_PW}\"}" \
        https://127.0.0.1/api/auth/login || true)
if [[ "$(tail -1 <<<"$resp")" == "200" ]] && grep -q '"accessToken"' <<<"$resp"; then
  ok "admin login through nginx"
else
  fail "admin login -> $(tail -1 <<<"$resp") (the admin may already have a changed password)"
fi

if docker ps --format '{{.Names}} {{.Status}}' | grep -q 'livekit-egress.*Restarting'; then
  fail "livekit-egress keeps restarting (live-class recording only)"
else
  ok "livekit-egress running"
fi
[[ $HEALTHY -eq 1 ]] && ok "all containers healthy" || fail "some containers are not healthy: run  docker compose -f deploy/docker/docker-compose.yml ps"

# ------------------------------------------------------------- hand files back
if [[ "$OWNER" != "root" ]]; then chown -R "$OWNER":"$OWNER" "$REPO_ROOT"; fi

CRED_FILE=/root/itilms-credentials.txt
if [[ -n "$ADMIN_PW_NEW" || $NEW_ENV -eq 1 ]]; then
  umask 077
  {
    echo "IT-ILMS first admin (change the password after the first sign-in)"
    echo "URL      : https://${PUBLIC_HOST}"
    echo "Email    : ${ADMIN_EMAIL}"
    if [[ -n "$ADMIN_PW_NEW" ]]; then echo "Password : ${ADMIN_PW_NEW}"; else echo "Password : see BOOTSTRAP_ADMIN_PASSWORD in ${ENV_FILE}"; fi
  } > "$CRED_FILE"
fi

cat <<DONE

====================================================================
 IT-ILMS is $([[ $CHECKS_FAILED -eq 0 ]] && echo "up" || echo "up, with the problems listed above")
--------------------------------------------------------------------
 Open       : https://${PUBLIC_HOST}
 Certificate: ${CERT_KIND}
 Admin      : ${ADMIN_EMAIL}
 Password   : $([[ -n "$ADMIN_PW_NEW" ]] && echo "$ADMIN_PW_NEW" || echo "(unchanged, in ${ENV_FILE})")
              also saved in ${CRED_FILE} (root only)
 Settings   : ${ENV_FILE}   (never commit this file)

 Still to do by hand:
  * Open 22, 80, 443 (TCP), 7881 (TCP), 7882 (UDP) in your cloud provider's
    firewall / security group, or on your router if this is a home server.
  * Turn on the human check for public login: set CAPTCHA_ENABLED=true plus the
    Turnstile CAPTCHA_SITE_KEY / CAPTCHA_SECRET in .env, then
    docker compose -f deploy/docker/docker-compose.yml up -d
  * Real email: replace the Mailpit settings (MAIL_*) in .env.
  * Back up the databases: deploy/scripts/backup-databases.sh (cron, daily).
  * Change the admin password after the first sign-in.
====================================================================
DONE
[[ $CHECKS_FAILED -eq 0 ]]
