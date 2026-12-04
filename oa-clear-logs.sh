#!/usr/bin/env bash
# oa-clear-logs.sh
# Combined log + safe cleanup for OpenAlgo instances.

set -euo pipefail

# === CONFIG ===
BASE_DIR="/var/python/openalgo-flask"
DAILY_RESTART_LOG="/var/log/openalgo-daily-restart.log"
TODAY="$(date +%F)"

APPLY=1
TMP_DAYS=0
VARTMP_DAYS=7
TMP_WIPE_ALL=0
TRUNCATE_MB=0
JOURNAL_MAX="200M"
JOURNAL_RETENTION="7day"
DO_APT=1
DO_DOCKER=1
LOGFILE="/var/log/openalgo-clear-safe.log"
LOCKFILE="/var/lock/openalgo-clear-safe.lock"
NO_CONFIRM=0
ONLY_INSTANCE=""
INSTALL_TIMER=0
RSYSLOG_ROTATE_FILE="/etc/logrotate.d/rsyslog"

usage() {
  cat <<EOF
Usage: sudo $0 [--apply|--dry-run] [options]

Modes:
  --dry-run                Show what would be done
  --apply                  Execute actions (default)

Options:
  --instance NAME          Limit per-instance log cleanup to a single instance
  --yes                    Skip confirmation prompt
  --tmp-days N             Delete /tmp files older than N days (default: ${TMP_DAYS})
  --vartmp-days N          Delete /var/tmp files older than N days (default: ${VARTMP_DAYS})
  --tmp-wipe-all           Delete ALL contents of /tmp and /var/tmp (more aggressive)
  --truncate-mb N          Truncate active logs only if > N MB (default: ${TRUNCATE_MB}, 0=always)
  --journal-max 200M       Cap systemd journal to size (default: ${JOURNAL_MAX})
  --journal-retention 7day Retention cap (default: ${JOURNAL_RETENTION})
  --install-timer          Install/enable daily cleanup timer (03:10)
  --no-apt                 Skip apt cleanup
  --no-docker              Skip Docker prune even if Docker is installed
  -h, --help               Help
EOF
}

log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOGFILE" >/dev/null; }
say() { echo "$*"; }

run() {
  local cmd="$*"
  if [[ "$APPLY" -eq 1 ]]; then
    log "RUN: $cmd"
    bash -lc "$cmd" >>"$LOGFILE" 2>&1 || true
  else
    log "DRY: $cmd"
    echo "[DRY-RUN] $cmd"
  fi
}

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "ERROR: Run as root (use sudo)." >&2
    exit 1
  fi
}

has() { command -v "$1" >/dev/null 2>&1; }
is_open() {
  local f="$1"
  if has lsof; then
    lsof "$f" >/dev/null 2>&1
    return $?
  fi
  return 1
}

# health.db: OpenAlgo samples health metrics every 10 s (~4 KB a row, ~38 MB a
# day), deletes rows older than HEALTH_RETENTION_DAYS only when the app starts,
# and never VACUUMs. So the file never shrinks, and an instance that runs for
# weeks (crypto) grows without limit. This applies upstream's own retention,
# then VACUUMs when at least a quarter of the file (and argv[3] bytes) is free.
# Live and safe: deletes in batches of 5000 so the app's writes (5 s busy
# timeout) never wait long; alerts are kept, as upstream does.
# argv: instance dir, apply (1) or report only (0), minimum free bytes to VACUUM.
HEALTH_DB_PY=$(cat <<'PY'
import os, re, shutil, sqlite3, sys
from pathlib import Path
inst, apply, min_free = sys.argv[1], sys.argv[2] == "1", int(sys.argv[3])
env = {}
try:
    with open(os.path.join(inst, ".env"), encoding="utf-8") as f:
        for line in f:
            m = re.match(r"\s*(HEALTH_DATABASE_URL|HEALTH_RETENTION_DAYS)\s*=\s*['\"]?([^'\"#\s]*)", line)
            if m:
                env[m.group(1)] = m.group(2)
except OSError:
    pass
url = env.get("HEALTH_DATABASE_URL") or "sqlite:///db/health.db"
if not url.startswith("sqlite:///"):
    sys.exit(0)                       # not SQLite: not ours to clean
db = os.path.join(inst, url[len("sqlite:///"):])
if not os.path.isfile(db):
    sys.exit(0)
d = env.get("HEALTH_RETENTION_DAYS", "")
days = int(d) if d.isdigit() and int(d) > 0 else 7
mb = lambda b: f"{b / 1048576:.0f} MB"
con = sqlite3.connect(Path(db).absolute().as_uri() + ("?mode=rw" if apply else "?mode=ro"),
                      uri=True, timeout=30, isolation_level=None)
if not con.execute("select 1 from sqlite_master where type='table' and name='health_metrics'").fetchone():
    sys.exit(0)
page = con.execute("pragma page_size").fetchone()[0]
size = page * con.execute("pragma page_count").fetchone()[0]
old = "timestamp < datetime('now', ?)"
cutoff = f"-{days} days"
if not apply:
    n = con.execute(f"select count(*) from health_metrics where {old}", (cutoff,)).fetchone()[0]
    free = page * con.execute("pragma freelist_count").fetchone()[0]
    print(f"{db}: {mb(size)}, {mb(free)} free; would delete {n} rows older than {days} days")
    sys.exit(0)
deleted = 0
while True:
    n = con.execute(f"delete from health_metrics where rowid in "
                    f"(select rowid from health_metrics where {old} limit 5000)", (cutoff,)).rowcount
    deleted += n
    if n < 5000:
        break
free = page * con.execute("pragma freelist_count").fetchone()[0]
msg = []
if deleted:
    msg.append(f"deleted {deleted} rows older than {days} days")
if free >= max(min_free, size // 4):
    # VACUUM writes a temp copy, then the WAL: about twice the live data
    if shutil.disk_usage(os.path.dirname(os.path.abspath(db))).free < 2 * (size - free) + (256 << 20):
        msg.append(f"{mb(free)} free in the file, not vacuumed: too little disk space")
    else:
        con.execute("vacuum")
        con.execute("pragma wal_checkpoint(TRUNCATE)")
        msg.append(f"{mb(size)} -> {mb(page * con.execute('pragma page_count').fetchone()[0])}")
if msg:
    print(f"{db}: " + "; ".join(msg))
PY
)

self_test() {
  set +e   # checks below report failures themselves
  local tmp fails=0 out
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
  expect() { if [[ "$2" == "$3" ]]; then echo "  ✓ $1"; else echo "  ✗ $1: got [$2], want [$3]"; fails=$((fails + 1)); fi; }
  hpy() { python3 -I -c "$1" "$tmp/db/h.db"; }
  mkdir -p "$tmp/db"
  printf "%s\n" "HEALTH_DATABASE_URL = 'sqlite:///db/h.db'    # comment" "HEALTH_RETENTION_DAYS='3'" > "$tmp/.env"
  hpy "import sqlite3, sys
c = sqlite3.connect(sys.argv[1], isolation_level=None); c.execute('pragma journal_mode=wal')
c.execute('create table health_metrics (id INTEGER NOT NULL, timestamp DATETIME, d TEXT, PRIMARY KEY (id))')
c.execute('create table health_alerts (id INTEGER PRIMARY KEY, timestamp DATETIME)')
c.execute(\"insert into health_alerts (timestamp) values (datetime('now', '-30 days'))\")
for age, n in (('-10 days', 6000), ('-1 days', 50)):
    c.executemany(\"insert into health_metrics (timestamp, d) values (datetime('now', ?), ?)\", [(age, 'x' * 4000)] * n)"
  rows() { hpy "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); print(c.execute('select count(*) from health_metrics').fetchone()[0], c.execute('select count(*) from health_alerts').fetchone()[0])"; }
  size() { python3 -c 'import os, sys; print(os.path.getsize(sys.argv[1]))' "$tmp/db/h.db"; }
  local before; before=$(size)

  out=$(python3 -I -c "$HEALTH_DB_PY" "$tmp" 0 0)
  expect "report only: counts old rows" "${out##*; }" "would delete 6000 rows older than 3 days"
  expect "report only: nothing deleted" "$(rows)" "6050 1"

  out=$(python3 -I -c "$HEALTH_DB_PY" "$tmp" 1 0)
  expect "apply: old rows gone, alerts kept" "$(rows)" "50 1"
  expect "apply: deleted in batches, vacuumed" "$([[ "$out" == *"deleted 6000 rows older than 3 days; "*" MB -> "*" MB" ]] && echo y)" "y"
  expect "apply: file shrank" "$( (( $(size) < before / 10 )) && echo y)" "y"

  out=$(python3 -I -c "$HEALTH_DB_PY" "$tmp" 1 0)
  expect "second run does nothing" "$out" ""

  printf "%s\n" "HEALTH_DATABASE_URL = 'postgresql://u@h/db'" > "$tmp/.env"
  out=$(python3 -I -c "$HEALTH_DB_PY" "$tmp" 1 0); expect "non-SQLite URL skipped" "$?|$out" "0|"
  rm -f "$tmp/.env"
  out=$(python3 -I -c "$HEALTH_DB_PY" "$tmp" 1 0); expect "no .env and no db/health.db: skipped" "$?|$out" "0|"

  [[ "$fails" -eq 0 ]] && { echo "Self-test passed"; return 0; }
  echo "Self-test failed: $fails check(s)"; return 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --dry-run) APPLY=0; shift ;;
    --instance) ONLY_INSTANCE="${2:?}"; shift 2 ;;
    --yes) NO_CONFIRM=1; shift ;;
    --tmp-days) TMP_DAYS="${2:?}"; shift 2 ;;
    --vartmp-days) VARTMP_DAYS="${2:?}"; shift 2 ;;
    --tmp-wipe-all) TMP_WIPE_ALL=1; shift ;;
    --truncate-mb) TRUNCATE_MB="${2:?}"; shift 2 ;;
    --journal-max) JOURNAL_MAX="${2:?}"; shift 2 ;;
    --journal-retention) JOURNAL_RETENTION="${2:?}"; shift 2 ;;
    --install-timer) INSTALL_TIMER=1; shift ;;
    --no-apt) DO_APT=0; shift ;;
    --no-docker) DO_DOCKER=0; shift ;;
    --self-test) self_test; exit $? ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1"; usage; exit 1 ;;
  esac
done

echo "🧹 OpenAlgo Log Cleanup"
need_root
touch "$LOGFILE"
chmod 600 "$LOGFILE"

exec 9>"$LOCKFILE"
if ! flock -n 9; then
  echo "ERROR: Another run is in progress (lock: $LOCKFILE)" >&2
  exit 1
fi

if [ ! -d "$BASE_DIR" ]; then
    echo "❌ No instances found in $BASE_DIR"
    exit 1
fi

if [[ "$NO_CONFIRM" -ne 1 ]]; then
    read -p "This will delete per-instance log files older than today and run safe cleanup. Continue? (y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "❌ Cancelled."
        exit 0
    fi
fi

if [[ -n "$ONLY_INSTANCE" ]]; then
    INSTANCES=("$ONLY_INSTANCE")
else
    mapfile -t INSTANCES < <(find "$BASE_DIR" -maxdepth 1 -type d -name "openalgo*" -printf "%f\n" 2>/dev/null | sort)
fi

if [ ${#INSTANCES[@]} -eq 0 ]; then
    echo "❌ No OpenAlgo instances installed."
    exit 1
fi

total_deleted=0
for inst in "${INSTANCES[@]}"; do
    for log_dir in "$BASE_DIR/$inst/log" "$BASE_DIR/$inst/logs"; do
        if [ -d "$log_dir" ]; then
            file_count=0
            while IFS= read -r file_path; do
                base_name=$(basename "$file_path")
                file_date=$(echo "$base_name" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -n 1 || true)
                if [[ -n "$file_date" ]]; then
                    if [[ "$file_date" != "$TODAY" ]]; then
                        file_count=$((file_count + 1))
                    fi
                else
                    # No date in filename: delete if not modified today
                    if ! find "$file_path" -daystart -mtime 0 -print -quit 2>/dev/null | grep -q .; then
                        file_count=$((file_count + 1))
                    fi
                fi
            done < <(find "$log_dir" -type f 2>/dev/null)
            dir_count=$(find "$log_dir" -mindepth 1 -maxdepth 1 -type d ! -name "$TODAY" 2>/dev/null | wc -l | tr -d ' ')
            if [ "$file_count" -gt 0 ] || [ "$dir_count" -gt 0 ]; then
                if [[ "$APPLY" -eq 1 ]]; then
                    while IFS= read -r file_path; do
                        base_name=$(basename "$file_path")
                        file_date=$(echo "$base_name" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -n 1 || true)
                        if [[ -n "$file_date" ]]; then
                            if [[ "$file_date" != "$TODAY" ]]; then
                                if ! is_open "$file_path"; then
                                    rm -f "$file_path" 2>/dev/null || true
                                fi
                            fi
                        else
                            # No date in filename: delete if not modified today
                            if ! find "$file_path" -daystart -mtime 0 -print -quit 2>/dev/null | grep -q .; then
                                if ! is_open "$file_path"; then
                                    rm -f "$file_path" 2>/dev/null || true
                                fi
                            fi
                        fi
                    done < <(find "$log_dir" -type f 2>/dev/null)
                    find "$log_dir" -mindepth 1 -maxdepth 1 -type d ! -name "$TODAY" -exec rm -rf {} + 2>/dev/null
                else
                    echo "[DRY-RUN] Would clear $file_count file(s) and $dir_count folder(s) in $log_dir (kept $TODAY)"
                fi
                if [[ "$APPLY" -eq 1 ]]; then
                    echo "✅ Cleared $file_count log file(s) and $dir_count log folder(s) in $log_dir (kept $TODAY)"
                    total_deleted=$((total_deleted + file_count + dir_count))
                fi
            fi
        fi
    done
done

if [ -f "$DAILY_RESTART_LOG" ]; then
    if [[ "$APPLY" -eq 1 ]]; then
        rm -f "$DAILY_RESTART_LOG"
    else
        echo "[DRY-RUN] Would remove $DAILY_RESTART_LOG"
    fi
    echo "✅ Removed daily restart log: $DAILY_RESTART_LOG"
fi

log "===== START openalgo-clear-safe (APPLY=${APPLY}) ====="
run "df -hT /"

# Show top space consumers to help diagnose what's filling disk
say ""
say "=== Top disk consumers ==="
run "du -sh /var/log/* 2>/dev/null | sort -rh | head -15 || true"
run "du -sh /root/.cache/* 2>/dev/null | sort -rh | head -10 || true"
run "du -sh /var/python/openalgo-flask/*/.git 2>/dev/null | sort -rh | head -10 || true"
run "du -sh /tmp/* 2>/dev/null | sort -rh | head -10 || true"
say ""

########################################
# 1) Journald vacuum + persistent caps
########################################
if has journalctl; then
  run "journalctl --disk-usage"
  run "journalctl --vacuum-size=${JOURNAL_MAX}"
  run "mkdir -p /etc/systemd/journald.conf.d"
  run "cat > /etc/systemd/journald.conf.d/99-openalgo-limits.conf << 'EOF'
[Journal]
SystemMaxUse=${JOURNAL_MAX}
RuntimeMaxUse=100M
MaxRetentionSec=${JOURNAL_RETENTION}
EOF"
  run "systemctl restart systemd-journald"
else
  log "journalctl not found; skipping journald vacuum."
fi

########################################
# 2) Rotate logs once, then delete rotated logs
########################################
# Cap syslog rotation
run "cat > ${RSYSLOG_ROTATE_FILE} << 'EOF'
/var/log/syslog
{
    daily
    rotate 7
    compress
    delaycompress
    missingok
    notifempty
    maxsize 50M
    postrotate
        /usr/lib/rsyslog/rsyslog-rotate
    endscript
}
EOF"

if [[ -f /etc/logrotate.conf ]]; then
  run "logrotate -f /etc/logrotate.conf"
fi
run "logrotate -f /etc/logrotate.d/rsyslog"

run "rm -f /var/log/syslog.[0-9] /var/log/syslog.[0-9][0-9] /var/log/syslog.*.gz 2>/dev/null || true"
run "rm -f /var/log/auth.log.[0-9] /var/log/auth.log.[0-9][0-9] /var/log/auth.log.*.gz 2>/dev/null || true"
run "rm -f /var/log/kern.log.[0-9] /var/log/kern.log.[0-9][0-9] /var/log/kern.log.*.gz 2>/dev/null || true"
run "rm -f /var/log/ufw.log.[0-9] /var/log/ufw.log.[0-9][0-9] /var/log/ufw.log.*.gz 2>/dev/null || true"
run "rm -f /var/log/nginx/*.gz /var/log/nginx/*.[0-9] /var/log/nginx/*.[0-9][0-9] 2>/dev/null || true"
run "rm -f /var/log/cloud-init*.log.[0-9] /var/log/cloud-init*.log.*.gz 2>/dev/null || true"
run "rm -f /var/log/unattended-upgrades/*.gz /var/log/apt/*.gz 2>/dev/null || true"
run "rm -f /var/log/dpkg.log.*.gz /var/log/alternatives.log.*.gz 2>/dev/null || true"

########################################
# 3) Truncate active logs if oversized
########################################
truncate_if_big() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  if [[ "$TRUNCATE_MB" -le 0 ]]; then
    run "truncate -s 0 '$f'"
    return 0
  fi
  local mb
  mb=$(du -m "$f" | awk '{print $1}')
  if [[ "$mb" -ge "$TRUNCATE_MB" ]]; then
    run "truncate -s 0 '$f'"
  else
    log "SKIP truncate: $f is ${mb}MB (< ${TRUNCATE_MB}MB)"
  fi
}

truncate_if_big /var/log/syslog
truncate_if_big /var/log/auth.log
truncate_if_big /var/log/kern.log
truncate_if_big /var/log/ufw.log
truncate_if_big /var/log/nginx/access.log
truncate_if_big /var/log/nginx/error.log

########################################
# 4) Crash + core dumps
########################################
run "rm -f /var/crash/* 2>/dev/null || true"
run "rm -f /var/lib/systemd/coredump/* 2>/dev/null || true"

########################################
# 5) Temp cleanup (keep latest update log)
########################################
latest_update_log=$(ls -t /tmp/update_*.log 2>/dev/null | head -n 1)
if [[ "$TMP_WIPE_ALL" -eq 1 ]]; then
  if [[ -n "$latest_update_log" ]]; then
    run "find /tmp -mindepth 1 -xdev ! -path '${latest_update_log}' -print -delete 2>/dev/null || true"
  else
    run "find /tmp -mindepth 1 -xdev -print -delete 2>/dev/null || true"
  fi
  run "find /var/tmp -mindepth 1 -xdev -print -delete 2>/dev/null || true"
else
  if [[ -n "$latest_update_log" ]]; then
    run "find /tmp -mindepth 1 -xdev -mtime +${TMP_DAYS} ! -path '${latest_update_log}' -print -delete 2>/dev/null || true"
  else
    run "find /tmp -mindepth 1 -xdev -mtime +${TMP_DAYS} -print -delete 2>/dev/null || true"
  fi
  run "find /var/tmp -mindepth 1 -xdev -mtime +${VARTMP_DAYS} -print -delete 2>/dev/null || true"
fi

########################################
# 6) APT cleanup
########################################
if [[ "$DO_APT" -eq 1 ]] && has apt-get; then
  run "apt-get -y autoremove --purge"
  run "apt-get -y autoclean"
  run "apt-get -y clean"
  run "rm -rf /var/lib/apt/lists/*"
else
  log "APT cleanup skipped."
fi

########################################
# 7) Python/pip/uv caches
########################################
# root, /home users and www-data. Through run() so --dry-run only reports them.
for cache in /root/.cache/{pip,uv} /home/*/.cache/{pip,uv} /var/www/.cache/{pip,uv}; do
  if [[ -d "$cache" ]]; then
    run "rm -rf '$cache'"
  fi
done

########################################
# 7b) Per-instance cleanup
########################################
for inst in "${INSTANCES[@]}"; do
  inst_dir="$BASE_DIR/$inst"
  [[ -d "$inst_dir" ]] || continue

  # __pycache__ directories (compiled .pyc files - safe to delete, rebuilt on next start)
  run "find '$inst_dir' -type d -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true"

  # health.db (see HEALTH_DB_PY). As www-data, so SQLite never leaves root-owned
  # -wal/-shm files ("attempt to write a readonly database"). Never fatal.
  if out=$(sudo -u www-data python3 -I -c "$HEALTH_DB_PY" "$inst_dir" "$APPLY" $((64 << 20)) 2>&1); then
    [[ -n "$out" ]] && { log "health.db: $out"; say "health.db: $out"; }
  else
    log "WARN: health.db cleanup failed for $inst: ${out##*$'\n'}"
    say "⚠ health.db cleanup failed for $inst: ${out##*$'\n'}"
  fi

  # Never delete SQLite -wal/-shm files. The instances keep them open, and a WAL holds committed
  # writes not yet copied into the .db - deleting it loses data and makes later connections fail
  # with "disk I/O error". SQLite removes them itself on a clean close.
done

# Old update log files (keep only the 2 most recent)
if ls /tmp/update_*.log 2>/dev/null | wc -l | grep -qv '^[012]$'; then
  run "ls -t /tmp/update_*.log 2>/dev/null | tail -n +3 | xargs rm -f 2>/dev/null || true"
fi

# Pre-update safety backups (oa-update.sh keeps them in /var/backups/openalgo/pre-update;
# older versions used /tmp): keep only the most recent per instance, delete older ones
for inst_bk in $(find /tmp /var/backups/openalgo/pre-update -maxdepth 1 -type d -name "openalgo_backup_openalgo*" 2>/dev/null | sed 's/_[0-9]*_[0-9]*$//' | sort -u); do
  prefix=$(basename "$inst_bk")
  # ls exits 2 when one of the two globs matches nothing; under pipefail that would end the script
  old_bks=$(ls -dt /tmp/${prefix}_* /var/backups/openalgo/pre-update/${prefix}_* 2>/dev/null | tail -n +2 || true)
  if [[ -n "$old_bks" ]]; then
    run "rm -rf $old_bks"
  fi
done

########################################
# 8) Docker prune
########################################
if [[ "$DO_DOCKER" -eq 1 ]] && has docker; then
  run "docker system df"
  run "docker system prune -af"
  run "docker builder prune -af"
  run "docker volume prune -f"
else
  log "Docker prune skipped (docker not installed or disabled)."
fi

########################################
# 9) Log spam summary (top offenders)
########################################
run "tail -n 2000 /var/log/syslog | cut -d: -f1-2 | sort | uniq -c | sort -nr | head -n 20"

########################################
# Final report
########################################
run "sync"
run "df -hT /"
log "===== END openalgo-clear-safe ====="

########################################
# Optional systemd timer install
########################################
if [[ "$INSTALL_TIMER" -eq 1 ]]; then
  run "cat > /usr/local/bin/oa-clear-logs.sh.timer-wrapper << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
/usr/local/bin/oa-clear-logs.sh --yes
EOF"
  run "chmod 755 /usr/local/bin/oa-clear-logs.sh.timer-wrapper"
  run "cat > /etc/systemd/system/openalgo-clear-safe.service << 'EOF'
[Unit]
Description=OpenAlgo safe disk cleanup

[Service]
Type=oneshot
ExecStart=/usr/local/bin/oa-clear-logs.sh.timer-wrapper
EOF"
  run "cat > /etc/systemd/system/openalgo-clear-safe.timer << 'EOF'
[Unit]
Description=Run OpenAlgo safe disk cleanup daily

[Timer]
OnCalendar=*-*-* 03:10:00
Persistent=true

[Install]
WantedBy=timers.target
EOF"
  run "systemctl daemon-reload"
  run "systemctl enable --now openalgo-clear-safe.timer"
  run "systemctl list-timers | grep openalgo || true"
fi

say
say "Done."
say "Log: $LOGFILE"
if [[ "$APPLY" -eq 0 ]]; then
  say "This was DRY-RUN. Re-run with: sudo $0 --apply"
fi

if [ "$total_deleted" -eq 0 ]; then
    echo "ℹ️  No per-instance log files found to delete."
else
    echo "✅ Cleanup complete. Deleted $total_deleted file(s)/folder(s)."
fi
