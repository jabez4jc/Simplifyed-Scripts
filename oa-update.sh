#!/bin/bash

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Configuration
BASE_DIR="/var/python/openalgo-flask"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
UPDATE_LOG="/tmp/update_${TIMESTAMP}.log"

# Function to log messages
log_message() {
    local message="$1"
    local color="$2"
    echo -e "${color}${message}${NC}" | tee -a "$UPDATE_LOG"
}

get_service_name() {
    local instance_dir="$1"
    local fallback_id="$2"
    local env_file="$instance_dir/.env"
    local domain=""

    if [ -f "$env_file" ]; then
        domain=$(sudo grep -E "^DOMAIN *=" "$env_file" | head -1 | cut -d'=' -f2- | tr -d "' \"\r")
    fi

    if [ -n "$domain" ]; then
        echo "openalgo-${domain//./-}"
    elif [[ "$fallback_id" == openalgo* ]]; then
        echo "$fallback_id"
    else
        echo "openalgo$fallback_id"
    fi
}

# Determine the remote default branch (origin/HEAD)
get_default_branch() {
    local instance_dir="$1"

    if [ ! -d "$instance_dir/.git" ]; then
        return 1
    fi

    cd "$instance_dir" || return 1

    local ref
    ref=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null)
    if [ -n "$ref" ]; then
        echo "${ref#refs/remotes/origin/}"
        return 0
    fi

    if git show-ref --verify --quiet refs/remotes/origin/main; then
        echo "main"
        return 0
    fi

    if git show-ref --verify --quiet refs/remotes/origin/master; then
        echo "master"
        return 0
    fi

    echo "main"
    return 0
}

# Function to check command status
# Locate a sibling utility script. Prefer the copy next to this one (a git
# checkout being run directly) over /usr/local/bin, so a freshly pulled repo
# doesn't silently run an older linked version.
find_helper_script() {
    local name="$1" here
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [ -f "$here/$name" ]; then
        echo "$here/$name"
    elif [ -f "/usr/local/bin/$name" ]; then
        echo "/usr/local/bin/$name"
    fi
}

check_status() {
    if [ $? -ne 0 ]; then
        log_message "Error: $1" "$RED"
        return 1
    fi
    return 0
}

# An update stops the service, then restarts it at the end. Anything that ends
# the script in between — a dropped SSH session, the Manager utility's request
# timing out, an unhandled error path — used to leave the instance stopped and
# nginx serving 502s until a human noticed. This brings it back up on the way
# out. (A SIGKILL, e.g. the OOM killer, cannot be trapped: check
# `journalctl -k | grep -i oom` if an instance is still found stopped.)
PENDING_RESTART_SERVICE=""

restore_stopped_service() {
    [ -n "$PENDING_RESTART_SERVICE" ] || return 0
    local svc="$PENDING_RESTART_SERVICE"
    PENDING_RESTART_SERVICE=""
    if ! systemctl is-active --quiet "$svc"; then
        log_message "\n⚠ Update did not finish — restarting $svc so the instance is not left down" "$YELLOW"
        sudo systemctl start "$svc" 2>&1 | tee -a "$UPDATE_LOG"
        sleep 2
        if systemctl is-active --quiet "$svc"; then
            log_message "✓ $svc restarted" "$GREEN"
        else
            log_message "❌ $svc could not be restarted — check: journalctl -u $svc -n 50" "$RED"
        fi
    fi
}

trap restore_stopped_service EXIT INT TERM

# gunicorn and eventlet are NOT project dependencies — the installers add them
# separately, so `uv sync` prunes them out of the venv and the service cannot
# start at all (nginx then 502s). (Re)install upstream's production pins from
# requirements-nginx.txt when either is missing or gunicorn predates 25.
# eventlet stays installed so OPENALGO_WORKER_CLASS = 'eventlet' still works.
ensure_gunicorn() {
    local venv_path="$1" gunicorn_ver pins

    gunicorn_ver=$("$venv_path/bin/gunicorn" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    if [ -n "$gunicorn_ver" ] && [ "${gunicorn_ver%%.*}" -ge 25 ] \
        && "$venv_path/bin/python" -c "import eventlet" >/dev/null 2>&1; then
        log_message "✓ gunicorn $gunicorn_ver (OK)" "$GREEN"
        return 0
    fi

    pins=$(grep -oE '^(gunicorn|eventlet)[=<>~!][^[:space:]#]*' "$(dirname "$venv_path")/requirements-nginx.txt" 2>/dev/null | sed "s/.*/'&'/" | tr '\n' ' ')
    [ -n "$pins" ] || pins="'gunicorn>=25.0,<26' 'eventlet==0.41.2'"
    log_message "⚠ gunicorn ${gunicorn_ver:-missing} / eventlet not as pinned. Installing $pins..." "$YELLOW"
    sudo bash -c "uv pip install --python \"$venv_path/bin/python\" $pins" 2>&1 | tee -a "$UPDATE_LOG"
    if [ -x "$venv_path/bin/gunicorn" ]; then
        log_message "✓ gunicorn installed" "$GREEN"
    else
        log_message "❌ gunicorn still missing — the service will NOT start" "$RED"
        return 1
    fi
    return 0
}

# Upstream's launcher (install/openalgo-gunicorn.sh, OpenAlgo 2.0.2.7+) picks
# the web server from OPENALGO_WORKER_CLASS in .env and defaults to eventlet.
# This fleet runs gthread, so add it when .env does not choose; an explicit
# 'eventlet' is left alone. Runs before the known-issue patcher, which keys on it.
ensure_worker_class_env() {
    local env_file="$1/.env"
    sudo test -f "$env_file" || return 0
    sudo grep -qE '^[[:space:]]*(export[[:space:]]+)?OPENALGO_WORKER_CLASS[[:space:]]*=' "$env_file" && return 0
    echo "OPENALGO_WORKER_CLASS = 'gthread'" | sudo tee -a "$env_file" > /dev/null
    log_message "  ✓ OPENALGO_WORKER_CLASS = 'gthread' added to .env" "$GREEN"
}

# Older installers sent "Connection: upgrade" on every request and had no
# /socket.io/ block. Under gthread's HTTP/1.1 keep-alive that shows up as
# truncated assets and 5xx (upstream issue #1807). Bring such a site config in
# line with the installers once; put the old file back if nginx -t rejects it.
fix_nginx_proxy_headers() {
    local instance_dir="$1" domain conf
    domain=$(sudo grep -E '^DOMAIN *=' "$instance_dir/.env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "'\" \r")
    conf="/etc/nginx/sites-available/$domain"
    { [ -n "$domain" ] && sudo test -f "$conf"; } || return 0
    sudo grep -q 'location /socket.io/' "$conf" && return 0

    sudo cp "$conf" "$conf.pre-gthread"
    sudo python3 - "$conf" <<'PYEOF'
import re, sys
path = sys.argv[1]
s = open(path).read()
for m in re.finditer(r'^([ \t]*)location / \{\n(.*?)^\1\}\n', s, re.S | re.M):
    body = m.group(2)
    pp = re.search(r'proxy_pass (http://unix:\S+);', body)
    if not pp:
        continue  # the port-80 redirect block
    ind, i2 = m.group(1), m.group(1) + "    "
    body = re.sub(r'(?m)^[ \t]*proxy_set_header Upgrade \$http_upgrade;\n', '', body)
    body = body.replace('proxy_set_header Connection "upgrade";', 'proxy_set_header Connection "";')
    lines = [f"proxy_pass {pp.group(1)};", "proxy_http_version 1.1;",
             "proxy_read_timeout 86400s;", "proxy_send_timeout 86400s;", "proxy_buffering off;",
             "proxy_set_header Upgrade $http_upgrade;", 'proxy_set_header Connection "upgrade";',
             "proxy_set_header Host $host;", "proxy_set_header X-Real-IP $remote_addr;",
             "proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;",
             "proxy_set_header X-Forwarded-Proto $scheme;"]
    sio = f"{ind}location /socket.io/ {{\n" + "".join(f"{i2}{l}\n" for l in lines) + f"{ind}}}\n\n"
    s = s[:m.start()] + sio + f"{ind}location / {{\n{body}{ind}}}\n" + s[m.end():]
    open(path, "w").write(s)
    break
PYEOF
    if sudo nginx -t >/dev/null 2>&1; then
        sudo systemctl reload nginx
        log_message "  ✓ nginx: /socket.io/ block added, plain keep-alive on / ($conf)" "$GREEN"
    else
        sudo cp "$conf.pre-gthread" "$conf"
        log_message "  ⚠ nginx proxy-header fix failed nginx -t; original config restored" "$YELLOW"
    fi
}

# Point the service at upstream's launcher. Upstream's own switch-worker.sh
# does it: backs up the unit, rewrites ExecStart, restarts, checks the page,
# Socket.IO and the running worker class, and restores the old unit by itself
# if any check fails. --force: oa-update is already a deliberate restart.
adopt_gthread_launcher() {
    local instance_dir="$1" service_name="$2"
    local switch="$instance_dir/install/switch-worker.sh"
    [ -f "$switch" ] || return 0   # checkout predates the launcher
    # --check: exit 0 only when .env asks for gthread and the unit isn't switched yet
    sudo bash "$switch" --check --service "$service_name" >/dev/null 2>&1 || return 0

    log_message "  Switching $service_name to the upstream gunicorn launcher (gthread)..." "$BLUE"
    sudo bash "$switch" --service "$service_name" --yes --force 2>&1 | tee -a "$UPDATE_LOG"
    case ${PIPESTATUS[0]} in
        0) log_message "✓ $service_name runs through install/openalgo-gunicorn.sh" "$GREEN" ;;
        1) log_message "⚠ Launcher switch failed its checks; previous service file restored and running" "$YELLOW" ;;
        2) log_message "❌ $service_name is not running after the launcher switch: journalctl -u $service_name -n 100" "$RED"
           return 1 ;;
        *) log_message "⚠ Launcher switch refused (see above); $service_name keeps its current service file" "$YELLOW" ;;
    esac
    return 0
}

sync_dependencies() {
    local instance_dir="$1"
    log_message "  Syncing dependencies with uv..." "$BLUE"

    local venv_path="$instance_dir/venv"
    if [ -d "$venv_path" ]; then
        local req_file
        req_file=$(get_requirements_file "$instance_dir")

        if [ -n "$req_file" ]; then
            # requirements-nginx.txt carries upstream's gunicorn/eventlet pins
            sudo bash -c "uv pip install --python \"$venv_path/bin/python\" -r \"$req_file\"" 2>&1 | tee -a "$UPDATE_LOG"
            local deps_status=${PIPESTATUS[0]}
        else
            # pyproject.toml-only project: sync first; ensure_gunicorn below adds gunicorn
            sudo bash -c "cd $instance_dir && env UV_PROJECT_ENVIRONMENT=\"$venv_path\" UV_PYTHON=/usr/bin/python3 uv sync" 2>&1 | tee -a "$UPDATE_LOG"
            local deps_status=${PIPESTATUS[0]}
        fi

        if [ $deps_status -eq 0 ]; then
            log_message "✓ Dependencies updated" "$GREEN"
        else
            log_message "⚠ Dependency sync had issues (non-critical)" "$YELLOW"
        fi

        # `uv sync` above prunes gunicorn (it is not a project dependency), so
        # this must be able to INSTALL it, not merely version-check it.
        ensure_gunicorn "$venv_path"

        # Fix permissions
        sudo chown -R www-data:www-data "$venv_path"
    else
        log_message "⚠ Virtual environment not found, skipping dependency sync" "$YELLOW"
    fi
}

# Upstream's migrations, run as www-data with the instance venv, as upstream's
# own update.sh does. Run as root they left root-owned DB/-wal/-shm files the
# app (www-data) cannot write: "attempt to write a readonly database".
run_migrations() {
    local instance_dir="$1"
    if [ ! -f "$instance_dir/upgrade/migrate_all.py" ]; then
        log_message "⚠ Migration script not found, skipping" "$YELLOW"
        return 0
    fi
    log_message "  Running migrations..." "$BLUE"
    sudo -u www-data env HOME="$instance_dir/tmp" \
        bash -c "cd '$instance_dir' && '$instance_dir/venv/bin/python' upgrade/migrate_all.py" 2>&1 | tee -a "$UPDATE_LOG"
    if [ "${PIPESTATUS[0]}" -eq 0 ]; then
        log_message "✓ Migrations completed" "$GREEN"
    else
        log_message "⚠ Migration script reported issues" "$YELLOW"
    fi
}

# The git pull/reset reverts both overlays, so they must be re-applied after
# every code change (update or rollback).
reapply_overlays() {
    local instance_dir="$1"
    # Re-apply known-issue mitigations. The git pull above reverts them, so this
    # must run on every update or the instance comes back with the upstream bug.
    local patch_script
    patch_script=$(find_helper_script "oa-patch-known-issues.sh")
    if [ -n "$patch_script" ]; then
        log_message "  Applying known-issue mitigations..." "$BLUE"
        sudo bash "$patch_script" "$instance_dir" 2>&1 | tee -a "$UPDATE_LOG"
    else
        log_message "⚠ oa-patch-known-issues.sh not found - upstream mitigations NOT applied" "$YELLOW"
    fi

    # Re-apply branding. The pull (or its reset --hard fallback) restores
    # upstream's frontend/dist, so this must run on every update or the instance
    # comes back OpenAlgo-branded. Every instance is branded (and marked), also
    # ones installed before branding existed, unless it opted out: installs with
    # --no-branding / BRANDING=n carry .simplifyed-no-branding.
    if [ -f "$instance_dir/.simplifyed-no-branding" ]; then
        log_message "  Branding: off for this instance (.simplifyed-no-branding)" "$BLUE"
    else
        local brand_script
        brand_script=$(find_helper_script "oa-apply-branding.sh")
        if [ -n "$brand_script" ]; then
            log_message "  Applying Simplifyed branding..." "$BLUE"
            sudo bash "$brand_script" "$instance_dir" 2>&1 | tee -a "$UPDATE_LOG"
        else
            log_message "⚠ oa-apply-branding.sh not found - instance will show OpenAlgo branding" "$YELLOW"
        fi
    fi
}

get_requirements_file() {
    local instance_dir="$1"

    if [ -f "$instance_dir/requirements-nginx.txt" ]; then
        echo "$instance_dir/requirements-nginx.txt"
        return 0
    fi

    if [ -f "$instance_dir/requirements.txt" ]; then
        echo "$instance_dir/requirements.txt"
        return 0
    fi

    return 1
}

ensure_uv() {
    if command -v uv >/dev/null 2>&1; then
        return 0
    fi

    log_message "uv not found, installing..." "$YELLOW"
    if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get update -y > /dev/null 2>&1
        sudo apt-get install -y uv > /dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
        sudo yum install -y uv > /dev/null 2>&1
    else
        log_message "❌ Unable to install uv (unsupported package manager)" "$RED"
        return 1
    fi

    if command -v uv >/dev/null 2>&1; then
        log_message "✓ uv installed" "$GREEN"
        return 0
    fi

    log_message "❌ uv installation failed" "$RED"
    return 1
}

# Function to get git status
get_git_status() {
    local instance_dir="$1"
    
    if [ ! -d "$instance_dir/.git" ]; then
        return 1
    fi
    
    cd "$instance_dir" || return 1
    local branch; branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
    local remote; remote=$(git config --get remote.origin.url 2>/dev/null)
    local commit; commit=$(git rev-parse --short HEAD 2>/dev/null)
    
    echo "$branch|$remote|$commit"
}

# Pre-update backups: what a rollback (and oa-repair) restores. On disk, not in
# /tmp: Ubuntu 26.04 mounts /tmp as a 2 GB tmpfs, in RAM, which ~850 MB of
# databases per instance overflowed (the copies failed half-way), and a reboot
# emptied it. Older versions of this script used /tmp/openalgo_backup_*.
PRE_UPDATE_DIR="/var/backups/openalgo/pre-update"

# Run with the service stopped: closed databases copy consistently. Prints the
# backup path on stdout (the caller captures it - log to stderr only). Fails,
# leaving nothing behind, when space is short or any copy fails.
backup_before_update() {
    local instance_name="$1"
    local instance_dir="$BASE_DIR/$instance_name"
    local backup_dir="$PRE_UPDATE_DIR/openalgo_backup_${instance_name}_${TIMESTAMP}"
    local dbs=() f need avail ok=1

    log_message "  Creating pre-update backup..." "$BLUE" >&2
    sudo mkdir -p -m 700 "$PRE_UPDATE_DIR" || return 1

    # Top-level DB files only: skips damaged-*/backup_before_restore_* folders
    # and Historify's DuckDB (often GBs of re-downloadable market data, which a
    # rollback then leaves as it is).
    while IFS= read -r -d '' f; do dbs+=("$f"); done \
        < <(sudo find "$instance_dir/db" -maxdepth 1 -type f ! -name '*.duckdb*' -print0 2>/dev/null)

    need=$(sudo du -cb "$instance_dir/.env" "$instance_dir/.sample.env" "${dbs[@]}" 2>/dev/null | tail -1 | cut -f1)
    avail=$(df -B1 --output=avail "$PRE_UPDATE_DIR" | tail -1)
    if [ $(( ${need:-0} + 512 * 1024 * 1024 )) -gt "${avail:-0}" ]; then   # keep 512 MB free
        log_message "❌ Not enough disk for the pre-update backup: needs $(numfmt --to=iec "${need:-0}") + 512M, $(numfmt --to=iec "${avail:-0}") free in $PRE_UPDATE_DIR" "$RED" >&2
        return 1
    fi

    # Holds .env and openalgo.db (API keys, broker tokens): root-only
    sudo mkdir -m 700 "$backup_dir" && sudo mkdir "$backup_dir/db" || ok=0
    for f in "$instance_dir/.env" "$instance_dir/.sample.env"; do
        [ "$ok" = 1 ] && [ -f "$f" ] && { sudo cp -p "$f" "$backup_dir/" || ok=0; }
    done
    for f in "${dbs[@]}"; do
        [ "$ok" = 1 ] && { sudo cp -p "$f" "$backup_dir/db/" || ok=0; }
    done
    # The code to return to on rollback
    [ "$ok" = 1 ] && sudo git -c safe.directory="$instance_dir" -C "$instance_dir" rev-parse HEAD 2>/dev/null \
        | sudo tee "$backup_dir/COMMIT" > /dev/null
    [ -s "$backup_dir/COMMIT" ] || ok=0
    if [ "$ok" != 1 ]; then
        sudo rm -rf "$backup_dir"
        log_message "❌ Pre-update backup could not be written ($backup_dir)" "$RED" >&2
        return 1
    fi

    # Keep only this backup for the instance (older ones here and in /tmp)
    for f in "$PRE_UPDATE_DIR"/openalgo_backup_"${instance_name}"_* /tmp/openalgo_backup_"${instance_name}"_*; do
        [ -d "$f" ] && [ "$f" != "$backup_dir" ] && sudo rm -rf "$f"
    done

    echo "$backup_dir"
}

# The new .sample.env, with every key the old .env sets replaced by the old
# line VERBATIM (secrets may hold any character - the earlier per-key re.sub
# read backslashes in them as escapes), then the old keys the sample lacks
# (DOMAIN, custom ones). Version and Historify path keys track the sample.
# Written to a 600 temp file and renamed: never a half-written .env.
# Args: sample old out.
ENV_REBUILD='
import os, re, sys
sample, old, out = sys.argv[1:4]
skip = {"ENV_CONFIG_VERSION", "HISTORIFY_DATABASE_URL", "HISTORICAL_DATABASE_URL",
        "HISTORIFY_DB_URL", "HISTORIFY_DB_PATH", "HISTORIFY_DUCKDB_PATH"}
key = re.compile(r"^([A-Z_][A-Z0-9_]*)[ \t]*=")
def read(path):
    with open(path, encoding="utf-8", errors="surrogateescape") as f:
        return f.read().splitlines()
new = read(sample)
sample_keys = {m.group(1) for m in map(key.match, new) if m}
kept = {}
for line in read(old):
    m = key.match(line)
    if m and m.group(1) not in skip:
        kept[m.group(1)] = line          # a later line wins, as for the app
lines = [kept.get(m.group(1), l) if m else l for l, m in ((l, key.match(l)) for l in new)]
lines += [l for k, l in kept.items() if k not in sample_keys]
tmp = out + ".new"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape") as f:
    f.write("\n".join(lines) + "\n")
os.replace(tmp, out)
'

# Refresh .env from .sample.env and overlay values from backup (skip ENV_CONFIG_VERSION)
refresh_env_from_sample() {
    local instance_dir="$1"
    local backup_dir="$2"
    local env_file="$instance_dir/.env"
    local sample_env="$instance_dir/.sample.env"
    local old_env="$backup_dir/.env"

    if [ ! -f "$sample_env" ]; then
        log_message "⚠ .sample.env not found, keeping current .env" "$YELLOW"
        return 0
    fi

    if [ ! -f "$old_env" ]; then
        if [ ! -f "$env_file" ]; then
            sudo cp "$sample_env" "$env_file"
            sudo chown www-data:www-data "$env_file"
            sudo chmod 600 "$env_file"
            log_message "    ✓ .env created from .sample.env" "$GREEN"
            return 0
        fi

        log_message "⚠ Previous .env backup not found, keeping current .env" "$YELLOW"
        return 0
    fi

    if ! sudo python3 -c "$ENV_REBUILD" "$sample_env" "$old_env" "$env_file"; then
        log_message "⚠ .env could not be rebuilt from .sample.env - current .env kept" "$YELLOW"
        return 0
    fi
    sudo chown www-data:www-data "$env_file"
    sudo chmod 600 "$env_file"

    log_message "    ✓ .env refreshed from .sample.env and updated from backup" "$GREEN"
    return 0
}

# Sync ENV_CONFIG_VERSION from .sample.env directly into .env.
# Called as a standalone step so it always runs regardless of refresh_env_from_sample outcome.
sync_env_version() {
    local instance_dir="$1"
    local sample_env="$instance_dir/.sample.env"
    local env_file="$instance_dir/.env"

    if ! sudo test -f "$sample_env" || ! sudo test -f "$env_file"; then
        return 0
    fi

    local sample_ver
    sample_ver=$(sudo grep -E "^ENV_CONFIG_VERSION *=" "$sample_env" | head -1 | cut -d'=' -f2- | tr -d "' \"\r")
    if [ -z "$sample_ver" ]; then
        log_message "  ⚠ ENV_CONFIG_VERSION not found in .sample.env" "$YELLOW"
        return 0
    fi

    local current_ver
    current_ver=$(sudo grep -E "^ENV_CONFIG_VERSION *=" "$env_file" | head -1 | cut -d'=' -f2- | tr -d "' \"\r")

    if [ "$current_ver" = "$sample_ver" ]; then
        log_message "  ✓ ENV_CONFIG_VERSION already at $sample_ver" "$GREEN"
        return 0
    fi

    if sudo grep -qE "^ENV_CONFIG_VERSION *=" "$env_file"; then
        sudo sed -i -E "s|^ENV_CONFIG_VERSION *=.*|ENV_CONFIG_VERSION = '${sample_ver}'|" "$env_file"
    else
        echo "ENV_CONFIG_VERSION = '${sample_ver}'" | sudo tee -a "$env_file" > /dev/null
    fi
    log_message "  ✓ ENV_CONFIG_VERSION updated: ${current_ver:-missing} → $sample_ver" "$GREEN"
}

ensure_historify_db() {
    local instance_dir="$1"
    local env_file="$instance_dir/.env"
    local value=""

    for candidate in HISTORIFY_DATABASE_URL HISTORICAL_DATABASE_URL HISTORIFY_DB_URL HISTORIFY_DB_PATH HISTORIFY_DUCKDB_PATH; do
        value=$(sudo grep -E "^${candidate} *=" "$env_file" | head -1 | cut -d'=' -f2- | tr -d "' \"\\r")
        [ -n "$value" ] && break
    done

    if [ -z "$value" ]; then
        return 0
    fi

    # Strip quotes
    value="${value%\"}"
    value="${value#\"}"
    value="${value%\'}"
    value="${value#\'}"

    local path="$value"
    if [[ "$path" == *"://"* ]]; then
        path=$(echo "$path" | sed -E 's|^[a-zA-Z0-9+.-]+://+||')
    fi

    local file_path=""
    if [[ "$path" == /db/* ]]; then
        file_path="$instance_dir/${path#/}"
    elif [[ "$path" == db/* ]]; then
        file_path="$instance_dir/$path"
    elif [[ "$path" == /* ]]; then
        file_path="$path"
    else
        file_path="$instance_dir/$path"
    fi

    local dir_path
    dir_path=$(dirname "$file_path")
    sudo mkdir -p "$dir_path"
    sudo chown www-data:www-data "$dir_path"
    # A zero-byte file is not a valid DuckDB database - OpenAlgo creates a
    # proper one itself when the file is absent, so never leave an empty one.
    if sudo test -f "$file_path" && ! sudo test -s "$file_path"; then
        sudo rm -f "$file_path"
        log_message "  ✓ Removed empty $(basename "$file_path") (OpenAlgo recreates it)" "$GREEN"
    elif sudo test -f "$file_path"; then
        sudo chown www-data:www-data "$file_path"
    fi
}

# VALID_BROKERS tracks upstream: take it from the .sample.env just pulled, so
# brokers added upstream become selectable without a change to these scripts.
# (refresh_env_from_sample would otherwise carry the old list forward.)
sync_supported_brokers() {
    local env_file="$1" brokers
    local sample_env; sample_env="$(dirname "$env_file")/.sample.env"
    sudo test -f "$env_file" || return 0
    brokers=$(sudo grep -E "^VALID_BROKERS *=" "$sample_env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "' \"\r")
    [[ "$brokers" =~ ^[a-z0-9_,]+$ ]] || return 0

    if sudo grep -q -E "^VALID_BROKERS[[:space:]]*=" "$env_file"; then
        sudo sed -i -E "s|^VALID_BROKERS[[:space:]]*=.*|VALID_BROKERS = '$brokers'|g" "$env_file"
    else
        echo "VALID_BROKERS = '$brokers'" | sudo tee -a "$env_file" > /dev/null
    fi
    log_message "  ✓ VALID_BROKERS synced from .sample.env ($(tr ',' '\n' <<< "$brokers" | wc -l | tr -d ' ') brokers)" "$GREEN"
}

ensure_instance_runtime_layout() {
    local instance_dir="$1"

    sudo mkdir -p \
        "$instance_dir/db" \
        "$instance_dir/tmp" \
        "$instance_dir/tmp/numba_cache" \
        "$instance_dir/tmp/matplotlib" \
        "$instance_dir/strategies/scripts" \
        "$instance_dir/strategies/examples" \
        "$instance_dir/log/strategies" \
        "$instance_dir/keys" || return 1

    sudo chown -R www-data:www-data \
        "$instance_dir/db" \
        "$instance_dir/tmp" \
        "$instance_dir/strategies" \
        "$instance_dir/log" \
        "$instance_dir/keys" || return 1

    if [ -f "$instance_dir/.env" ]; then
        sudo chown www-data:www-data "$instance_dir/.env" || return 1
        sudo chmod 600 "$instance_dir/.env" || return 1
    fi

    sudo chmod 755 \
        "$instance_dir/db" \
        "$instance_dir/tmp" \
        "$instance_dir/tmp/numba_cache" \
        "$instance_dir/tmp/matplotlib" \
        "$instance_dir/strategies" \
        "$instance_dir/strategies/scripts" \
        "$instance_dir/strategies/examples" \
        "$instance_dir/log" \
        "$instance_dir/log/strategies" || return 1

    sudo chmod 700 "$instance_dir/keys" || return 1
}

# Function to update single instance
update_instance() {
    local instance_name="$1"
    local instance_dir="$BASE_DIR/$instance_name"
    local instance_num; instance_num=$(echo "$instance_name" | sed 's/[^0-9]*//g')
    local service_name
    service_name=$(get_service_name "$instance_dir" "$instance_num")
    
    log_message "\n--- Updating Instance: $instance_name ---" "$BLUE"
    
    # Check if instance directory exists
    if [ ! -d "$instance_dir" ]; then
        log_message "❌ Instance directory not found: $instance_dir" "$RED"
        return 1
    fi

    # Mark repo safe for root to avoid "dubious ownership" errors
    sudo git config --global --add safe.directory "$instance_dir" 2>/dev/null
    
    # Get current git status
    local git_status; git_status=$(get_git_status "$instance_dir")
    if [ $? -eq 0 ]; then
        IFS='|' read -r branch remote commit <<< "$git_status"
        log_message "Current branch: $branch" "$BLUE"
        log_message "Current commit: $commit" "$BLUE"
    else
        log_message "❌ Not a git repository: $instance_dir" "$RED"
        return 1
    fi
    
    local env_file="$instance_dir/.env"

    # Ensure uv is available
    ensure_uv || return 1
    
    # Check service status before update
    local was_running=false
    if systemctl is-active --quiet "$service_name"; then
        was_running=true
        PENDING_RESTART_SERVICE="$service_name"
        log_message "  Stopping service: $service_name" "$BLUE"
        sudo systemctl stop "$service_name"
        check_status "Failed to stop service" || return 1
        
        # Wait for service to stop
        sleep 2
    fi

    # Backup after the stop, so the databases are closed and copy consistently.
    # No backup, no update: a rollback must have something whole to restore.
    local backup_dir
    if ! backup_dir=$(backup_before_update "$instance_name"); then
        log_message "❌ $instance_name not updated (no pre-update backup)" "$RED"
        [ "$was_running" = true ] && sudo systemctl start "$service_name"
        return 1
    fi
    
    # Fetch latest changes
    log_message "  Fetching latest changes..." "$BLUE"
    cd "$instance_dir" || return 1
    sudo git fetch --prune origin 2>&1 | tee -a "$UPDATE_LOG"
    local fetch_status=${PIPESTATUS[0]}
    if [ $fetch_status -ne 0 ]; then
        log_message "Error: Failed to fetch updates" "$RED"
        [ "$was_running" = true ] && sudo systemctl start "$service_name"
        return 1
    fi

    # Resolve remote default branch after fetch
    local default_branch
    default_branch=$(get_default_branch "$instance_dir")
    if [ -z "$default_branch" ]; then
        default_branch="main"
    fi
    log_message "  Using remote default branch: $default_branch" "$BLUE"

    # OA_UPDATE_TAG (set by oa-auto-update.sh / `oa update`) pins the update to a
    # GitHub release tag instead of the tip of the default branch. Resolved to a
    # commit: merging an annotated tag would never fast-forward.
    local target="origin/$default_branch"
    if [ -n "${OA_UPDATE_TAG:-}" ]; then
        sudo git fetch --force origin "refs/tags/$OA_UPDATE_TAG:refs/tags/$OA_UPDATE_TAG" 2>&1 | tee -a "$UPDATE_LOG"
        target=$(git rev-parse --verify --quiet "refs/tags/$OA_UPDATE_TAG^{commit}")
        if [ -z "$target" ]; then
            log_message "❌ Release tag $OA_UPDATE_TAG not found" "$RED"
            [ "$was_running" = true ] && sudo systemctl start "$service_name"
            return 1
        fi
        log_message "  Target release: $OA_UPDATE_TAG ($(git rev-parse --short "$target"))" "$BLUE"
    fi

    # Ensure we are on the default branch
    local current_branch
    current_branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
    if [ "$current_branch" != "$default_branch" ]; then
        log_message "  Switching to $default_branch..." "$BLUE"
        sudo git checkout "$default_branch" 2>&1 | tee -a "$UPDATE_LOG"
        if [ $? -ne 0 ]; then
            log_message "❌ Unable to checkout $default_branch (local changes?)" "$RED"
            [ "$was_running" = true ] && sudo systemctl start "$service_name"
            return 1
        fi
    fi

    # Skip if HEAD already contains the target (never move an instance backwards)
    local current_hash
    current_hash=$(git rev-parse --short HEAD 2>/dev/null)
    if [ -n "$current_hash" ] && git merge-base --is-ancestor "$target" HEAD 2>/dev/null; then
        local dirty=""
        if ! git diff --quiet || ! git diff --cached --quiet; then
            dirty=" (local changes present)"
        fi
        log_message "✓ Already up to date at $current_hash$dirty — refreshing environment and runtime" "$GREEN"
        log_message "  Refreshing .env configuration..." "$BLUE"
        refresh_env_from_sample "$instance_dir" "$backup_dir"
        sync_env_version "$instance_dir"
        ensure_worker_class_env "$instance_dir"
        fix_nginx_proxy_headers "$instance_dir"
        sync_supported_brokers "$env_file"
        ensure_historify_db "$instance_dir"
        log_message "  Ensuring runtime directories and permissions..." "$BLUE"
        if ensure_instance_runtime_layout "$instance_dir"; then
            log_message "✓ Runtime directories refreshed" "$GREEN"
        else
            log_message "⚠ Failed to refresh runtime directories/permissions" "$YELLOW"
        fi

        # New mitigations and branding fixes reach current instances too
        reapply_overlays "$instance_dir"

        # Ensure the venv can actually run the service before restarting it.
        local venv_path="$instance_dir/venv"
        if [ -d "$venv_path" ]; then
            ensure_gunicorn "$venv_path"
            sudo chown -R www-data:www-data "$venv_path"
        fi

        if [ "$was_running" = true ]; then
            log_message "  Restarting service: $service_name" "$BLUE"
            sudo systemctl restart "$service_name"
            sleep 3
            if systemctl is-active --quiet "$service_name"; then
                log_message "✓ Service restarted successfully" "$GREEN"
                sudo systemctl reload nginx
                adopt_gthread_launcher "$instance_dir" "$service_name" || return 1
            else
                log_message "❌ Service failed to restart" "$RED"
            fi
            # Same check-and-fix as after a real update (DBs, .env DB paths, service)
            local repair_script
            repair_script=$(find_helper_script "oa-repair.sh")
            if [ -n "$repair_script" ]; then
                sudo bash "$repair_script" "$instance_name" 2>&1 | tee -a "$UPDATE_LOG"
                [ "${PIPESTATUS[0]}" -ne 2 ] || return 1
            fi
        fi
        return 0
    fi
    
    # Show available updates
    log_message "\n  Available updates:" "$BLUE"
    sudo git log --oneline HEAD.."$target" -10 2>/dev/null | while read -r line; do
        log_message "    $line" "$BLUE"
    done
    
    # Merge/rebase latest changes
    log_message "  Pulling latest changes..." "$BLUE"
    sudo git merge --ff-only "$target" 2>&1 | tee -a "$UPDATE_LOG"
    local pull_status=${PIPESTATUS[0]}
    if [ $pull_status -ne 0 ]; then
        log_message "⚠ Fast-forward failed. Forcing reset to $target (local changes will be discarded)." "$YELLOW"
        sudo git fetch --prune origin 2>&1 | tee -a "$UPDATE_LOG"
        local refetch_status=${PIPESTATUS[0]}
        if [ $refetch_status -ne 0 ]; then
            log_message "Error: Failed to re-fetch updates" "$RED"
            [ "$was_running" = true ] && sudo systemctl start "$service_name"
            return 1
        fi
        sudo git reset --hard "$target" 2>&1 | tee -a "$UPDATE_LOG"
        local reset_status=${PIPESTATUS[0]}
        if [ $reset_status -ne 0 ]; then
            log_message "❌ Force reset failed. Backup saved at: $backup_dir" "$RED"
            [ "$was_running" = true ] && sudo systemctl start "$service_name"
            return 1
        fi
    fi
    
    # Get new commit
    local new_commit; new_commit=$(git rev-parse --short HEAD 2>/dev/null)
    log_message "✓ Updated to commit: $new_commit" "$GREEN"
    
    sync_dependencies "$instance_dir"

    # Merge .env file changes
    log_message "  Refreshing .env configuration..." "$BLUE"
    refresh_env_from_sample "$instance_dir" "$backup_dir"
    sync_env_version "$instance_dir"
    ensure_worker_class_env "$instance_dir"
    fix_nginx_proxy_headers "$instance_dir"
    sync_supported_brokers "$env_file"
    ensure_historify_db "$instance_dir"

    log_message "  Ensuring runtime directories and permissions..." "$BLUE"
    if ensure_instance_runtime_layout "$instance_dir"; then
        log_message "✓ Runtime directories refreshed" "$GREEN"
    else
        log_message "⚠ Failed to refresh runtime directories/permissions" "$YELLOW"
    fi
    
    run_migrations "$instance_dir"

    reapply_overlays "$instance_dir"

    # Interim eventlet → raw gthread flags, so this restart never boots eventlet
    # (WhatsApp wedge). adopt_gthread_launcher below then moves it to the launcher.
    local service_file="/etc/systemd/system/${service_name}.service"
    if [ -f "$service_file" ] && sudo grep -q -- '--worker-class eventlet' "$service_file"; then
        log_message "  Migrating systemd service from eventlet → gthread..." "$BLUE"
        sudo sed -i \
            -e 's/--worker-class eventlet/--worker-class gthread/' \
            -e '/-w 1 \\/a\    --threads 4 \\' \
            -e 's/--timeout [0-9]\+ \\/--timeout 120 \\/' \
            "$service_file"
        sudo systemctl daemon-reload
        log_message "✓ Systemd service migrated to gthread" "$GREEN"
    fi

    # Restart service
    if [ "$was_running" = true ]; then
        log_message "  Restarting service: $service_name" "$BLUE"
        sudo systemctl start "$service_name"
        check_status "Failed to start service" || return 1

        # Wait for service to be ready
        sleep 3

        # Verify service is running
        if systemctl is-active --quiet "$service_name"; then
            PENDING_RESTART_SERVICE=""
            log_message "✓ Service restarted successfully" "$GREEN"
            sudo systemctl reload nginx
        else
            log_message "❌ Service failed to restart!" "$RED"
            log_message "Backup available at: $backup_dir" "$YELLOW"
            return 1
        fi

        # systemd reporting "active" is NOT proof the app serves, and a damaged
        # or root-owned database only shows once the app touches it. oa-repair.sh
        # checks the databases, ownership and an end-to-end request, fixes what
        # it can, and exits 2 only if the instance is still broken.
        local repair_script
        repair_script=$(find_helper_script "oa-repair.sh")
        if [ -n "$repair_script" ]; then
            log_message "  Verifying databases and service..." "$BLUE"
            sleep 20   # let the app open its databases before judging
            sudo bash "$repair_script" "$instance_name" 2>&1 | tee -a "$UPDATE_LOG"
            if [ "${PIPESTATUS[0]}" -eq 2 ]; then
                log_message "❌ Update left $instance_name NOT serving requests!" "$RED"
                log_message "   Roll back: sudo ./oa-update.sh rollback $backup_dir $instance_name" "$YELLOW"
                return 1
            fi
            log_message "✓ Instance verified" "$GREEN"
        else
            log_message "⚠ oa-repair.sh not found - could not verify the instance" "$YELLOW"
        fi
    fi

    # After the health gate, so a failed switch is judged against a known-good start
    if [ "$was_running" = true ]; then
        adopt_gthread_launcher "$instance_dir" "$service_name" || return 1
    fi

    log_message "✓ Instance updated successfully" "$GREEN"
    log_message "  Backup preserved at: $backup_dir" "$BLUE"
    return 0
}

# Function to dry-run update (show what would be updated)
dry_run_update() {
    local instance_name="$1"
    local instance_dir="$BASE_DIR/$instance_name"
    
    log_message "\n--- Dry-run: $instance_name ---" "$BLUE"
    
    if [ ! -d "$instance_dir/.git" ]; then
        log_message "❌ Not a git repository" "$RED"
        return 1
    fi
    
    cd "$instance_dir" || return 1
    
    log_message "Current status:" "$BLUE"
    sudo git status 2>&1 | head -10 | tee -a "$UPDATE_LOG"
    
    log_message "\nFetching remote changes..." "$BLUE"
    sudo git fetch --prune origin 2>&1 | tail -2 | tee -a "$UPDATE_LOG"

    local default_branch
    default_branch=$(get_default_branch "$instance_dir")
    if [ -z "$default_branch" ]; then
        default_branch="main"
    fi
    log_message "Remote default branch: $default_branch" "$BLUE"
    
    log_message "\nChanges available:" "$BLUE"
    sudo git log --oneline HEAD..origin/"$default_branch" -20 2>/dev/null | tee -a "$UPDATE_LOG"
    
    # Compare commits, not working trees: branded instances always have local
    # modifications to frontend/dist, which is not an available update.
    if [ "$(git rev-parse HEAD 2>/dev/null)" = "$(git rev-parse origin/"$default_branch" 2>/dev/null)" ]; then
        log_message "\n✓ Already up to date" "$GREEN"
    else
        log_message "\n⚠ Updates available from remote" "$YELLOW"
    fi
}

# Interactive menu
show_menu() {
    echo ""
    log_message "=== UPDATE OPTIONS ===" "$BLUE"
    
    # Get list of instances
    local instances_list; mapfile -t instances_list < <(find "$BASE_DIR" -maxdepth 1 -type d -name "openalgo[0-9]*" -printf "%f\n" 2>/dev/null | sort); local instances=("${instances_list[@]}")
    
    if [ ${#instances[@]} -eq 0 ]; then
        log_message "❌ No OpenAlgo instances found in $BASE_DIR" "$RED"
        return 1
    fi
    
    echo "Available instances:"
    local i=1
    for inst in "${instances[@]}"; do
        echo "$i) $inst"
        ((i++))
    done
    echo "$i) 🚀 Update ALL instances"
    echo "$((i+1))) Dry-run check (show available updates)"
    echo "$((i+2))) Exit"
    echo ""
    
    local total_options=$((i+2))
    read -p "Select option [1-$total_options]: " choice
    
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > total_options )); then
        log_message "Invalid choice" "$RED"
        return 1
    fi
    
    if [ $choice -eq $i ]; then
        update_all_instances
    elif [ $choice -eq $((i+1)) ]; then
        show_dry_run_menu
    elif [ $choice -eq $((i+2)) ]; then
        exit 0
    else
        local selected="${instances[$((choice - 1))]}"
        update_instance "$selected"
    fi
}

# Update all instances
update_all_instances() {
    log_message "Starting batch update of all instances..." "$BLUE"
    
    local instances_list; mapfile -t instances_list < <(find "$BASE_DIR" -maxdepth 1 -type d -name "openalgo[0-9]*" -printf "%f\n" 2>/dev/null | sort); local instances=("${instances_list[@]}")
    local success=0
    local failed=0
    
    for instance in "${instances[@]}"; do
        if update_instance "$instance"; then
            ((success++))
        else
            ((failed++))
        fi
        sleep 2
    done
    
    log_message "\n╔════════════════════════════════════╗" "$BLUE"
    log_message "║   BATCH UPDATE COMPLETE            ║" "$BLUE"
    log_message "╚════════════════════════════════════╝" "$BLUE"
    
    log_message "Successfully updated: $success instance(s)" "$GREEN"
    if [ $failed -gt 0 ]; then
        log_message "Failed to update: $failed instance(s)" "$RED"
        return 1
    fi
}

# Dry-run menu
show_dry_run_menu() {
    echo ""
    log_message "=== DRY-RUN OPTIONS ===" "$BLUE"
    
    local instances_list; mapfile -t instances_list < <(find "$BASE_DIR" -maxdepth 1 -type d -name "openalgo[0-9]*" -printf "%f\n" 2>/dev/null | sort); local instances=("${instances_list[@]}")
    
    if [ ${#instances[@]} -eq 0 ]; then
        return 1
    fi
    
    echo "Select instance to check:"
    local i=1
    for inst in "${instances[@]}"; do
        echo "$i) $inst"
        ((i++))
    done
    echo "$i) Check ALL instances"
    echo ""
    
    read -p "Select option [1-$i]: " choice
    
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > i )); then
        log_message "Invalid choice" "$RED"
        return 1
    fi
    
    if [ $choice -eq $i ]; then
        for instance in "${instances[@]}"; do
            dry_run_update "$instance"
            echo ""
        done
    else
        local selected="${instances[$((choice - 1))]}"
        dry_run_update "$selected"
    fi
}

# Rollback to backup
rollback_instance() {
    local backup_dir="$1"
    local instance_name="$2"
    local instance_dir="$BASE_DIR/$instance_name"
    local instance_num; instance_num=$(echo "$instance_name" | sed 's/[^0-9]*//g')
    local service_name
    service_name=$(get_service_name "$instance_dir" "$instance_num")
    
    if [ ! -d "$backup_dir" ]; then
        log_message "❌ Backup directory not found: $backup_dir" "$RED"
        return 1
    fi
    
    log_message "\n⚠ Rolling back $instance_name from backup..." "$YELLOW"
    
    # Stop service
    if systemctl is-active --quiet "$service_name"; then
        log_message "  Stopping service..." "$BLUE"
        sudo systemctl stop "$service_name"
        sleep 2
    fi
    
    # Restore the code the backup was taken from, with its dependencies and
    # overlays. Without this a "rollback" left the new code on the old database.
    if [ -f "$backup_dir/COMMIT" ]; then
        local commit; commit=$(cat "$backup_dir/COMMIT")
        sudo git config --global --add safe.directory "$instance_dir" 2>/dev/null
        log_message "  Restoring code to ${commit:0:7}..." "$BLUE"
        sudo git -C "$instance_dir" reset --hard "$commit" 2>&1 | tee -a "$UPDATE_LOG"
        [ "${PIPESTATUS[0]}" -eq 0 ] || log_message "❌ Could not reset code to $commit" "$RED"
        sync_dependencies "$instance_dir"
        reapply_overlays "$instance_dir"
    else
        log_message "⚠ Backup has no COMMIT record - restoring data only, code unchanged" "$YELLOW"
    fi

    # Restore .env if available
    if [ -f "$backup_dir/.env" ]; then
        log_message "  Restoring .env..." "$BLUE"
        sudo cp "$backup_dir/.env" "$instance_dir/"
    fi
    
    # Restore database if available
    if [ -d "$backup_dir/db" ]; then
        log_message "  Restoring database..." "$BLUE"
        # Replace only what was backed up (Historify's DuckDB is not), together
        # with the live -wal/-shm that belong to the files being replaced.
        sudo mkdir -p "$instance_dir/db"
        local f
        for f in "$backup_dir"/db/*; do
            [ -f "$f" ] || continue
            sudo rm -f "$instance_dir/db/$(basename "$f")"{,-wal,-shm,-journal}
        done
        sudo cp -p "$backup_dir"/db/* "$instance_dir/db/" 2>/dev/null
        sudo chown -R www-data:www-data "$instance_dir/db"
    fi
    
    # Restart service
    log_message "  Restarting service..." "$BLUE"
    sudo systemctl start "$service_name"
    sleep 2
    
    if ! systemctl is-active --quiet "$service_name"; then
        log_message "❌ Service failed to restart after rollback" "$RED"
        return 1
    fi
    local repair_script
    repair_script=$(find_helper_script "oa-repair.sh")
    if [ -n "$repair_script" ]; then
        sleep 20
        sudo bash "$repair_script" "$instance_name" 2>&1 | tee -a "$UPDATE_LOG"
        if [ "${PIPESTATUS[0]}" -eq 2 ]; then
            log_message "❌ Rolled back, but $instance_name is still not serving requests" "$RED"
            return 1
        fi
    fi
    log_message "✓ Rollback completed successfully" "$GREEN"
    return 0
}

# The .env rebuild (ENV_REBUILD) against a known sample/old pair
self_test() {
    local t got want fails=0
    t=$(mktemp -d); trap 'rm -rf "$t"' RETURN
    printf '%s\n' "# OpenAlgo" "ENV_CONFIG_VERSION = '2.0'" "BROKER_API_KEY = 'YOUR_KEY'" "FLASK_PORT='5000'" \
        "NEW_SETTING = 'on'" "HISTORIFY_DATABASE_URL = 'db/historify.duckdb'" > "$t/sample"
    printf '%s\n' "ENV_CONFIG_VERSION = '1.0'" "BROKER_API_KEY = 'a\\1b\\g<0>c&\$x'  # note" "FLASK_PORT='5002'" \
        "HISTORIFY_DATABASE_URL = 'db/old.duckdb'" "DOMAIN=x.example.com" "OPENALGO_WORKER_CLASS = 'gthread'" > "$t/old"
    want=$(printf '%s\n' "# OpenAlgo" "ENV_CONFIG_VERSION = '2.0'" "BROKER_API_KEY = 'a\\1b\\g<0>c&\$x'  # note" "FLASK_PORT='5002'" \
        "NEW_SETTING = 'on'" "HISTORIFY_DATABASE_URL = 'db/historify.duckdb'" "DOMAIN=x.example.com" "OPENALGO_WORKER_CLASS = 'gthread'")
    python3 -c "$ENV_REBUILD" "$t/sample" "$t/old" "$t/out"
    got=$(cat "$t/out")
    if [ "$got" = "$want" ]; then
        echo -e "${GREEN}  ✓ .env rebuild: sample order, old lines verbatim, extras kept, version/Historify follow the sample${NC}"
    else
        echo -e "${RED}  ✗ .env rebuild:${NC}"; diff <(echo "$want") <(echo "$got"); fails=1
    fi
    if [ "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$t/out")" = 0o600 ] && [ ! -e "$t/out.new" ]; then
        echo -e "${GREEN}  ✓ .env written 600, no temp file left${NC}"
    else
        echo -e "${RED}  ✗ .env mode or temp file${NC}"; fails=1
    fi
    [ "$fails" -eq 0 ] && { echo -e "${GREEN}Self-test passed${NC}"; return 0; }
    echo -e "${RED}Self-test failed${NC}"; return 1
}

# Main execution
main() {
    if [ "${1:-}" = "--self-test" ]; then self_test; return $?; fi
    echo -e "${BLUE}"
    echo "  ██████╗ ██████╗ ███████╗███╗   ██╗ █████╗ ██╗      ██████╗  ██████╗ "
    echo " ██╔═══██╗██╔══██╗██╔════╝████╗  ██║██╔══██╗██║     ██╔════╝ ██╔═══██╗"
    echo " ██║   ██║██████╔╝███████╗██╔██╗ ██║███████║██║     ██║  ███╗██║   ██║"
    echo " ██║   ██║██╔═══╝ ██╔══╝  ██║╚██╗██║██╔══██║██║     ██║   ██║██║   ██║"
    echo " ╚██████╔╝██╗     ███████╗██║ ╚████║██║  ██║███████╗╚██████╔╝╚██████╔╝"
    echo "  ╚═════╝ ╚═╝     ╚══════╝╚═╝  ╚═══╝╚═╝  ╚══════╝ ╚═════╝  ╚═════╝ "
    echo "                      UPDATE UTILITY                                   "
    echo -e "${NC}"
    
    # Check if base directory exists
    if [ ! -d "$BASE_DIR" ]; then
        log_message "❌ Base directory not found: $BASE_DIR" "$RED"
        exit 1
    fi
    
    # Show menu if no arguments
    local rc=0
    if [ $# -eq 0 ]; then
        show_menu
    else
        local command="$1"
        case $command in
            update-all) update_all_instances || rc=1 ;;
            dry-run) show_dry_run_menu ;;
            rollback)
                if [ -z "$2" ] || [ -z "$3" ]; then
                    log_message "Usage: $0 rollback <backup_dir> <instance_name>" "$YELLOW"
                    exit 1
                fi
                rollback_instance "$2" "$3" || rc=1
                ;;
            *)
                if [ -d "$BASE_DIR/$command" ]; then
                    update_instance "$command" || rc=1
                else
                    log_message "Usage: $0 [update-all|dry-run|rollback BACKUP_DIR INSTANCE|INSTANCE_NAME]" "$YELLOW"
                    exit 1
                fi
                ;;
        esac
    fi
    
    log_message "\nUpdate log saved to: $UPDATE_LOG" "$BLUE"
    # Exit status matters: oa-auto-update.sh rolls back on non-zero
    return $rc
}

main "$@"
exit $?
