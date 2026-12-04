#!/bin/bash

# ============================================================
# OpenAlgo Quick Setup - Single Instance with 4GB Swap
# ============================================================

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color
VALID_BROKERS="fivepaisa,fivepaisaxts,aliceblue,angel,arrow,compositedge,dhan,dhan_sandbox,definedge,deltaexchange,firstock,flattrade,fyers,groww,ibulls,iifl,iiflcapital,indmoney,jainamxts,kotak,motilal,mstock,nubra,paytm,pocketful,rmoney,samco,shoonya,tradejini,upstox,wisdom,zebu,zerodha"
XTS_BROKERS="fivepaisaxts,compositedge,ibulls,iifl,jainamxts,rmoney,wisdom"

# Function to log messages
log_message() {
    local message="$1"
    local color="$2"
    echo -e "${color}${message}${NC}"
}

# Function to check command status
# env_set FILE KEY VALUE - set `KEY = 'VALUE'` in .env. The value goes in on
# stdin, never on a command line: sudo logs command lines to the journal and
# `ps` shows them to every user (API secrets, APP_KEY, pepper).
env_set() {
    printf '%s' "$3" | sudo python3 -c 'import re, sys
p, k, v = sys.argv[1], sys.argv[2], sys.stdin.read()
line = k + " = \x27" + v + "\x27"
s = open(p).read()
s, n = re.subn(r"(?m)^" + re.escape(k) + r"[ \t]*=.*$", lambda m: line, s, count=1)
open(p, "w").write(s if n else s + line + "\n")' "$1" "$2"
}

check_status() {
    if [ $? -ne 0 ]; then
        log_message "Error: $1" "$RED"
        exit 1
    fi
}

# Broker list comes from upstream's .sample.env (the source of truth), fetched
# before the clone because brokers are validated up front. The list above is
# only the fallback for when GitHub cannot be reached.
fetch_valid_brokers() {
    local list
    list=$(curl -fsSL -m 15 "https://raw.githubusercontent.com/marketcalls/openalgo/${1:-main}/.sample.env" 2>/dev/null \
        | grep -E "^VALID_BROKERS *=" | head -1 | cut -d= -f2- | tr -d "' \"\r")
    if [[ "$list" =~ ^[a-z0-9_,]+$ ]]; then
        VALID_BROKERS="$list"
    else
        log_message "⚠ Could not fetch the broker list from GitHub - using the built-in list" "$YELLOW"
    fi
}

# XTS brokers also need market data credentials. The OpenAlgo docs broker list
# (always current) labels them "XTS"; anything found there is added to the list
# above. That list is a floor, not replaced: the page omits the label for
# ibulls, whose plugin still reads BROKER_API_KEY_MARKET.
fetch_xts_brokers() {
    local found
    found=$(curl -fsSL -m 15 "https://docs.openalgo.in/connect-brokers/brokers.md" 2>/dev/null | tr -d '\r' \
        | grep -E '^[0-9]+\. \[[^]]*XTS[^]]*\]' | grep -oE '\(`[a-z0-9_]+`\)$' | tr -d '()`' | paste -sd, -)
    if [ -n "$found" ]; then
        XTS_BROKERS=$(printf '%s\n' ${XTS_BROKERS//,/ } ${found//,/ } | sort -u | paste -sd, -)
    else
        log_message "⚠ Could not read the XTS broker list from docs.openalgo.in - using the built-in list" "$YELLOW"
    fi
}

validate_broker() {
    local broker="$1"

    if [[ ",$VALID_BROKERS," == *",$broker,"* ]]; then
        return 0
    fi

    return 1
}

is_xts_broker() {
    local broker="$1"

    if [[ ",$XTS_BROKERS," == *",$broker,"* ]]; then
        return 0
    fi

    return 1
}

# Banner
echo -e "${BLUE}"
echo "  ██████╗ ██████╗ ███████╗███╗   ██╗ █████╗ ██╗      ██████╗  ██████╗ "
echo " ██╔═══██╗██╔══██╗██╔════╝████╗  ██║██╔══██╗██║     ██╔════╝ ██╔═══██╗"
echo " ██║   ██║██████╔╝███████╗██╔██╗ ██║███████║██║     ██║  ███╗██║   ██║"
echo " ██║   ██║██╔═══╝ ██╔══╝  ██║╚██╗██║██╔══██║██║     ██║   ██║██║   ██║"
echo " ╚██████╔╝██╗     ███████╗██║ ╚████║██║  ██║███████╗╚██████╔╝╚██████╔╝"
echo "  ╚═════╝ ╚═╝     ╚══════╝╚═╝  ╚═══╝╚═╝  ╚══════╝ ╚═════╝  ╚═════╝ "
echo "            QUICK SETUP - SINGLE INSTANCE (2GB SWAP)                   "
echo -e "${NC}"

log_message "\n📋 This script will perform the following setup steps:" "$BLUE"
echo "   1. Update system packages"
echo "   2. Configure 2GB swap memory"
echo "   3. Install OpenAlgo single instance"
echo "   4. Set up SSL certificate"
echo "   5. Create systemd service"
echo ""

# Always installs into openalgo1 on ports 5000/8765/5555 and rewrites its .env
# (new broker keys, APP_KEY and pepper - every API key stops working), so it
# must never run where an instance already exists
if compgen -G "/var/python/openalgo-flask/openalgo[0-9]*" >/dev/null; then
    log_message "❌ OpenAlgo instances already exist on this server - quick-setup.sh would overwrite openalgo1." "$RED"
    log_message "   Add another instance with: sudo oa add" "$YELLOW"
    exit 1
fi

read -p "Continue with setup? (y/N): " confirm
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    log_message "❌ Setup cancelled by user" "$RED"
    exit 0
fi

# Step 1: Update system
log_message "\n╔════════════════════════════════════╗" "$BLUE"
log_message "║ Step 1: Update System Packages     ║" "$BLUE"
log_message "╚════════════════════════════════════╝" "$BLUE"

log_message "\n🔄 Updating package lists..." "$BLUE"
sudo apt update
check_status "Failed to update package lists"

log_message "🔄 Upgrading packages..." "$BLUE"
sudo apt upgrade -y
check_status "Failed to upgrade packages"

log_message "✅ System packages updated successfully" "$GREEN"

# Step 2: Configure 4GB Swap
log_message "\n╔════════════════════════════════════╗" "$BLUE"
log_message "║ Step 2: Configure 4GB Swap         ║" "$BLUE"
log_message "╚════════════════════════════════════╝" "$BLUE"

SWAPFILE="/swapfile"

log_message "\n🔍 Checking existing swap..." "$BLUE"

# Check if swap already exists
if [ -f "$SWAPFILE" ] && swapon --show | grep -q "$SWAPFILE"; then
    log_message "✓ 2GB swap already configured" "$GREEN"
else
    log_message "🛠️  Creating 2GB swap..." "$BLUE"
    
    # Disable any existing swap
    if grep -q "$SWAPFILE" /etc/fstab; then
        log_message "   Removing old swap configuration..." "$BLUE"
        sudo sed -i "\|$SWAPFILE|d" /etc/fstab
    fi
    
    # Remove old swapfile if it exists
    if [ -f "$SWAPFILE" ]; then
        log_message "   Removing old swap file..." "$BLUE"
        sudo rm -f "$SWAPFILE" 2>/dev/null || {
            log_message "⚠️  Could not remove old swap (reboot may be needed)" "$YELLOW"
            log_message "   Attempting to continue..." "$YELLOW"
        }
    fi
    
    # Create new 2GB swap
    log_message "   Allocating 2GB swap space..." "$BLUE"
    sudo fallocate -l 2G "$SWAPFILE"
    check_status "Failed to allocate swap space"
    
    log_message "   Setting permissions..." "$BLUE"
    sudo chmod 600 "$SWAPFILE"
    
    log_message "   Formatting swap..." "$BLUE"
    sudo mkswap "$SWAPFILE"
    check_status "Failed to format swap"
    
    log_message "   Enabling swap..." "$BLUE"
    sudo swapon "$SWAPFILE"
    check_status "Failed to enable swap"
    
    log_message "   Making swap persistent..." "$BLUE"
    echo "$SWAPFILE none swap sw 0 0" | sudo tee -a /etc/fstab > /dev/null

    log_message "   Setting swappiness to 15..." "$BLUE"
    sudo tee /etc/sysctl.d/99-swappiness.conf >/dev/null <<'EOF'
vm.swappiness=15
EOF
    sudo sysctl -p /etc/sysctl.d/99-swappiness.conf
    
    log_message "✅ 4GB swap configured successfully" "$GREEN"
fi

# Step 3: Collect Instance Configuration
log_message "\n╔════════════════════════════════════╗" "$BLUE"
log_message "║ Step 3: Collect Instance Details  ║" "$BLUE"
log_message "╚════════════════════════════════════╝" "$BLUE"

# Get domain
log_message "\n📝 Enter instance configuration details:" "$BLUE"

while true; do
    read -p "   Domain/Subdomain (e.g., trade.example.com): " DOMAIN
    if [ -z "$DOMAIN" ]; then
        log_message "   ❌ Domain is required" "$RED"
        continue
    fi
    if [[ ! $DOMAIN =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?))+$ ]]; then
        log_message "   ❌ Invalid domain format" "$RED"
        continue
    fi
    break
done

fetch_valid_brokers main
fetch_xts_brokers
log_message "\n   ℹ️  Valid brokers: ${VALID_BROKERS//,/, }" "$BLUE"

while true; do
    read -p "   Broker name: " BROKER
    if [ -z "$BROKER" ]; then
        log_message "   ❌ Broker name is required" "$RED"
        continue
    fi
    if ! validate_broker "$BROKER"; then
        log_message "   ❌ Invalid broker. Use one of the supported broker ids shown above" "$RED"
        continue
    fi
    break
done

log_message "\n   Redirect URL: https://${DOMAIN}/${BROKER}/callback" "$GREEN"

read -p "   Broker API Key: " API_KEY
if [ -z "$API_KEY" ]; then
    log_message "❌ API Key is required" "$RED"
    exit 1
fi

read -p "   Broker API Secret: " API_SECRET
if [ -z "$API_SECRET" ]; then
    log_message "❌ API Secret is required" "$RED"
    exit 1
fi

# Check for XTS brokers
if is_xts_broker "$BROKER"; then
    log_message "\n   ℹ️  This broker requires market data credentials" "$YELLOW"
    read -p "   Market Data API Key: " API_KEY_MARKET
    read -p "   Market Data API Secret: " API_SECRET_MARKET
    IS_XTS="true"
else
    API_KEY_MARKET=""
    API_SECRET_MARKET=""
    IS_XTS="false"
fi

# Simplifyed branding is on by default.
read -p "   Apply Simplifyed branding? (Y/n): " BRANDING_REPLY
case "$BRANDING_REPLY" in
    [Nn]*) BRANDING="n" ;;
    *)     BRANDING="y" ;;
esac

# Step 4: Install OpenAlgo
log_message "\n╔════════════════════════════════════╗" "$BLUE"
log_message "║ Step 4: Install OpenAlgo           ║" "$BLUE"
log_message "╚════════════════════════════════════╝" "$BLUE"

BASE_DIR="/var/python/openalgo-flask"
INSTANCE_DIR="$BASE_DIR/openalgo1"
SERVICE_DOMAIN="${DOMAIN//./-}"
SERVICE_NAME="openalgo-$SERVICE_DOMAIN"
REPO_URL="https://github.com/marketcalls/openalgo.git"

log_message "\n📥 Setting up OpenAlgo instance..." "$BLUE"

# Install system dependencies
log_message "   Installing system packages..." "$BLUE"
sudo apt-get install -y python3 python3-venv python3-pip python3-full nginx git software-properties-common snapd ufw certbot python3-certbot-nginx sqlite3 > /dev/null 2>&1
check_status "Failed to install system packages"

# Install uv
if ! command -v uv &> /dev/null; then
    log_message "   Installing uv package manager..." "$BLUE"
    sudo snap install astral-uv --classic > /dev/null 2>&1
    if [ $? -ne 0 ]; then
        log_message "   Snap failed, falling back to Astral standalone installer..." "$YELLOW"
        curl -LsSf https://astral.sh/uv/install.sh | sudo env UV_INSTALL_DIR="/usr/local/bin" sh > /dev/null 2>&1
    fi
    check_status "Failed to install uv"
fi

# Create base directory
sudo mkdir -p "$BASE_DIR"

# Clone repository
if [ ! -d "$INSTANCE_DIR" ]; then
    log_message "   Cloning OpenAlgo repository..." "$BLUE"
    sudo git clone "$REPO_URL" "$INSTANCE_DIR" > /dev/null 2>&1
    check_status "Failed to clone repository"
fi

# Create domain-named symlink for easier identification
DOMAIN_SYMLINK="$BASE_DIR/openalgo-$SERVICE_DOMAIN"
sudo ln -sfn "$INSTANCE_DIR" "$DOMAIN_SYMLINK"

# Create virtual environment
log_message "   Setting up Python virtual environment..." "$BLUE"
if [ -d "$INSTANCE_DIR/venv" ]; then
    sudo rm -rf "$INSTANCE_DIR/venv"
fi
# The system Python (3.12 on 24.04, 3.14 on 26.04), also over a UV_PYTHON a VPS
# image sets: a Python uv downloads lands in root's 700 home, which www-data
# (the service) cannot reach - "bad interpreter: Permission denied"
sudo env UV_PYTHON=/usr/bin/python3 uv venv "$INSTANCE_DIR/venv" > /dev/null 2>&1
check_status "Failed to create virtual environment"

# Install dependencies
log_message "   Syncing Python dependencies with uv..." "$BLUE"
sudo bash -c "cd $INSTANCE_DIR && env UV_PROJECT_ENVIRONMENT=\"$INSTANCE_DIR/venv\" UV_PYTHON=/usr/bin/python3 uv sync" > /dev/null 2>&1
check_status "Failed to sync Python dependencies"

# gunicorn/eventlet are not project deps (uv sync prunes them); take
# upstream's production pins from requirements-nginx.txt
WSGI_PINS=$(grep -oE '^(gunicorn|eventlet)[=<>~!][^[:space:]#]*' "$INSTANCE_DIR/requirements-nginx.txt" 2>/dev/null | sed "s/.*/'&'/" | tr '\n' ' ')
[ -n "$WSGI_PINS" ] || WSGI_PINS="'gunicorn>=25.0,<26' 'eventlet==0.41.2'"
sudo bash -c "cd $INSTANCE_DIR && uv pip install --python \"$INSTANCE_DIR/venv/bin/python\" $WSGI_PINS" > /dev/null 2>&1
check_status "Failed to install gunicorn"

# Fix permissions for venv
sudo chown -R www-data:www-data "$INSTANCE_DIR/venv"

log_message "✅ OpenAlgo installed successfully" "$GREEN"

# Step 5: Configure Instance
log_message "\n╔════════════════════════════════════╗" "$BLUE"
log_message "║ Step 5: Configure Instance         ║" "$BLUE"
log_message "╚════════════════════════════════════╝" "$BLUE"

log_message "\n🔧 Configuring .env file..." "$BLUE"

ENV_FILE="$INSTANCE_DIR/.env"

if [ -f "$ENV_FILE" ]; then
    sudo mv "$ENV_FILE" "${ENV_FILE}.backup_$(date +%Y%m%d_%H%M%S)"
fi

sudo cp "$INSTANCE_DIR/.sample.env" "$ENV_FILE"

if sudo grep -q "^DOMAIN=" "$ENV_FILE"; then
    sudo sed -i "s|^DOMAIN=.*|DOMAIN=$DOMAIN|g" "$ENV_FILE"
else
    echo "DOMAIN=$DOMAIN" | sudo tee -a "$ENV_FILE" > /dev/null
fi

# Generate keys
APP_KEY=$(python3 -c "import secrets; print(secrets.token_hex(32))")
API_KEY_PEPPER=$(python3 -c "import secrets; print(secrets.token_hex(32))")

# Update .env file
sudo sed -i "s|<broker>|$BROKER|g" "$ENV_FILE"
# The cloned template already carries upstream's VALID_BROKERS
if ! sudo grep -q -E "^VALID_BROKERS[[:space:]]*=" "$ENV_FILE"; then
    echo "VALID_BROKERS = '$VALID_BROKERS'" | sudo tee -a "$ENV_FILE" > /dev/null
fi
sudo sed -i "s|http://127.0.0.1:5000|https://$DOMAIN|g" "$ENV_FILE"
sudo sed -i "s|CORS_ALLOWED_ORIGINS = '.*'|CORS_ALLOWED_ORIGINS = 'https://$DOMAIN'|g" "$ENV_FILE"
sudo sed -i '/^CSP_CONNECT_SRC/d' "$ENV_FILE"
echo "CSP_CONNECT_SRC = \"'self' wss://$DOMAIN https://$DOMAIN wss: ws: https://cdn.socket.io\"" | sudo tee -a "$ENV_FILE" > /dev/null
sudo sed -i "s|FLASK_PORT='[0-9]*'|FLASK_PORT='5000'|g" "$ENV_FILE"
sudo sed -i "s|WEBSOCKET_PORT='[0-9]*'|WEBSOCKET_PORT='8765'|g" "$ENV_FILE"
sudo sed -i "s|ZMQ_PORT='[0-9]*'|ZMQ_PORT='5555'|g" "$ENV_FILE"
sudo sed -i "s|WEBSOCKET_URL='.*'|WEBSOCKET_URL='wss://$DOMAIN/ws'|g" "$ENV_FILE"
sudo sed -i "s|WEBSOCKET_HOST='127.0.0.1'|WEBSOCKET_HOST='0.0.0.0'|g" "$ENV_FILE"
sudo sed -i "s|ZMQ_HOST='127.0.0.1'|ZMQ_HOST='0.0.0.0'|g" "$ENV_FILE"
env_set "$ENV_FILE" BROKER_API_KEY "$API_KEY"
env_set "$ENV_FILE" BROKER_API_SECRET "$API_SECRET"
# Matched by key, not value: upstream's template placeholders change over time
env_set "$ENV_FILE" APP_KEY "$APP_KEY"
env_set "$ENV_FILE" API_KEY_PEPPER "$API_KEY_PEPPER"

# Behind nginx: trust X-Forwarded-For so IP-based features see real clients
sudo sed -i "s|TRUST_PROXY_HEADERS = 'FALSE'|TRUST_PROXY_HEADERS = 'TRUE'|g" "$ENV_FILE"

# gthread web server; read by install/openalgo-gunicorn.sh at every start
echo "OPENALGO_WORKER_CLASS = 'gthread'" | sudo tee -a "$ENV_FILE" > /dev/null

if [ "$IS_XTS" = "true" ]; then
    env_set "$ENV_FILE" BROKER_API_KEY_MARKET "$API_KEY_MARKET"
    env_set "$ENV_FILE" BROKER_API_SECRET_MARKET "$API_SECRET_MARKET"
fi

log_message "✅ .env configured successfully" "$GREEN"

# Set permissions
log_message "🔐 Setting file permissions..." "$BLUE"
sudo mkdir -p "$INSTANCE_DIR/db"
sudo mkdir -p "$INSTANCE_DIR/tmp"
sudo mkdir -p "$INSTANCE_DIR/strategies/scripts"
sudo mkdir -p "$INSTANCE_DIR/strategies/examples"
sudo mkdir -p "$INSTANCE_DIR/log/strategies"
sudo mkdir -p "$INSTANCE_DIR/keys"
sudo chown -R www-data:www-data "$INSTANCE_DIR"
sudo chmod -R 755 "$INSTANCE_DIR"
sudo chmod 700 "$INSTANCE_DIR/keys"
sudo chmod 600 "$INSTANCE_DIR/.env"   # broker secrets: owner-only, not 755 from the line above

# Step 6: Configure Nginx
log_message "\n╔════════════════════════════════════╗" "$BLUE"
log_message "║ Step 6: Configure Nginx & SSL      ║" "$BLUE"
log_message "╚════════════════════════════════════╝" "$BLUE"

log_message "\n🔒 Configuring Nginx for SSL..." "$BLUE"

# Initial HTTP config
sudo tee /etc/nginx/sites-available/$DOMAIN > /dev/null << EOL
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    root /var/www/html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOL

sudo ln -sf /etc/nginx/sites-available/$DOMAIN /etc/nginx/sites-enabled/
sudo rm -f /etc/nginx/sites-enabled/default

# Test and reload nginx
sudo nginx -t > /dev/null 2>&1
check_status "Failed to validate Nginx config"
sudo systemctl reload nginx

# Get SSL certificate
log_message "   Obtaining SSL certificate..." "$BLUE"
sudo certbot --nginx -d $DOMAIN --non-interactive --agree-tos --email admin@${DOMAIN#*.} > /dev/null 2>&1
check_status "Failed to obtain SSL certificate"

log_message "✅ SSL certificate obtained successfully" "$GREEN"

# Final Nginx config with SSL
log_message "   Configuring final Nginx setup..." "$BLUE"

SOCKET_FILE="$INSTANCE_DIR/openalgo.sock"

sudo tee /etc/nginx/sites-available/$DOMAIN > /dev/null << EOL
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    location = /ws {
        return 301 https://\$host\$request_uri;
    }

    location /ws/ {
        return 301 https://\$host\$request_uri;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;

    server_name $DOMAIN;

    ssl_certificate /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;
    ssl_ciphers EECDH+AESGCM:EDH+AESGCM;
    ssl_ecdh_curve secp384r1;
    ssl_session_timeout 10m;
    ssl_session_cache shared:SSL:10m;
    ssl_session_tickets off;
    # No ssl_stapling: Let's Encrypt ended OCSP (2025); nginx only warns on it

    add_header X-Frame-Options DENY;
    add_header X-Content-Type-Options nosniff;
    add_header X-XSS-Protection "1; mode=block";
    add_header Strict-Transport-Security "max-age=63072000" always;

    location = /ws {
        proxy_pass http://127.0.0.1:8765;
        proxy_http_version 1.1;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_buffering off;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location /ws/ {
        proxy_pass http://127.0.0.1:8765/;
        proxy_http_version 1.1;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_buffering off;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    # Socket.IO (Flask-SocketIO real-time events)
    location /socket.io/ {
        proxy_pass http://unix:$SOCKET_FILE;
        proxy_http_version 1.1;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_buffering off;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location / {
        proxy_pass http://unix:$SOCKET_FILE;
        proxy_http_version 1.1;
        proxy_read_timeout 300s;
        proxy_connect_timeout 300s;
        proxy_send_timeout 300s;
        # Plain HTTP only: /ws, /ws/ and /socket.io/ have their own blocks.
        # "Connection: upgrade" on ordinary requests breaks HTTP/1.1 keep-alive
        # to gunicorn (truncated assets / 5xx, upstream issue #1807).
        proxy_set_header Connection "";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_redirect off;
    }
}
EOL

sudo nginx -t > /dev/null 2>&1
check_status "Failed to validate final Nginx config"

# Step 7: Create Systemd Service
log_message "\n╔════════════════════════════════════╗" "$BLUE"
log_message "║ Step 7: Create Systemd Service     ║" "$BLUE"
log_message "╚════════════════════════════════════╝" "$BLUE"

# Apply mitigations for known upstream bugs before first start, so a new
# instance is not born with a worker that wedges on boot.
PATCH_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/oa-patch-known-issues.sh"
if [ -f "$PATCH_SCRIPT" ]; then
    log_message "\n🔧 Applying known-issue mitigations..." "$BLUE"
    sudo bash "$PATCH_SCRIPT" "$INSTANCE_DIR"
else
    log_message "\n⚠ oa-patch-known-issues.sh not found - upstream mitigations NOT applied" "$YELLOW"
fi

# Brand the pre-built frontend. Updates brand every instance unless it carries
# .simplifyed-no-branding, so an opt-out is recorded.
if [ "$BRANDING" != "y" ]; then
    sudo touch "$INSTANCE_DIR/.simplifyed-no-branding"
else
    BRAND_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/oa-apply-branding.sh"
    if [ -f "$BRAND_SCRIPT" ]; then
        log_message "\n🎨 Applying Simplifyed branding..." "$BLUE"
        sudo bash "$BRAND_SCRIPT" "$INSTANCE_DIR"
    else
        log_message "\n⚠ oa-apply-branding.sh not found - branding NOT applied" "$YELLOW"
    fi
fi

log_message "\n🔧 Creating systemd service..." "$BLUE"

VENV_PATH="$INSTANCE_DIR/venv"

if systemctl is-active --quiet "$SERVICE_NAME"; then
    log_message "Stopping running service: $SERVICE_NAME" "$YELLOW"
    sudo systemctl stop "$SERVICE_NAME"
    sleep 2
fi

sudo tee /etc/systemd/system/$SERVICE_NAME.service > /dev/null << EOL
[Unit]
Description=OpenAlgo Instance 1 ($DOMAIN - $BROKER)
After=network.target

[Service]
User=www-data
Group=www-data
WorkingDirectory=$INSTANCE_DIR
Environment="HOME=$INSTANCE_DIR/tmp"
Environment="TMPDIR=$INSTANCE_DIR/tmp"
Environment="NUMBA_CACHE_DIR=$INSTANCE_DIR/tmp/numba_cache"
Environment="LLVMLITE_TMPDIR=$INSTANCE_DIR/tmp"
Environment="MPLCONFIGDIR=$INSTANCE_DIR/tmp/matplotlib"
Environment="OPENBLAS_NUM_THREADS=2"
Environment="OMP_NUM_THREADS=2"
Environment="MKL_NUM_THREADS=2"
Environment="NUMEXPR_NUM_THREADS=2"
Environment="NUMBA_NUM_THREADS=2"
# OPENALGO_LAUNCHER=1 started through install/openalgo-gunicorn.sh, which reads
# OPENALGO_WORKER_CLASS from .env (gthread: 64 threads, drain on stop).
ExecStart=/bin/bash $INSTANCE_DIR/install/openalgo-gunicorn.sh --venv $VENV_PATH --bind unix:$SOCKET_FILE --proxy-mode subprocess --log-level info --timeout 300
Restart=always
RestartSec=5
TimeoutSec=300

[Install]
WantedBy=multi-user.target
EOL

sudo systemctl daemon-reload
sudo systemctl enable "$SERVICE_NAME"
sudo systemctl start "$SERVICE_NAME"
check_status "Failed to start OpenAlgo service"

# Wait for service to be ready
sleep 3

if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    log_message "⚠️  Service started but may not be ready yet" "$YELLOW"
    log_message "   Waiting for broker connection..." "$YELLOW"
    sleep 10
fi

log_message "✅ Systemd service created and started" "$GREEN"

# Step 8: Firewall Configuration
log_message "\n╔════════════════════════════════════╗" "$BLUE"
log_message "║ Step 8: Configure Firewall         ║" "$BLUE"
log_message "╚════════════════════════════════════╝" "$BLUE"

log_message "\n🔒 Configuring UFW firewall..." "$BLUE"

sudo ufw default deny incoming > /dev/null 2>&1
sudo ufw default allow outgoing > /dev/null 2>&1
sudo ufw allow ssh > /dev/null 2>&1
sudo ufw allow 'Nginx Full' > /dev/null 2>&1
sudo ufw --force enable > /dev/null 2>&1

log_message "✅ Firewall configured successfully" "$GREEN"

# Google Chrome (Telegram /chart) and fail2ban (SSH logins), once per server.
# Same script as multi-install.sh and `oa update`; never fails the setup.
EXTRAS_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/oa-server-extras.sh"
if [ -f "$EXTRAS_SCRIPT" ]; then
    log_message "\n🧩 Server extras (Chrome for Telegram /chart, fail2ban)..." "$BLUE"
    sudo bash "$EXTRAS_SCRIPT"
else
    log_message "\n⚠ oa-server-extras.sh not found - Chrome and fail2ban NOT set up" "$YELLOW"
fi

# Final Nginx reload
log_message "\n🔄 Reloading Nginx..." "$BLUE"
sudo systemctl reload nginx

# Summary
log_message "\n╔════════════════════════════════════════════════════════╗" "$GREEN"
log_message "║          SETUP COMPLETED SUCCESSFULLY!                 ║" "$GREEN"
log_message "╚════════════════════════════════════════════════════════╝" "$GREEN"

log_message "\n📋 INSTANCE INFORMATION:" "$YELLOW"
log_message "   Instance: openalgo1" "$BLUE"
log_message "   Domain: https://$DOMAIN" "$BLUE"
log_message "   Broker: $BROKER" "$BLUE"
log_message "   Directory: $INSTANCE_DIR" "$BLUE"
log_message "   Service: $SERVICE_NAME" "$BLUE"

log_message "\n🔌 NETWORK CONFIGURATION:" "$YELLOW"
log_message "   Flask Port: 5000 (internal)" "$BLUE"
log_message "   WebSocket Port: 8765 (internal)" "$BLUE"
log_message "   ZMQ Port: 5555 (internal)" "$BLUE"

log_message "\n📊 SYSTEM CONFIGURATION:" "$YELLOW"
log_message "   Swap: 4GB (active)" "$BLUE"
log_message "   Firewall: UFW enabled" "$BLUE"
log_message "   SSL: Let's Encrypt (auto-renewal enabled)" "$BLUE"

log_message "\n📚 USEFUL COMMANDS:" "$YELLOW"
log_message "   View logs: sudo journalctl -u $SERVICE_NAME -f" "$BLUE"
log_message "   Check status: sudo systemctl status $SERVICE_NAME" "$BLUE"
log_message "   Restart instance: sudo systemctl restart $SERVICE_NAME" "$BLUE"
log_message "   Stop instance: sudo systemctl stop $SERVICE_NAME" "$BLUE"
log_message "   Start instance: sudo systemctl start $SERVICE_NAME" "$BLUE"

# Verify the instance end to end (databases, ownership, service) and fix what
# can be fixed. OpenAlgo creates its databases on first start.
REPAIR_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/oa-repair.sh"
if [ -f "$REPAIR_SCRIPT" ]; then
    log_message "\n🔍 Verifying the instance..." "$BLUE"
    sleep 20
    sudo bash "$REPAIR_SCRIPT" "$(basename "$INSTANCE_DIR")"
fi

log_message "\n🎉 OpenAlgo is ready to use!" "$GREEN"
log_message "   Access at: https://$DOMAIN" "$GREEN"

log_message "\n💡 Next steps:" "$YELLOW"
log_message "   1. Wait 1-2 minutes for the broker to authenticate" "$YELLOW"
log_message "   2. Open https://$DOMAIN in your browser" "$YELLOW"
log_message "   3. Check the logs if you encounter any issues" "$YELLOW"
