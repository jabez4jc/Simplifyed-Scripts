#!/bin/bash

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Configuration
BASE_DIR="/var/python/openalgo-flask"
HEALTH_OK=0
HEALTH_WARNING=0
HEALTH_CRITICAL=0

# Helper functions
print_header() {
    echo -e "\n${BLUE}=== $1 ===${NC}\n"
}

print_ok() {
    echo -e "${GREEN}✓${NC} $1"
    ((HEALTH_OK++))
}

print_warning() {
    echo -e "${YELLOW}⚠${NC} $1"
    ((HEALTH_WARNING++))
}

print_critical() {
    echo -e "${RED}✗${NC} $1"
    ((HEALTH_CRITICAL++))
}

get_service_name() {
    local instance_name="$1"
    local instance_dir="$BASE_DIR/$instance_name"
    local env_file="$instance_dir/.env"
    local domain=""

    if [ -f "$env_file" ]; then
        domain=$(sudo grep -E "^DOMAIN *=" "$env_file" | head -1 | cut -d'=' -f2- | tr -d "' \"\r")
    fi

    if [ -n "$domain" ]; then
        echo "openalgo-${domain//./-}"
    else
        echo "$instance_name"
    fi
}

# Check if instance directory exists
check_instance_directory() {
    local instance_name="$1"
    local instance_dir="$BASE_DIR/$instance_name"
    
    if [ -d "$instance_dir" ]; then
        print_ok "Directory exists: $instance_dir"
        return 0
    else
        print_critical "Directory missing: $instance_dir"
        return 1
    fi
}

# Check systemd service status
check_service_status() {
    local instance_name="$1"
    local service_name
    service_name=$(get_service_name "$instance_name")
    
    if systemctl is-active --quiet "$service_name"; then
        print_ok "Service running: $service_name"
        return 0
    else
        local status
        status=$(systemctl is-active "$service_name")
        print_critical "Service not running ($status): $service_name"
        return 1
    fi
}

get_env_value() {
    local instance_dir="$1"
    local key="$2"
    local env_file="$instance_dir/.env"

    if [ ! -f "$env_file" ]; then
        return 1
    fi

    local value
    value=$(sudo grep -E "^${key} *=" "$env_file" | head -1 | cut -d'=' -f2- | sed -E 's/^ *//;s/ *$//' | tr -d "\r")
    value="${value%\"}"
    value="${value#\"}"
    value="${value%\'}"
    value="${value#\'}"
    echo "$value"
}

check_port_listening() {
    local label="$1"
    local port="$2"

    if [ -z "$port" ]; then
        print_warning "$label port not set in .env"
        return 1
    fi

    if ss -tlnp 2>/dev/null | grep -q ":$port "; then
        print_ok "$label port listening: localhost:$port"
        return 0
    else
        print_warning "$label port not listening: localhost:$port"
        return 1
    fi
}

# Check .env file exists and contains required fields
check_env_file() {
    local instance_dir="$1"
    local env_file="$instance_dir/.env"

    if [ ! -f "$env_file" ]; then
        print_critical ".env file missing: $env_file"
        return 1
    fi

    print_ok ".env file exists"

    # Check for critical variables (handle spaces around =)
    local required_vars=("DATABASE_URL" "FLASK_PORT" "WEBSOCKET_PORT" "ZMQ_PORT")
    for var in "${required_vars[@]}"; do
        if sudo grep -q "^[[:space:]]*${var}[[:space:]]*=" "$env_file"; then
            print_ok ".env contains $var"
        else
            print_warning ".env missing $var"
        fi
    done

    # Check for BROKER - either as direct variable or extract from REDIRECT_URL
    if sudo grep -q "^[[:space:]]*BROKER[[:space:]]*=" "$env_file"; then
        print_ok ".env contains BROKER"
    elif sudo grep -q "^[[:space:]]*REDIRECT_URL[[:space:]]*=" "$env_file"; then
        # Extract broker from REDIRECT_URL (e.g., https://domain.com/kotak/callback -> kotak)
        local redirect_url
        redirect_url=$(sudo grep "^[[:space:]]*REDIRECT_URL[[:space:]]*=" "$env_file" | cut -d'=' -f2 | tr -d "'" | tr -d '"' | xargs)
        local broker
        broker=$(echo "$redirect_url" | sed 's|.*/\([^/]*\)/callback.*|\1|')
        if [ -n "$broker" ] && [ "$broker" != "$redirect_url" ]; then
            print_ok ".env contains BROKER (detected from REDIRECT_URL: $broker)"
        else
            print_warning ".env missing BROKER (and REDIRECT_URL malformed)"
        fi
    else
        print_warning ".env missing BROKER and REDIRECT_URL"
    fi
}

# Check databases exist
check_databases() {
    local instance_dir="$1"
    local instance_num="$2"
    
    local db_dir="$instance_dir/db"
    if [ ! -d "$db_dir" ]; then
        print_warning "Database directory missing: $db_dir"
        return 1
    fi
    
    local db_files=("openalgo${instance_num}.db" "latency${instance_num}.db" "logs${instance_num}.db")
    for db_file in "${db_files[@]}"; do
        if [ -f "$db_dir/$db_file" ]; then
            local size
            size=$(du -h "$db_dir/$db_file" | cut -f1)
            print_ok "Database exists: $db_file ($size)"
        else
            print_warning "Database missing: $db_file"
        fi
    done
}

# Check disk space for instance
check_disk_space() {
    local instance_dir="$1"
    
    local usage
    usage=$(du -sh "$instance_dir" 2>/dev/null | cut -f1)
    print_ok "Disk usage: $usage"
    
    # Get overall filesystem usage
    local filesystem
    filesystem=$(df "$instance_dir" | tail -1 | awk '{print $1}')
    local percent
    percent=$(df "$instance_dir" | tail -1 | awk '{print $5}' | sed 's/%//')
    
    if [ "$percent" -gt 90 ]; then
        print_critical "Filesystem nearly full: $percent% used on $filesystem"
    elif [ "$percent" -gt 80 ]; then
        print_warning "Filesystem getting full: $percent% used on $filesystem"
    else
        print_ok "Filesystem usage: $percent%"
    fi
}

# Check virtual environment
check_venv() {
    local instance_dir="$1"
    local venv_path="$instance_dir/venv"
    
    if [ ! -d "$venv_path" ]; then
        print_critical "Virtual environment missing: $venv_path"
        return 1
    fi
    
    if [ -f "$venv_path/bin/activate" ]; then
        print_ok "Virtual environment exists"
        return 0
    else
        print_critical "Virtual environment corrupted: $venv_path/bin/activate missing"
        return 1
    fi
}

# Check the socket actually serves HTTP - not just that the file exists.
#
# A wedged eventlet hub (see the WhatsApp/greenlet.error class of bug) leaves
# systemd reporting "active", the process running, and this socket file present,
# while every request hangs until nginx gives up with a 504. "File exists" and
# "systemctl is-active" both pass throughout. Only an end-to-end request catches it.
check_socket() {
    local instance_dir="$1"
    local socket_file="$instance_dir/openalgo.sock"

    if [ ! -S "$socket_file" ]; then
        print_critical "Socket file missing or not a socket: openalgo.sock"
        return 1
    fi

    # A healthy instance answers in milliseconds; 10s is generous headroom for a
    # cold start, and short enough to not stall a sweep over every instance.
    local code
    code=$(sudo -u www-data curl -s -m 10 -o /dev/null -w '%{http_code}' \
        --unix-socket "$socket_file" http://localhost/ 2>/dev/null)

    # Any HTTP response means the worker is accepting and serving. A redirect to
    # the login page is a perfectly healthy answer, so don't require 200.
    if [ -n "$code" ] && [ "$code" != "000" ]; then
        print_ok "Socket serving HTTP (status $code)"
        return 0
    fi

    print_critical "Socket accepts but does not respond - worker wedged (nginx will 504)"
    return 1
}

# Check recent errors in logs
check_recent_errors() {
    local instance_name="$1"
    local service_name
    service_name=$(get_service_name "$instance_name")
    
    # Last 100 lines of the current run only: the previous run's shutdown
    # (an asyncio traceback when the websocket closes) is not a problem now
    local error_count inv match
    inv=$(systemctl show -p InvocationID --value "$service_name" 2>/dev/null)
    if [ -n "$inv" ]; then match="_SYSTEMD_INVOCATION_ID=$inv"; else match="--unit=$service_name"; fi
    error_count=$(sudo journalctl "$match" -n 100 2>/dev/null | grep -ci "error\|exception\|traceback")
    
    if [ "$error_count" -eq 0 ]; then
        print_ok "No recent errors in logs"
    else
        # Never critical: brokers' websocket drops log errors all day; the
        # socket probe (check_http_endpoint) is what catches a dead worker
        print_warning "Found $error_count errors in recent logs"
    fi
}

# Test HTTP endpoint
check_http_endpoint() {
    local instance_dir="$1"
    local domain=""
    
    # Try to extract domain from .env
    if [ -f "$instance_dir/.env" ]; then
        domain=$(sudo grep -E "^DOMAIN *=" "$instance_dir/.env" | head -1 | cut -d'=' -f2- | tr -d "' \"\r")
    fi
    
    # If domain not found, try nginx config lookup
    if [ -z "$domain" ]; then
        domain=$(ls -1 /etc/nginx/sites-available/ 2>/dev/null | head -1)
    fi
    
    if [ -n "$domain" ]; then
        if timeout 5 curl -s -k --fail "https://$domain" > /dev/null 2>&1; then
            print_ok "HTTPS endpoint responding: https://$domain"
            return 0
        else
            print_warning "HTTPS endpoint not responding or returned error: https://$domain"
            return 1
        fi
    else
        print_warning "Could not determine domain for HTTP test"
        return 1
    fi
}

# Check file permissions
check_permissions() {
    local instance_dir="$1"
    
    # Check if owned by www-data
    local owner
    owner=$(stat -c %U "$instance_dir" 2>/dev/null || stat -f %Su "$instance_dir" 2>/dev/null)
    
    if [ "$owner" = "www-data" ] || [ "$owner" = "root" ]; then
        print_ok "Directory ownership correct: $owner"
    else
        print_warning "Directory ownership unexpected: $owner (expected www-data or root)"
    fi
    
    # Check keys directory is restricted
    local keys_dir="$instance_dir/keys"
    if [ -d "$keys_dir" ]; then
        local perms
        perms=$(stat -c %a "$keys_dir" 2>/dev/null || stat -f %a "$keys_dir" 2>/dev/null)
        if [ "$perms" = "700" ] || [ "$perms" = "750" ]; then
            print_ok "Keys directory permissions secure: $perms"
        else
            print_warning "Keys directory permissions may be too open: $perms"
        fi
    fi
}

# Main health check for a single instance
check_instance() {
    local instance_name="$1"
    local instance_dir="$BASE_DIR/$instance_name"
    
    # Extract instance number for port calculations
    local instance_num
    instance_num=$(echo "$instance_name" | sed 's/[^0-9]*//g')
    
    print_header "Instance: $instance_name"
    
    # If no number found, use instance_name as is
    if [ -z "$instance_num" ]; then
        instance_num=1
    fi
    
    check_instance_directory "$instance_name" || return 1
    check_service_status "$instance_name"
    check_env_file "$instance_dir"

    local websocket_port
    local zmq_port
    websocket_port=$(get_env_value "$instance_dir" "WEBSOCKET_PORT")
    zmq_port=$(get_env_value "$instance_dir" "ZMQ_PORT")

    # No check on FLASK_PORT: gunicorn binds the Unix socket, not a TCP port
    # (multi-install.sh --bind unix:$SOCKET_FILE), so nothing ever listens there.
    # check_socket below is the real test of whether the app serves.
    check_port_listening "WebSocket" "$websocket_port"
    check_port_listening "ZMQ" "$zmq_port"
    check_databases "$instance_dir" "$instance_num"
    check_disk_space "$instance_dir"
    check_venv "$instance_dir"
    check_socket "$instance_dir"
    check_recent_errors "$instance_name"
    check_permissions "$instance_dir"
}

# System-wide checks
check_system_health() {
    print_header "System Health"
    
    # Check Nginx
    if systemctl is-active --quiet nginx; then
        print_ok "Nginx service running"
    else
        print_critical "Nginx service not running"
    fi
    
    # Check systemd
    if sudo systemctl daemon-reload > /dev/null 2>&1; then
        print_ok "Systemd responsive"
    else
        print_critical "Systemd issues detected"
    fi
    
    # Check firewall
    if sudo ufw status | grep -q "active"; then
        print_ok "Firewall enabled"
    else
        print_warning "Firewall disabled"
    fi
    
    # Check swap - critical, not cosmetic: broker auth + master contract download
    # OOM-kills the single eventlet worker without it, which surfaces as nginx 504.
    local swap_bytes
    swap_bytes=$(free -b | awk '/^Swap:/ {print $2}')
    if [ "${swap_bytes:-0}" -gt 0 ]; then
        print_ok "Swap configured: $(free -h | awk '/^Swap:/ {print $2" (using "$3")"}')"
    else
        print_critical "No swap configured - run ./update_swap_2gb.sh (expect OOM/504 without it)"
    fi

    # Check for recent OOM kills - the usual cause of a 504 on a live instance
    if sudo journalctl --since "24 hours ago" -k 2>/dev/null | grep -qi "out of memory\|oom-kill"; then
        print_critical "OOM kill(s) in last 24h - check 'journalctl -k | grep -i oom'"
    fi
    
    # Check system load
    local load
    load=$(uptime | awk -F'load average:' '{print $2}' | awk '{print $1}' | tr -d ',')
    print_ok "System load: $load"
}

# Print summary
print_summary() {
    echo -e "\n${BLUE}=== SUMMARY ===${NC}\n"
    echo -e "${GREEN}✓ Passed: $HEALTH_OK${NC}"
    if [ $HEALTH_WARNING -gt 0 ]; then
        echo -e "${YELLOW}⚠ Warnings: $HEALTH_WARNING${NC}"
    fi
    if [ $HEALTH_CRITICAL -gt 0 ]; then
        echo -e "${RED}✗ Critical: $HEALTH_CRITICAL${NC}"
    fi
    
    echo ""
    if [ $HEALTH_CRITICAL -eq 0 ]; then
        if [ $HEALTH_WARNING -eq 0 ]; then
            echo -e "${GREEN}Overall status: HEALTHY${NC}"
            return 0
        else
            echo -e "${YELLOW}Overall status: WARNING${NC}"
            return 1
        fi
    else
        echo -e "${RED}Overall status: CRITICAL${NC}"
        return 2
    fi
}

# Show menu for instance selection
show_menu() {
    echo ""
    echo -e "${BLUE}=== HEALTH CHECK OPTIONS ===${NC}"
    echo ""

    local instances_list; mapfile -t instances_list < <(find "$BASE_DIR" -maxdepth 1 -type d -name "openalgo[0-9]*" -printf "%f\n" 2>/dev/null | sort); local instances=("${instances_list[@]}")
    
    if [ ${#instances[@]} -eq 0 ]; then
        echo -e "${RED}❌ No OpenAlgo instances found in $BASE_DIR${NC}"
        return 1
    fi
    
    echo "Available instances:"
    local i=1
    for inst in "${instances[@]}"; do
        echo "$i) $inst"
        ((i++))
    done
    echo "$i) 🔍 Check ALL instances"
    echo "$((i+1))) System health only"
    echo ""
    
    local total_options=$((i+1))
    read -p "Select option [1-$total_options]: " choice
    
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > total_options )); then
        echo -e "${RED}Invalid choice${NC}"
        return 1
    fi
    
    if [ $choice -eq $i ]; then
        check_all_instances
    elif [ $choice -eq $((i+1)) ]; then
        check_system_health
        print_summary
    else
        local selected="${instances[$((choice - 1))]}"
        check_system_health
        check_instance "$selected"
        print_summary
    fi
}

# Check all instances
check_all_instances() {
    local instances_list; mapfile -t instances_list < <(find "$BASE_DIR" -maxdepth 1 -type d -name "openalgo[0-9]*" -printf "%f\n" 2>/dev/null | sort); local instances=("${instances_list[@]}")
    
    check_system_health
    
    for instance in "${instances[@]}"; do
        check_instance "$instance"
    done
    
    print_summary
}

# Main execution
main() {
    echo -e "${BLUE}"
    echo "  ██████╗ ██████╗ ███████╗███╗   ██╗ █████╗ ██╗      ██████╗  ██████╗ "
    echo " ██╔═══██╗██╔══██╗██╔════╝████╗  ██║██╔══██╗██║     ██╔════╝ ██╔═══██╗"
    echo " ██║   ██║██████╔╝███████╗██╔██╗ ██║███████║██║     ██║  ███╗██║   ██║"
    echo " ██║   ██║██╔═══╝ ██╔══╝  ██║╚██╗██║██╔══██║██║     ██║   ██║██║   ██║"
    echo " ╚██████╔╝██╗     ███████╗██║ ╚████║██║  ██║███████╗╚██████╔╝╚██████╔╝"
    echo "  ╚═════╝ ╚═╝     ╚══════╝╚═╝  ╚═══╝╚═╝  ╚══════╝ ╚═════╝  ╚═════╝ "
    echo "                      HEALTH CHECK UTILITY                             "
    echo -e "${NC}"
    
    # Check if base directory exists
    if [ ! -d "$BASE_DIR" ]; then
        echo -e "${RED}✗ Base directory not found: $BASE_DIR${NC}"
        exit 1
    fi
    
    # Get list of instances
    local instances_list; mapfile -t instances_list < <(find "$BASE_DIR" -maxdepth 1 -type d -name "openalgo[0-9]*" -printf "%f\n" 2>/dev/null | sort); local instances=("${instances_list[@]}")
    
    if [ ${#instances[@]} -eq 0 ]; then
        echo -e "${YELLOW}ℹ No OpenAlgo instances found in $BASE_DIR${NC}"
        exit 0
    fi
    
    # Handle command-line arguments
    if [ $# -eq 0 ]; then
        show_menu
    else
        local command="$1"
        if [ "$command" = "all" ]; then
            check_all_instances
        elif [ "$command" = "system" ]; then
            check_system_health
            print_summary
        elif [ -d "$BASE_DIR/$command" ]; then
            check_system_health
            check_instance "$command"
            print_summary
        else
            echo -e "${YELLOW}Usage: $0 [all|system|INSTANCE_NAME]${NC}"
            exit 1
        fi
    fi
    
    exit $?
}

main "$@"
