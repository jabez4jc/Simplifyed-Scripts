#!/bin/bash
# OpenAlgo Utility - Apply mitigations for known upstream bugs
#
# Upstream OpenAlgo ships bugs that break instances under this deployment's
# gunicorn configuration or in some browsers. Installers and oa-update.sh call
# this after any git clone/pull, because a pull silently reverts these patches.
#
# Every patch here MUST be:
#   - idempotent (safe to run repeatedly)
#   - pattern-matched, never line-numbered (upstream shifts lines constantly)
#   - self-skipping once upstream fixes the bug (pattern stops matching)
#   - reverted automatically if the result doesn't compile
#
# Usage:
#   oa-patch-known-issues.sh                    # all instances under BASE_DIR
#   oa-patch-known-issues.sh /path/to/instance  # one instance
#   oa-patch-known-issues.sh --self-test        # verify patch logic, touch nothing

set -uo pipefail

BASE_DIR="/var/python/openalgo-flask"
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; BLUE='\033[0;34m'; NC='\033[0m'

PATCHED=0; SKIPPED=0; FAILED=0

# Patch 1: WhatsApp bot auto-start wedges the eventlet worker.
#
# app.py auto-starts the WhatsApp bot on a raw threading.Thread. That thread
# acquires an eventlet semaphore; the hub, on a different OS thread, then hits
# "greenlet.error: Cannot switch to a different thread" inside fire_timers and
# its timer/accept loop dies. The worker keeps running and systemd keeps
# reporting active while every request hangs until nginx 504s.
#
# Mitigation: force the is_paired gate false so auto-start returns early. The
# bot still starts manually from the UI; pairing and session blob are untouched.
# Real fix belongs upstream: eventlet.spawn() instead of threading.Thread().
WHATSAPP_MARKER="OA-PATCH: whatsapp-autostart-disabled"

patch_whatsapp_autostart() {
    local app_py="$1"

    python3 - "$app_py" "$WHATSAPP_MARKER" <<'PYEOF'
import pathlib, re, sys, py_compile, tempfile, os

path, marker = pathlib.Path(sys.argv[1]), sys.argv[2]
src = path.read_text()

if marker in src:
    print("SKIP already patched"); sys.exit(0)

# The gate guarding the auto-start. Matched with its indentation so the
# replacement keeps the block structure (logger.debug + return stay under it).
pattern = re.compile(r'^(?P<indent>[ \t]+)if not get_bot_config\(\)\.get\("is_paired"\):[ \t]*$',
                     re.MULTILINE)
m = pattern.search(src)
if not m:
    # Upstream changed or fixed it - do not guess, leave the file alone.
    print("SKIP pattern absent (upstream changed or already fixed)"); sys.exit(0)

# Only patch if the auto-start really is on a raw OS thread. If upstream moved
# to eventlet.spawn, the bug is gone and patching would be wrong.
tail = src[m.end():m.end() + 2000]
if "threading.Thread" not in tail and "_threading.Thread" not in tail:
    print("SKIP auto-start no longer uses a raw thread"); sys.exit(0)

patched = pattern.sub(lambda mm: f'{mm.group("indent")}if True:  # {marker}', src, count=1)

# Never leave a non-compiling app.py behind - verify before writing in place.
with tempfile.NamedTemporaryFile('w', suffix='.py', delete=False) as tmp:
    tmp.write(patched); tmp_path = tmp.name
try:
    tmp_cfile = tempfile.mkstemp(suffix='.pyc')[1]
    py_compile.compile(tmp_path, doraise=True, cfile=tmp_cfile)
    os.unlink(tmp_cfile)
except py_compile.PyCompileError as e:
    os.unlink(tmp_path); print(f"FAIL patched file does not compile: {e}"); sys.exit(1)
os.unlink(tmp_path)

path.write_text(patched)
print("PATCHED whatsapp auto-start disabled")
PYEOF
}

# Patch 2: Safari / Orion (WebKit) load a blank page.
#
# serve_assets() sends <asset>.gz with Content-Encoding: gzip, but Flask's
# send_from_directory also labels it "Content-Disposition: inline;
# filename=<asset>.js.gz". WebKit takes the .gz filename to mean a gzip file,
# reports the type as application/x-gzip and refuses to run the module script.
# Chrome and Firefox ignore the label. Since upstream stopped shipping .br
# variants (only gzip is generated at startup), every WebKit visitor hits it.
#
# Mitigation: drop Content-Disposition on the compressed branch. Assets are
# never downloads, so the header carries nothing. Takes effect on restart.
ASSET_MARKER="OA-PATCH: asset-content-disposition"

patch_asset_disposition() {
    local py="$1"

    python3 - "$py" "$ASSET_MARKER" <<'PYEOF'
import pathlib, re, sys, py_compile, tempfile, os

path, marker = pathlib.Path(sys.argv[1]), sys.argv[2]
src = path.read_text()

if marker in src:
    print("SKIP already patched"); sys.exit(0)

pattern = re.compile(r'^(?P<indent>[ \t]+)response\.headers\["Content-Encoding"\] = encoding[ \t]*$',
                     re.MULTILINE)
m = pattern.search(src)
if not m:
    print("SKIP pattern absent (upstream changed or already fixed)"); sys.exit(0)

# Upstream fixed it if serve_assets already handles the header itself.
if "Content-Disposition" in src[max(0, m.start() - 1500):m.end() + 1500]:
    print("SKIP serve_assets already sets Content-Disposition"); sys.exit(0)

patched = (src[:m.end()] + f'\n{m.group("indent")}response.headers.pop("Content-Disposition", None)  # {marker}'
           + src[m.end():])

with tempfile.NamedTemporaryFile('w', suffix='.py', delete=False) as tmp:
    tmp.write(patched); tmp_path = tmp.name
try:
    tmp_cfile = tempfile.mkstemp(suffix='.pyc')[1]
    py_compile.compile(tmp_path, doraise=True, cfile=tmp_cfile)
    os.unlink(tmp_cfile)
except py_compile.PyCompileError as e:
    os.unlink(tmp_path); print(f"FAIL patched file does not compile: {e}"); sys.exit(1)
os.unlink(tmp_path)

path.write_text(patched)
print("PATCHED Safari/WebKit asset loading fixed (restart to apply)")
PYEOF
}

# run_patch NAME FUNCTION FILE - back up FILE, run the patch, restore on failure.
run_patch() {
    local name="$1" fn="$2" file="$3"
    local backup="$file.oa-patch.bak"
    sudo cp "$file" "$backup"

    local out
    # No `sudo -E`: sudo-rs (Ubuntu 25.10+) prints a warning for it, which lands
    # in $out and made a successful patch look failed (and get reverted)
    out=$(sudo bash -c "$(declare -f "$fn"); WHATSAPP_MARKER='$WHATSAPP_MARKER'; ASSET_MARKER='$ASSET_MARKER'; $fn '$file'" 2>&1)

    case "$out" in
        PATCHED*)
            echo -e "${GREEN}✓ $name: ${out#PATCHED }${NC}"
            sudo chown www-data:www-data "$file" 2>/dev/null || true
            PATCHED=$((PATCHED + 1))
            ;;
        SKIP*)
            echo -e "${BLUE}· $name: ${out#SKIP }${NC}"
            sudo rm -f "$backup"
            SKIPPED=$((SKIPPED + 1))
            ;;
        *)
            echo -e "${RED}✗ $name: $out${NC}"
            sudo cp "$backup" "$file"   # restore, never leave it broken
            FAILED=$((FAILED + 1))
            return 1
            ;;
    esac
    return 0
}

apply_to_instance() {
    local instance_dir="$1"
    local name; name="$(basename "$instance_dir")"
    local app_py="$instance_dir/app.py" react_py="$instance_dir/blueprints/react_app.py"
    local rc=0

    if [ -f "$react_py" ]; then
        run_patch "$name" patch_asset_disposition "$react_py" || rc=1
    fi

    if [ ! -f "$app_py" ]; then
        echo -e "${YELLOW}⚠ $name: app.py not found, skipping${NC}"; return $rc
    fi

    # Patch 1 is an eventlet-hub bug. Under gthread the auto-start is harmless
    # and is what keeps WhatsApp connected across restarts, so leave app.py be.
    if sudo grep -qE "^[[:space:]]*(export[[:space:]]+)?OPENALGO_WORKER_CLASS[[:space:]]*=[[:space:]]*['\"]?gthread" "$instance_dir/.env" 2>/dev/null; then
        echo -e "${BLUE}· $name: gthread worker - eventlet-only mitigations not needed${NC}"
        SKIPPED=$((SKIPPED + 1)); return $rc
    fi

    run_patch "$name" patch_whatsapp_autostart "$app_py" || rc=1
    return $rc
}

self_test() {
    local tmp; tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' RETURN
    local fails=0

    # Vulnerable sample: raw thread auto-start, mirrors upstream app.py
    cat > "$tmp/app.py" <<'EOF'
def outer():
            def _autostart_whatsapp_bot():
                try:
                    from database.whatsapp_db import get_bot_config

                    if not get_bot_config().get("is_paired"):
                        logger.debug("skipping")
                        return
                    ok, msg = whatsapp_bot_service.start_bot()
                except Exception:
                    logger.exception("crashed")

            import threading as _threading
            _threading.Thread(target=_autostart_whatsapp_bot, daemon=True).start()
EOF
    local out
    out=$(patch_whatsapp_autostart "$tmp/app.py")
    [[ "$out" == PATCHED* ]] || { echo "FAIL: vulnerable file not patched ($out)"; fails=1; }
    grep -q "if True:  # $WHATSAPP_MARKER" "$tmp/app.py" || { echo "FAIL: marker missing"; fails=1; }
    python3 -B -c "import ast; ast.parse(open('$tmp/app.py').read())" || { echo "FAIL: result does not compile"; fails=1; }

    # Idempotence: second run must not double-patch
    out=$(patch_whatsapp_autostart "$tmp/app.py")
    [[ "$out" == SKIP\ already* ]] || { echo "FAIL: not idempotent ($out)"; fails=1; }

    # Upstream-fixed sample: eventlet.spawn instead of a raw thread - leave alone
    cat > "$tmp/fixed.py" <<'EOF'
def outer():
            def _autostart_whatsapp_bot():
                    if not get_bot_config().get("is_paired"):
                        return
            eventlet.spawn(_autostart_whatsapp_bot)
EOF
    out=$(patch_whatsapp_autostart "$tmp/fixed.py")
    [[ "$out" == SKIP\ auto-start* ]] || { echo "FAIL: patched an already-fixed file ($out)"; fails=1; }

    # Unrelated file: no gate present
    echo "print('hello')" > "$tmp/other.py"
    out=$(patch_whatsapp_autostart "$tmp/other.py")
    [[ "$out" == SKIP\ pattern* ]] || { echo "FAIL: matched an unrelated file ($out)"; fails=1; }

    # Patch 2: vulnerable serve_assets, mirrors upstream react_app.py
    cat > "$tmp/react_app.py" <<'EOF'
def serve_assets(filename):
    for ext, encoding in _PRECOMPRESSED_ENCODINGS:
        if ok:
            response = send_from_directory(assets_dir, filename + ext, conditional=False)
            response.headers["Content-Encoding"] = encoding
            response.headers["Accept-Ranges"] = "none"
            break
EOF
    out=$(patch_asset_disposition "$tmp/react_app.py")
    [[ "$out" == PATCHED* ]] || { echo "FAIL: serve_assets not patched ($out)"; fails=1; }
    grep -q '^            response.headers.pop("Content-Disposition", None)' "$tmp/react_app.py" || { echo "FAIL: header pop missing or mis-indented"; fails=1; }
    python3 -B -c "import ast; ast.parse(open('$tmp/react_app.py').read())" || { echo "FAIL: react_app result does not compile"; fails=1; }
    out=$(patch_asset_disposition "$tmp/react_app.py")
    [[ "$out" == SKIP\ already* ]] || { echo "FAIL: asset patch not idempotent ($out)"; fails=1; }

    # Upstream-fixed sample: serve_assets sets the header itself - leave alone
    sed 's/"Accept-Ranges"\] = "none"/"Content-Disposition"] = "inline"/' "$tmp/react_app.py" | grep -v OA-PATCH > "$tmp/react_fixed.py"
    out=$(patch_asset_disposition "$tmp/react_fixed.py")
    [[ "$out" == SKIP\ serve_assets* ]] || { echo "FAIL: patched an already-fixed serve_assets ($out)"; fails=1; }

    [ "$fails" -eq 0 ] && echo -e "${GREEN}✓ self-test passed${NC}" || echo -e "${RED}✗ self-test failed${NC}"
    return "$fails"
}

main() {
    if [ "${1:-}" = "--self-test" ]; then self_test; exit $?; fi

    echo -e "${BLUE}Applying known-issue mitigations...${NC}"

    if [ -n "${1:-}" ]; then
        apply_to_instance "$1"
    else
        local found=0
        for dir in "$BASE_DIR"/openalgo*/; do
            [ -d "$dir" ] || continue
            apply_to_instance "${dir%/}"; found=1
        done
        [ "$found" -eq 0 ] && echo -e "${YELLOW}⚠ No instances found under $BASE_DIR${NC}"
    fi

    # oa-auto-update.sh reads this line: it restarts the instance only when Patched > 0
    echo -e "${BLUE}Patched: $PATCHED  Skipped: $SKIPPED  Failed: $FAILED${NC}"
    [ "$FAILED" -gt 0 ] && exit 1
    exit 0
}

main "$@"
