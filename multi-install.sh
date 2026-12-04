#!/bin/bash

# Non-interactive mode: pass --config /path/to/instances.env to skip all
# prompts (used by remote automation, e.g. the Fleet Manager provisioning
# an instance over SSH). Config file is sourced as shell vars:
#
#   CHANGE_TZ=y                        # y/n, whether to switch to IST
#   BRANDING=y                         # y/n, apply Simplifyed branding (default y)
#   BRANCH=main                        # git branch to install
#   INSTANCES=2                        # how many instances in this run
#   INSTANCE_1_DOMAIN=trade1.example.com
#   INSTANCE_1_BROKER=zerodha
#   INSTANCE_1_API_KEY=xxx
#   INSTANCE_1_API_SECRET=yyy
#   INSTANCE_2_DOMAIN=trade2.example.com
#   INSTANCE_2_BROKER=fivepaisaxts
#   INSTANCE_2_API_KEY=xxx
#   INSTANCE_2_API_SECRET=yyy
#   INSTANCE_2_MARKET_KEY=zzz          # only for XTS brokers
#   INSTANCE_2_MARKET_SECRET=www
#
# Any field left unset/blank still fails the same validation the
# interactive prompts use, it just exits instead of re-prompting.
#
# OA_DEFAULTS=1 (set by `oa install` / `oa add`): interactive, but only asks
# for the per-instance details. Timezone becomes IST, branch is $BRANCH or
# main, branding is $BRANDING or y.
CONFIG_FILE=""
if [[ "$1" == "--config" ]]; then
    CONFIG_FILE="$2"
    shift 2
fi
if [ -n "$CONFIG_FILE" ]; then
    if [ ! -f "$CONFIG_FILE" ]; then
        echo "Config file not found: $CONFIG_FILE" >&2
        exit 1
    fi
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
    NONINTERACTIVE=true
else
    NONINTERACTIVE=false
fi

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# OpenAlgo Multi-Instance Installation Banner
echo -e "${BLUE}"
echo "  ██████╗ ██████╗ ███████╗███╗   ██╗ █████╗ ██╗      ██████╗  ██████╗ "
echo " ██╔═══██╗██╔══██╗██╔════╝████╗  ██║██╔══██╗██║     ██╔════╝ ██╔═══██╗"
echo " ██║   ██║██████╔╝███████╗██╔██╗ ██║███████║██║     ██║  ███╗██║   ██║"
echo " ██║   ██║██╔═══╝ ██╔══╝  ██║╚██╗██║██╔══██║██║     ██║   ██║██║   ██║"
echo " ╚██████╔╝██╗     ███████╗██║ ╚████║██║  ██║███████╗╚██████╔╝╚██████╔╝"
echo "  ╚═════╝ ╚═╝     ╚══════╝╚═╝  ╚═══╝╚═╝  ╚══════╝ ╚═════╝  ╚═════╝ "
echo "                      MULTI-INSTANCE INSTALLER                          "
echo -e "${NC}"

# Create logs directory
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
LOGS_DIR="$SCRIPT_DIR/logs"
mkdir -p "$LOGS_DIR"

# Generate unique log file
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
LOG_FILE="$LOGS_DIR/install_multi_${TIMESTAMP}.log"
VALID_BROKERS="fivepaisa,fivepaisaxts,aliceblue,angel,arrow,compositedge,dhan,dhan_sandbox,definedge,deltaexchange,firstock,flattrade,fyers,groww,ibulls,iifl,iiflcapital,indmoney,jainamxts,kotak,motilal,mstock,nubra,paytm,pocketful,rmoney,samco,shoonya,tradejini,upstox,wisdom,zebu,zerodha"
XTS_BROKERS="fivepaisaxts,compositedge,ibulls,iifl,jainamxts,rmoney,wisdom"

# Function to log messages
log_message() {
    local message="$1"
    local color="$2"
    echo -e "${color}${message}${NC}" | tee -a "$LOG_FILE"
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

# Function to generate random hex string
generate_hex() {
    python3 -c "import secrets; print(secrets.token_hex(32))"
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

# Function to validate broker name
validate_broker() {
    local broker=$1

    if [[ ",$VALID_BROKERS," == *",$broker,"* ]]; then
        return 0
    else
        return 1
    fi
}

# Function to check if broker is XTS based
is_xts_broker() {
    local broker=$1
    if [[ ",$XTS_BROKERS," == *",$broker,"* ]]; then
        return 0
    else
        return 1
    fi
}

# Function to check timezone
check_timezone() {
    current_tz=$(timedatectl | grep "Time zone" | awk '{print $3}')
    log_message "Current timezone: $current_tz" "$BLUE"

    if [[ "$current_tz" == "Asia/Kolkata" ]]; then
        log_message "Server is already set to IST timezone." "$GREEN"
        return 0
    fi

    log_message "Server is not set to IST timezone." "$YELLOW"
    if [ "$NONINTERACTIVE" = true ]; then
        change_tz="${CHANGE_TZ:-n}"
    elif [ "${OA_DEFAULTS:-}" = 1 ]; then
        change_tz=y
    else
        read -p "Would you like to change the timezone to IST? (y/n): " change_tz
    fi
    if [[ $change_tz =~ ^[Yy]$ ]]; then
        log_message "Changing timezone to IST..." "$BLUE"
        sudo timedatectl set-timezone Asia/Kolkata
        check_status "Failed to change timezone"
        log_message "Timezone successfully changed to IST" "$GREEN"
    else
        log_message "Keeping current timezone: $current_tz" "$YELLOW"
    fi
}

# Start logging
log_message "Starting OpenAlgo Multi-Instance installation" "$BLUE"
log_message "Log file: $LOG_FILE" "$BLUE"
log_message "----------------------------------------" "$BLUE"

# Check timezone
check_timezone

# Ask number of instances
if [ "$NONINTERACTIVE" = true ]; then
    if ! [[ "$INSTANCES" =~ ^[0-9]+$ ]] || [ "$INSTANCES" -le 0 ]; then
        log_message "❌ Config file must set INSTANCES to a positive integer." "$RED"
        exit 1
    fi
else
    while true; do
        read -p "How many OpenAlgo instances do you want to set up? [1]: " INSTANCES
        INSTANCES="${INSTANCES:-1}"
        if [[ "$INSTANCES" =~ ^[0-9]+$ ]] && [ "$INSTANCES" -gt 0 ]; then
            break
        else
            log_message "❌ Invalid number. Please enter a positive integer." "$RED"
        fi
    done
fi

log_message "Setting up $INSTANCES OpenAlgo instances" "$GREEN"

# Base configuration
BASE_DIR="/var/python/openalgo-flask"
REPO_URL="https://github.com/marketcalls/openalgo.git"
FLASK_PORT_BASE=5000
WS_PORT_BASE=8765
ZMQ_PORT_BASE=5555
SELECTED_BRANCH="main"

# Simplifyed branding is on by default. Non-interactive callers (Fleet Manager)
# can opt out with BRANDING=n in the config file; older config files that
# predate this variable simply get the default.
BRANDING="${BRANDING:-y}"

select_branding() {
    if [ "$NONINTERACTIVE" = true ] || [ "${OA_DEFAULTS:-}" = 1 ]; then
        return
    fi
    local reply
    read -p "Apply Simplifyed branding to these instances? (Y/n): " reply
    case "$reply" in
        [Nn]*) BRANDING="n" ;;
        *)     BRANDING="y" ;;
    esac
}

# Function to select git branch
select_branch() {
    local branch_input
    local -a branches

    if [ "$NONINTERACTIVE" = true ] || [ "${OA_DEFAULTS:-}" = 1 ]; then
        SELECTED_BRANCH="${BRANCH:-main}"
        log_message "Using branch: $SELECTED_BRANCH" "$GREEN"
        return
    fi

    log_message "\nFetching available branches from repo..." "$BLUE"
    mapfile -t branches < <(git ls-remote --heads "$REPO_URL" | awk '{print $2}' | sed 's|refs/heads/||')

    if [ ${#branches[@]} -eq 0 ]; then
        log_message "⚠️ Unable to fetch branches. Defaulting to '$SELECTED_BRANCH'." "$YELLOW"
        return
    fi

    log_message "Available branches:" "$BLUE"
    for idx in "${!branches[@]}"; do
        echo "  $((idx + 1))) ${branches[$idx]}" | tee -a "$LOG_FILE"
    done

    while true; do
        read -p "Select branch by number or name (default: $SELECTED_BRANCH): " branch_input

        if [ -z "$branch_input" ]; then
            if printf '%s\n' "${branches[@]}" | grep -qx "$SELECTED_BRANCH"; then
                break
            else
                SELECTED_BRANCH="${branches[0]}"
                log_message "Default branch not found. Using '$SELECTED_BRANCH'." "$YELLOW"
                break
            fi
        fi

        if [[ "$branch_input" =~ ^[0-9]+$ ]]; then
            if [ "$branch_input" -ge 1 ] && [ "$branch_input" -le "${#branches[@]}" ]; then
                SELECTED_BRANCH="${branches[$((branch_input - 1))]}"
                break
            else
                log_message "Invalid selection. Choose a valid number." "$RED"
                continue
            fi
        fi

        if printf '%s\n' "${branches[@]}" | grep -qx "$branch_input"; then
            SELECTED_BRANCH="$branch_input"
            break
        fi

        log_message "Invalid branch name. Please select from the list." "$RED"
    done

    log_message "Using branch: $SELECTED_BRANCH" "$GREEN"
}

# Detect existing instances (openalgo1, openalgo2, ...) to avoid overwriting
EXISTING_INSTANCES=0
if [ -d "$BASE_DIR" ]; then
    while IFS= read -r bn; do
        if [[ $bn =~ ^openalgo([0-9]+)$ ]]; then
            num=${BASH_REMATCH[1]}
            if (( num > EXISTING_INSTANCES )); then
                EXISTING_INSTANCES=$num
            fi
        fi
    done < <(find "$BASE_DIR" -maxdepth 1 -type d -name "openalgo[0-9]*" -printf "%f\n" 2>/dev/null)
fi
log_message "Detected $EXISTING_INSTANCES existing OpenAlgo instance(s) under $BASE_DIR" "$BLUE"

# Select git branch to install
select_branch
select_branding
fetch_valid_brokers "$SELECTED_BRANCH"
fetch_xts_brokers

# Arrays to store instance configurations
declare -a DOMAINS
declare -a BROKERS
declare -a API_KEYS
declare -a API_SECRETS
declare -a API_KEYS_MARKET
declare -a API_SECRETS_MARKET
declare -a IS_XTS

# Collect information for all instances
log_message "\n=== COLLECTING INSTANCE CONFIGURATIONS ===" "$YELLOW"

for ((i=1; i<=INSTANCES; i++)); do
    log_message "\n--- Instance $i Configuration ---" "$BLUE"

    if [ "$NONINTERACTIVE" = true ]; then
        domain_var="INSTANCE_${i}_DOMAIN"; broker_var="INSTANCE_${i}_BROKER"
        api_key_var="INSTANCE_${i}_API_KEY"; api_secret_var="INSTANCE_${i}_API_SECRET"
        market_key_var="INSTANCE_${i}_MARKET_KEY"; market_secret_var="INSTANCE_${i}_MARKET_SECRET"
        domain="${!domain_var}"; broker="${!broker_var}"
        api_key="${!api_key_var}"; api_secret="${!api_secret_var}"
        market_key="${!market_key_var}"; market_secret="${!market_secret_var}"

        if [ -z "$domain" ] || [[ ! $domain =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?))+$ ]]; then
            log_message "Error: $domain_var missing or invalid in config file" "$RED"
            exit 1
        fi
        if ! validate_broker "$broker"; then
            log_message "Error: $broker_var missing or invalid in config file" "$RED"
            exit 1
        fi
        if [ -z "$api_key" ] || [ -z "$api_secret" ]; then
            log_message "Error: $api_key_var/$api_secret_var required in config file" "$RED"
            exit 1
        fi

        DOMAINS+=("$domain")
        BROKERS+=("$broker")
        API_KEYS+=("$api_key")
        API_SECRETS+=("$api_secret")

        if is_xts_broker "$broker"; then
            IS_XTS+=("true")
            if [ -z "$market_key" ] || [ -z "$market_secret" ]; then
                log_message "Error: $market_key_var/$market_secret_var required for XTS broker in config file" "$RED"
                exit 1
            fi
            API_KEYS_MARKET+=("$market_key")
            API_SECRETS_MARKET+=("$market_secret")
        else
            IS_XTS+=("false")
            API_KEYS_MARKET+=("")
            API_SECRETS_MARKET+=("")
        fi

        log_message "✅ Instance $i configuration loaded from config file" "$GREEN"
        continue
    fi

    # Get domain
    while true; do
        read -p "Enter subdomain for instance $i (e.g., trade$i.example.com): " domain
        if [ -z "$domain" ]; then
            log_message "Error: Domain name is required" "$RED"
            continue
        fi
        # Simplified domain validation: must contain at least one dot and end with valid TLD
        if [[ ! $domain =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?))+$ ]]; then
            log_message "Error: Invalid domain format (e.g., subdomain.example.com)" "$RED"
            continue
        fi
        DOMAINS+=("$domain")
        break
    done

    # Get broker
    while true; do
        log_message "\nValid brokers: $VALID_BROKERS" "$BLUE"
        read -p "Enter broker name for instance $i: " broker
        if validate_broker "$broker"; then
            BROKERS+=("$broker")
            break
        else
            log_message "Invalid broker name" "$RED"
        fi
    done

    # Show redirect URL
    log_message "\nRedirect URL for broker portal: https://${domain}/${broker}/callback" "$GREEN"
    echo ""

    # Get API credentials
    read -p "Enter broker API key for instance $i: " api_key
    read -p "Enter broker API secret for instance $i: " api_secret

    if [ -z "$api_key" ] || [ -z "$api_secret" ]; then
        log_message "Error: API credentials are required" "$RED"
        exit 1
    fi

    API_KEYS+=("$api_key")
    API_SECRETS+=("$api_secret")

    # Check for XTS broker
    if is_xts_broker "$broker"; then
        IS_XTS+=("true")
        log_message "\nThis broker ($broker) requires market data credentials" "$YELLOW"
        read -p "Enter market data API key: " market_key
        read -p "Enter market data API secret: " market_secret

        if [ -z "$market_key" ] || [ -z "$market_secret" ]; then
            log_message "Error: Market data credentials required for XTS brokers" "$RED"
            exit 1
        fi

        API_KEYS_MARKET+=("$market_key")
        API_SECRETS_MARKET+=("$market_secret")
    else
        IS_XTS+=("false")
        API_KEYS_MARKET+=("")
        API_SECRETS_MARKET+=("")
    fi

    log_message "✅ Instance $i configuration collected" "$GREEN"
done

# System packages installation (one-time per run)
log_message "\n=== INSTALLING SYSTEM PACKAGES ===" "$YELLOW"
sudo apt-get update && sudo apt-get upgrade -y
check_status "Failed to update system"

sudo apt-get install -y python3 python3-venv python3-pip python3-full nginx git software-properties-common snapd ufw certbot python3-certbot-nginx sqlite3
check_status "Failed to install packages"

# Install uv
log_message "\nInstalling uv package manager..." "$BLUE"
if ! command -v uv &> /dev/null; then
    sudo snap install astral-uv --classic
    if [ $? -ne 0 ]; then
        log_message "Snap failed, falling back to Astral standalone installer..." "$YELLOW"
        curl -LsSf https://astral.sh/uv/install.sh | sudo env UV_INSTALL_DIR="/usr/local/bin" sh
    fi
    check_status "Failed to install uv"
fi

# Configure firewall (one-time per run)
log_message "\nConfiguring firewall..." "$BLUE"
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow ssh
sudo ufw allow 'Nginx Full'
sudo ufw --force enable
check_status "Failed to configure firewall"

# Google Chrome (Telegram /chart) and fail2ban (SSH logins), once per server.
# Never fails the install; `oa update` runs the same script on existing servers.
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/oa-server-extras.sh" 2>&1 | tee -a "$LOG_FILE"

# Admin login for the /monitor pages and manager dashboard is handled by
# openalgo-restart-api.py itself (session cookie + its own login page, so
# it can be styled instead of the browser's native Basic Auth prompt).
# Set/change it with: sudo python3 /usr/local/bin/openalgo-restart-api.py --set-admin-password
# (api-manager.sh prompts for this automatically on first install.)

# Create base directory
sudo mkdir -p "$BASE_DIR"

# Install each instance
log_message "\n=== INSTALLING INSTANCES ===" "$YELLOW"

for ((n=1; n<=INSTANCES; n++)); do
    idx=$((n-1))

    # Actual global instance index on this server
    i=$((EXISTING_INSTANCES + n))

    DOMAIN="${DOMAINS[$idx]}"
    BROKER="${BROKERS[$idx]}"
    API_KEY="${API_KEYS[$idx]}"
    API_SECRET="${API_SECRETS[$idx]}"
    API_KEY_MARKET="${API_KEYS_MARKET[$idx]}"
    API_SECRET_MARKET="${API_SECRETS_MARKET[$idx]}"
    IS_XTS_INSTANCE="${IS_XTS[$idx]}"

    log_message "\n--- Installing Instance $i: $DOMAIN ($BROKER) ---" "$BLUE"

    # Paths
    INSTANCE_DIR="$BASE_DIR/openalgo$i"
    VENV_PATH="$INSTANCE_DIR/venv"
    SOCKET_FILE="$INSTANCE_DIR/openalgo.sock"
    SERVICE_DOMAIN="${DOMAIN//./-}"
    SERVICE_NAME="openalgo-$SERVICE_DOMAIN"

    # Ports (now aligned with global index i)
    FLASK_PORT=$((FLASK_PORT_BASE + i - 1))
    WS_PORT=$((WS_PORT_BASE + i - 1))
    ZMQ_PORT=$((ZMQ_PORT_BASE + i - 1))

    # Create domain-named symlink for easier identification
    DOMAIN_SYMLINK="$BASE_DIR/openalgo-$SERVICE_DOMAIN"
    sudo ln -sfn "$INSTANCE_DIR" "$DOMAIN_SYMLINK"

    # Clone or update repository
    if [ ! -d "$INSTANCE_DIR" ]; then
        log_message "📥 Cloning repository to $INSTANCE_DIR" "$BLUE"
        sudo git clone -b "$SELECTED_BRANCH" --single-branch "$REPO_URL" "$INSTANCE_DIR"
        check_status "Failed to clone repository"
    else
        log_message "⚠️ Directory exists, skipping clone" "$YELLOW"
    fi

    # Create virtual environment
    log_message "Setting up virtual environment..." "$BLUE"
    if [ -d "$VENV_PATH" ]; then
        sudo rm -rf "$VENV_PATH"
    fi
    # The system Python (3.12 on 24.04, 3.14 on 26.04), also over a UV_PYTHON a VPS
    # image sets: a Python uv downloads lands in root's 700 home, which www-data
    # (the service) cannot reach - "bad interpreter: Permission denied"
    sudo env UV_PYTHON=/usr/bin/python3 uv venv "$VENV_PATH"
    check_status "Failed to create venv"

    # Install dependencies
    log_message "Syncing Python dependencies with uv..." "$BLUE"
    sudo bash -c "cd $INSTANCE_DIR && env UV_PROJECT_ENVIRONMENT=\"$VENV_PATH\" UV_PYTHON=/usr/bin/python3 uv sync"
    check_status "Failed to sync dependencies"

    # gunicorn/eventlet are not project deps (uv sync prunes them); take
    # upstream's production pins from requirements-nginx.txt
    WSGI_PINS=$(grep -oE '^(gunicorn|eventlet)[=<>~!][^[:space:]#]*' "$INSTANCE_DIR/requirements-nginx.txt" 2>/dev/null | sed "s/.*/'&'/" | tr '\n' ' ')
    [ -n "$WSGI_PINS" ] || WSGI_PINS="'gunicorn>=25.0,<26' 'eventlet==0.41.2'"
    sudo bash -c "cd $INSTANCE_DIR && uv pip install --python \"$VENV_PATH/bin/python\" $WSGI_PINS"
    check_status "Failed to install gunicorn"
    
    # Fix permissions for venv
    sudo chown -R www-data:www-data "$VENV_PATH"

    # Configure .env file
    log_message "Configuring environment file..." "$BLUE"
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
    APP_KEY=$(generate_hex)
    API_KEY_PEPPER=$(generate_hex)

    # Database paths
    DB_PATH="sqlite:///db/openalgo${i}.db"
    LATENCY_DB="sqlite:///db/latency${i}.db"
    LOGS_DB="sqlite:///db/logs${i}.db"

    # Session/CSRF cookie names
    SESSION_COOKIE="session${i}"
    CSRF_COOKIE="csrf_token${i}"

    # Update .env file
    # IMPORTANT: Order matters! Update broker and domain BEFORE ports

    # 1. Replace broker placeholder first
    sudo sed -i "s|<broker>|$BROKER|g" "$ENV_FILE"
    # The cloned template already carries upstream's VALID_BROKERS
    if ! sudo grep -q -E "^VALID_BROKERS[[:space:]]*=" "$ENV_FILE"; then
        echo "VALID_BROKERS = '$VALID_BROKERS'" | sudo tee -a "$ENV_FILE" > /dev/null
    fi

    # 2. Replace domain URLs (before port changes)
    sudo sed -i "s|http://127.0.0.1:5000|https://$DOMAIN|g" "$ENV_FILE"
    sudo sed -i "s|CORS_ALLOWED_ORIGINS = '.*'|CORS_ALLOWED_ORIGINS = 'https://$DOMAIN'|g" "$ENV_FILE"
    sudo sed -i '/^CSP_CONNECT_SRC/d' "$ENV_FILE"
    echo "CSP_CONNECT_SRC = \"'self' wss://$DOMAIN https://$DOMAIN wss: ws: https://cdn.socket.io\"" | sudo tee -a "$ENV_FILE" > /dev/null

    # 3. Update ports (these stay as localhost for internal communication)
    sudo sed -i "s|FLASK_PORT='[0-9]*'|FLASK_PORT='$FLASK_PORT'|g" "$ENV_FILE"
    sudo sed -i "s|WEBSOCKET_PORT='[0-9]*'|WEBSOCKET_PORT='$WS_PORT'|g" "$ENV_FILE"
    sudo sed -i "s|ZMQ_PORT='[0-9]*'|ZMQ_PORT='$ZMQ_PORT'|g" "$ENV_FILE"

    # 4. Update WebSocket URL for production (secure WebSocket through nginx)
    sudo sed -i "s|WEBSOCKET_URL='.*'|WEBSOCKET_URL='wss://$DOMAIN/ws'|g" "$ENV_FILE"

    # 5. Update host bindings to allow external connections
    sudo sed -i "s|WEBSOCKET_HOST='127.0.0.1'|WEBSOCKET_HOST='0.0.0.0'|g" "$ENV_FILE"
    sudo sed -i "s|ZMQ_HOST='127.0.0.1'|ZMQ_HOST='0.0.0.0'|g" "$ENV_FILE"

    # 6. Update API credentials
    env_set "$ENV_FILE" BROKER_API_KEY "$API_KEY"
    env_set "$ENV_FILE" BROKER_API_SECRET "$API_SECRET"

    # 7. Update security keys
    # Matched by key, not value: upstream's template placeholders change over time
    env_set "$ENV_FILE" APP_KEY "$APP_KEY"
    env_set "$ENV_FILE" API_KEY_PEPPER "$API_KEY_PEPPER"

    # Behind nginx: trust X-Forwarded-For so IP-based features see real clients
    sudo sed -i "s|TRUST_PROXY_HEADERS = 'FALSE'|TRUST_PROXY_HEADERS = 'TRUE'|g" "$ENV_FILE"

    # gthread web server; read by install/openalgo-gunicorn.sh at every start
    echo "OPENALGO_WORKER_CLASS = 'gthread'" | sudo tee -a "$ENV_FILE" > /dev/null

    # 8. Update database paths (unique per instance)
    sudo sed -i "s|^DATABASE_URL = '.*'|DATABASE_URL = '$DB_PATH'|g" "$ENV_FILE"
    sudo sed -i "s|^LATENCY_DATABASE_URL = '.*'|LATENCY_DATABASE_URL = '$LATENCY_DB'|g" "$ENV_FILE"
    sudo sed -i "s|^LOGS_DATABASE_URL = '.*'|LOGS_DATABASE_URL = '$LOGS_DB'|g" "$ENV_FILE"

    # 9. Update session/CSRF cookies (CRITICAL for instance isolation)
    sudo sed -i "s|SESSION_COOKIE_NAME = '.*'|SESSION_COOKIE_NAME = '$SESSION_COOKIE'|g" "$ENV_FILE"
    sudo sed -i "s|CSRF_COOKIE_NAME = '.*'|CSRF_COOKIE_NAME = '$CSRF_COOKIE'|g" "$ENV_FILE"

    # 10. Update Flask host IP binding (internal only)
    sudo sed -i "s|FLASK_HOST_IP='.*'|FLASK_HOST_IP='127.0.0.1'|g" "$ENV_FILE"

    # XTS broker credentials
    if [ "$IS_XTS_INSTANCE" = "true" ]; then
        env_set "$ENV_FILE" BROKER_API_KEY_MARKET "$API_KEY_MARKET"
        env_set "$ENV_FILE" BROKER_API_SECRET_MARKET "$API_SECRET_MARKET"
    fi

    # Set permissions
    log_message "Setting permissions..." "$BLUE"
    sudo mkdir -p "$INSTANCE_DIR/db"
    sudo mkdir -p "$INSTANCE_DIR/tmp"
    # Create directories for Python strategy feature
    sudo mkdir -p "$INSTANCE_DIR/strategies/scripts"
    sudo mkdir -p "$INSTANCE_DIR/strategies/examples"
    sudo mkdir -p "$INSTANCE_DIR/log/strategies"
    sudo mkdir -p "$INSTANCE_DIR/keys"
    sudo chown -R www-data:www-data "$INSTANCE_DIR"
    sudo chmod -R 755 "$INSTANCE_DIR"
    # Set more restrictive permissions for sensitive directories
    sudo chmod 700 "$INSTANCE_DIR/keys"
    sudo chmod 600 "$INSTANCE_DIR/.env"   # broker secrets: owner-only, not 755 from the line above
    [ -S "$SOCKET_FILE" ] && sudo rm -f "$SOCKET_FILE"

    # Configure Nginx (initial for SSL)
    log_message "Configuring Nginx for SSL..." "$BLUE"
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

    # Remove default on first *global* instance only (this will only ever fire when i == 1)
    if [ $i -eq 1 ]; then
        sudo rm -f /etc/nginx/sites-enabled/default
    fi

    # Reload Nginx
    sudo nginx -t && sudo systemctl reload nginx
    check_status "Failed to reload Nginx"

    # Obtain SSL certificate
    log_message "Obtaining SSL certificate for $DOMAIN..." "$BLUE"
    sudo certbot --nginx -d $DOMAIN --non-interactive --agree-tos --email admin@${DOMAIN#*.}
    check_status "Failed to obtain SSL certificate"

    # Configure final Nginx with SSL and WebSocket
    log_message "Configuring final Nginx setup..." "$BLUE"
    sudo tee /etc/nginx/sites-available/$DOMAIN > /dev/null << EOL
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;

    # WebSocket redirect exceptions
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

    # SSL configuration
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;
    ssl_ciphers EECDH+AESGCM:EDH+AESGCM;
    ssl_ecdh_curve secp384r1;
    ssl_session_timeout 10m;
    ssl_session_cache shared:SSL:10m;
    ssl_session_tickets off;
    # No ssl_stapling: Let's Encrypt ended OCSP (2025); nginx only warns on it

    # Security headers
    add_header X-Frame-Options DENY;
    add_header X-Content-Type-Options nosniff;
    add_header X-XSS-Protection "1; mode=block";
    add_header Strict-Transport-Security "max-age=63072000" always;

    # WebSocket endpoints
    location = /ws {
        proxy_pass http://127.0.0.1:$WS_PORT;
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
        proxy_pass http://127.0.0.1:$WS_PORT/;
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

    # Instance monitor UI (OpenAlgo Manager) - auth handled by the app itself
    location /monitor {
        proxy_pass http://127.0.0.1:8888;
        proxy_http_version 1.1;
        proxy_read_timeout 60s;
        proxy_connect_timeout 10s;
        proxy_send_timeout 60s;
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

    # Main app via Unix socket
    location / {
        proxy_pass http://unix:$SOCKET_FILE;
        proxy_http_version 1.1;

        # Extended timeouts for broker authentication (cold start can take 60-90s)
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

    sudo nginx -t
    check_status "Failed to validate Nginx config"

    # Apply mitigations for known upstream bugs before the service ever starts,
    # so a new instance is not born with a worker that wedges on boot.
    PATCH_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/oa-patch-known-issues.sh"
    if [ -f "$PATCH_SCRIPT" ]; then
        log_message "Applying known-issue mitigations..." "$BLUE"
        sudo bash "$PATCH_SCRIPT" "$INSTANCE_DIR"
    else
        log_message "⚠ oa-patch-known-issues.sh not found - upstream mitigations NOT applied" "$YELLOW"
    fi

    # Apply branding to the pre-built frontend. Updates brand every instance
    # unless it carries .simplifyed-no-branding, so an opt-out is recorded.
    if [ "$BRANDING" != "y" ]; then
        sudo touch "$INSTANCE_DIR/.simplifyed-no-branding"
    else
        BRAND_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/oa-apply-branding.sh"
        if [ -f "$BRAND_SCRIPT" ]; then
            log_message "Applying Simplifyed branding..." "$BLUE"
            sudo bash "$BRAND_SCRIPT" "$INSTANCE_DIR"
        else
            log_message "⚠ oa-apply-branding.sh not found - branding NOT applied" "$YELLOW"
        fi
    fi

    # Create systemd service
    log_message "Creating systemd service..." "$BLUE"
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        log_message "Stopping running service: $SERVICE_NAME" "$YELLOW"
        sudo systemctl stop "$SERVICE_NAME"
        sleep 2
    fi
    sudo tee /etc/systemd/system/$SERVICE_NAME.service > /dev/null << EOL
[Unit]
Description=OpenAlgo Instance $i ($DOMAIN - $BROKER)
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

    # Enable and start service
    log_message "Starting service..." "$BLUE"
    sudo systemctl daemon-reload
    sudo systemctl enable "$SERVICE_NAME"
    sudo systemctl start "$SERVICE_NAME"
    check_status "Failed to start service"

    log_message "✅ Instance $i installed successfully!" "$GREEN"
    log_message "   URL: https://$DOMAIN" "$BLUE"
    log_message "   Flask:$FLASK_PORT | WS:$WS_PORT | ZMQ:$ZMQ_PORT" "$BLUE"
    log_message "   Service: $SERVICE_NAME" "$BLUE"
done

# Final Nginx reload
log_message "\nReloading Nginx..." "$BLUE"
sudo systemctl reload nginx

# Verify every new instance end to end (databases, ownership, service) and fix
# what can be fixed. OpenAlgo creates its databases on first start.
REPAIR_SCRIPT="$SCRIPT_DIR/oa-repair.sh"
if [ -f "$REPAIR_SCRIPT" ]; then
    log_message "\nVerifying the new instances..." "$BLUE"
    sleep 20
    for ((n=1; n<=INSTANCES; n++)); do
        sudo bash "$REPAIR_SCRIPT" "openalgo$((EXISTING_INSTANCES + n))" 2>&1 | tee -a "$LOG_FILE"
    done
fi

# Summary
log_message "\n╔════════════════════════════════════════════════════════╗" "$GREEN"
log_message "║          MULTI-INSTANCE INSTALLATION COMPLETE          ║" "$GREEN"
log_message "╚════════════════════════════════════════════════════════╝" "$GREEN"

log_message "\n📋 INSTANCE SUMMARY:" "$YELLOW"
for ((n=1; n<=INSTANCES; n++)); do
    idx=$((n-1))
    i=$((EXISTING_INSTANCES + n))
    log_message "\nInstance $i:" "$BLUE"
    log_message "  Domain: https://${DOMAINS[$idx]}" "$GREEN"
    log_message "  Broker: ${BROKERS[$idx]}" "$BLUE"
    SERVICE_DOMAIN="${DOMAINS[$idx]//./-}"
    SERVICE_NAME="openalgo-$SERVICE_DOMAIN"
    log_message "  Service: $SERVICE_NAME" "$BLUE"
    log_message "  Directory: $BASE_DIR/openalgo$i" "$BLUE"
    log_message "  Commands:" "$BLUE"
    log_message "    Status: sudo systemctl status $SERVICE_NAME" "$BLUE"
    log_message "    Logs:   sudo journalctl -u $SERVICE_NAME -f" "$BLUE"
    log_message "    Restart:sudo systemctl restart $SERVICE_NAME" "$BLUE"
done

log_message "\n📚 USEFUL COMMANDS:" "$YELLOW"
log_message "View all services: systemctl list-units 'openalgo*'" "$BLUE"

log_message "\n📝 Installation log saved to: $LOG_FILE" "$BLUE"
log_message "\n🎉 All instances are ready to use!" "$GREEN"
