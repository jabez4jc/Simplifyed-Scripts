#!/bin/bash
# Server-wide extras, once per server. Run by multi-install.sh (oa install /
# oa add / Fleet Manager) and by `oa update`, so existing servers get them too.
# Each step is skipped when already in place. Never fails its caller (always
# exits 0) and never restarts an OpenAlgo instance.
#
#   Google Chrome  Telegram /chart images
#   fail2ban       SSH logins only
#
# Usage: oa-server-extras.sh | oa-server-extras.sh --self-test

set -u

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; RED='\033[0;31m'; NC='\033[0m'
say() { echo -e "${2:-}$1${NC}"; }

# Unattended: no dialogs, wait for unattended-upgrades instead of failing on
# the dpkg lock, and no needrestart - in `a` mode it restarts every service on
# an upgraded library, OpenAlgo instances included (crypto ones trade 24/7).
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
APT_UPDATED=0
apt_install() {
    if [ "$APT_UPDATED" = 0 ]; then
        apt-get -o DPkg::Lock::Timeout=300 update -qq; APT_UPDATED=1
    fi
    apt-get -o DPkg::Lock::Timeout=300 install -y "$@"
}

# Telegram /chart draws its images with Kaleido, which starts a headless Chrome
# as www-data. A snap browser cannot start as that account (snap needs a
# writable home), and Ubuntu's chromium packages only install the snap. So:
# Google Chrome's .deb on amd64 (it adds Google's apt source, so Chrome updates
# with the system), else a real (non-snap) chromium package. Same approach as
# upstream's install.sh. Never fatal: only /chart needs it.
chart_browser_path() {   # prints the browser Kaleido will use, if www-data can run it
    local name path real
    for name in chrome google-chrome google-chrome-stable chromium chromium-browser; do
        path=$(command -v "$name" 2>/dev/null) || continue
        real=$(readlink -f "$path")
        case "$path" in /snap/*) return 1 ;; esac
        [ "$(basename "$real")" = "snap" ] && return 1
        # Ubuntu's chromium-browser is a small script that starts the snap
        if [ "$(head -c 2 "$real" 2>/dev/null)" = "#!" ] && grep -qs "/snap/" "$real"; then return 1; fi
        echo "$real"; return 0
    done
    return 1
}

ensure_chart_browser() {
    local found tmp candidate
    if found=$(chart_browser_path); then
        say "Telegram /chart browser: $found" "$GREEN"; return 0
    fi
    say "Installing Google Chrome for Telegram /chart images..." "$BLUE"
    if [ "$(dpkg --print-architecture 2>/dev/null)" = "amd64" ]; then
        tmp=$(mktemp -d)
        curl -fsSL -o "$tmp/google-chrome.deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb \
            && apt_install "$tmp/google-chrome.deb" fonts-liberation
        rm -rf "$tmp"
    fi
    if ! chart_browser_path >/dev/null; then
        candidate=$(apt-cache policy chromium 2>/dev/null | awk '/Candidate:/ {print $2}')
        if [ -n "$candidate" ] && [ "$candidate" != "(none)" ] && [[ "$candidate" != *snap* ]]; then
            apt_install chromium fonts-liberation
        fi
    fi
    if found=$(chart_browser_path); then
        say "✓ Telegram /chart will use $found" "$GREEN"
    else
        say "⚠ No browser the OpenAlgo service can start (arm64 Ubuntu has Chromium only as a snap): Telegram /chart will not draw images" "$YELLOW"
    fi
}

# fail2ban for SSH logins only, as upstream does. OpenAlgo bans abusive IPs
# itself, and nginx jails are left off on purpose: the nginx rate limit also
# covers the broker webhook paths, so a burst of alerts would ban the sender.
# The address running this (an SSH session, or Fleet Manager) and the server
# itself are never banned. An existing jail file is kept (it may hold
# exemptions added since).
FAIL2BAN_JAIL=/etc/fail2ban/jail.d/openalgo.conf

fail2ban_client_ip() {
    local ip="${SSH_CLIENT%% *}"
    [ -n "$ip" ] || ip="${SSH_CONNECTION%% *}"
    # sudo drops SSH_CLIENT; this terminal's login record may still have it
    [ -n "$ip" ] || ip=$(who -m 2>/dev/null | sed -n 's/.*(\([^)]*\)).*/\1/p' | head -n 1)
    ip="${ip#\[}"; ip="${ip%\]}"; ip="${ip%%\%*}"   # [2001:db8::1], fe80::1%eth0
    # tmux/screen and local consoles leave other text there ("tmux(123).%0", ":0")
    python3 -c 'import ipaddress, sys; ipaddress.ip_address(sys.argv[1])' "$ip" >/dev/null 2>&1 && printf '%s' "$ip"
}

fail2ban_jail() {   # ignore-list, backend line (may be empty)
    printf '%s\n' "# Written by Simplifyed oa-server-extras.sh; kept if it already exists." \
        "[sshd]" "enabled = true" "maxretry = 5" "findtime = 10m" "bantime = 1h" \
        "ignoreip = $1" ${2:+"$2"}
}

setup_fail2ban() {
    local ip ignore="127.0.0.1/8 ::1" backend=""
    if [ -f "$FAIL2BAN_JAIL" ]; then
        say "fail2ban: already set up ($FAIL2BAN_JAIL)" "$GREEN"; return 0
    fi
    say "Setting up fail2ban for SSH logins..." "$BLUE"
    if ! apt_install fail2ban; then
        say "⚠ fail2ban could not be installed - continuing without it" "$YELLOW"; return 0
    fi
    ip=$(fail2ban_client_ip)
    [ -n "$ip" ] && ignore="$ignore $ip"
    # Without rsyslog, SSH logins are only in the journal
    if [ ! -f /var/log/auth.log ]; then
        apt_install python3-systemd >/dev/null 2>&1
        backend="backend = systemd"
    fi
    fail2ban_jail "$ignore" "$backend" > "$FAIL2BAN_JAIL"
    if systemctl enable fail2ban >/dev/null 2>&1 && systemctl restart fail2ban; then
        say "✓ fail2ban: an address is banned for 1 hour after 5 failed SSH logins in 10 minutes" "$GREEN"
        if [ -n "$ip" ]; then
            say "  Never banned: this server and the address running this ($ip)" "$BLUE"
        else
            say "  Your address could not be detected, so only this server is exempt (ignoreip in $FAIL2BAN_JAIL)" "$YELLOW"
        fi
    else
        say "⚠ fail2ban did not start (journalctl -u fail2ban) - continuing" "$YELLOW"
    fi
}

self_test() {
    local fails=0 tmp got c
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
    expect() { if [ "$2" = "$3" ]; then say "  ✓ $1" "$GREEN"; else say "  ✗ $1: got [$2], want [$3]" "$RED"; fails=$((fails + 1)); fi; }

    # Installing address: SSH env, else the login record; garbage is not an IP
    who() { echo "root     pts/0        2026-12-05 10:00 ($WHO_IP)"; }
    for c in "203.0.113.9 51234 22||203.0.113.9" "2001:db8::1 5 22||2001:db8::1" \
             "|198.51.100.7|198.51.100.7" "|[2001:db8::2]|2001:db8::2" "|fe80::1%eth0|fe80::1" \
             "|tmux(123).%0|" "|:0|" "||"; do
        IFS='|' read -r SSH_CLIENT WHO_IP want <<< "$c"
        SSH_CONNECTION="" got=$(fail2ban_client_ip)
        expect "client IP from '${SSH_CLIENT:-$WHO_IP}'" "$got" "$want"
    done
    unset -f who

    # Jail: backend line only when given, as one line
    got=$(fail2ban_jail "127.0.0.1/8 ::1 203.0.113.9" "backend = systemd" | tail -2 | tr '\n' '|')
    expect "jail with systemd backend" "$got" "ignoreip = 127.0.0.1/8 ::1 203.0.113.9|backend = systemd|"
    got=$(fail2ban_jail "127.0.0.1/8 ::1" "" | tail -1)
    expect "jail without backend" "$got" "ignoreip = 127.0.0.1/8 ::1"

    # Browser: Ubuntu's snap stub is refused, a real binary is used. PATH holds
    # only these and the tools the lookup needs, never the host's own browser.
    mkdir -p "$tmp/snap" "$tmp/real" "$tmp/opt" "$tmp/bin"
    for c in readlink head grep basename; do ln -s "$(command -v "$c")" "$tmp/bin/$c"; done
    printf '#!/bin/sh\nexec /snap/bin/chromium "$@"\n' > "$tmp/snap/chromium-browser"
    printf 'ELF' > "$tmp/opt/chrome"; ln -s "$tmp/opt/chrome" "$tmp/real/google-chrome"
    chmod +x "$tmp/snap/chromium-browser" "$tmp/opt/chrome"
    got=$(PATH="$tmp/snap:$tmp/bin" chart_browser_path) || got="refused"
    expect "snap chromium stub refused" "$got" "refused"
    got=$(PATH="$tmp/real:$tmp/snap:$tmp/bin" chart_browser_path)
    expect "real Chrome used" "$got" "$(cd "$tmp/opt" && pwd -P)/chrome"

    [ "$fails" -eq 0 ] && { say "Self-test passed" "$GREEN"; return 0; }
    say "Self-test failed: $fails check(s)" "$RED"; return 1
}

case "${1:-}" in
    --self-test) self_test; exit $? ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
esac
[ "$EUID" -eq 0 ] || exec sudo bash "$0" "$@"
command -v apt-get >/dev/null 2>&1 || { say "Server extras skipped: no apt-get" "$YELLOW"; exit 0; }
ensure_chart_browser
setup_fail2ban
exit 0
