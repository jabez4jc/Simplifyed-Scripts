#!/bin/bash
# OpenAlgo Utility - Apply Simplifyed branding to an instance
#
# OpenAlgo serves a PRE-BUILT React app: blueprints/react_app.py serves every
# route out of frontend/dist, and frontend/dist is committed upstream. Editing
# frontend/src would need node + `npm run build` on every server on every
# update, so this patches frontend/dist directly instead.
#
# Installers and oa-update.sh call this after any git clone/pull, because a
# pull (or the reset --hard fallback) restores upstream's dist.
#
# Every replacement here MUST be:
#   - idempotent (safe to run repeatedly; once applied the patterns stop matching)
#   - pattern-matched, never line/offset-based (chunk hashes change every build)
#   - degrade to "less branding", never to a broken page, if a pattern stops matching
#
# Deliberately NOT renamed: docs.openalgo.in links, OPENALGO_* env vars, the
# lowercase `openalgo` Python SDK package name, service names, DB paths,
# API fields, browser storage keys.
#
# Usage:
#   oa-apply-branding.sh                    # re-brand instances already marked (update path)
#   oa-apply-branding.sh all                # retrofit every instance on this server, and mark them
#   oa-apply-branding.sh openalgoN          # brand one instance (name or path), and mark it
#   oa-apply-branding.sh --self-test        # verify patch logic against a synthetic dist
#
# Branding takes effect on the next page load: Flask reads frontend/dist per
# request, so no service restart is needed.
#
# AGPL-3.0: OpenAlgo's licence, copyright and source-availability obligations
# survive rebranding. This changes presentation only.

set -uo pipefail

BASE_DIR="/var/python/openalgo-flask"
BRAND_URL="${BRAND_URL:-https://simplifyed.in}"
BRAND_NAME="Simplifyed"
MARKER_FILE=".simplifyed-branding"   # untracked, so git reset --hard keeps it

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
ASSET_DIR="$SCRIPT_DIR/branding/assets"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; BLUE='\033[0;34m'; NC='\033[0m'

BRANDED=0; SKIPPED=0; FAILED=0

brand_instance() {
    local dir="$1" mark_it="$2"
    local dist="$dir/frontend/dist"

    if [ ! -f "$dist/index.html" ]; then
        echo -e "${YELLOW}⚠ $dir: no frontend/dist — nothing to brand${NC}"
        SKIPPED=$((SKIPPED + 1))
        return 0
    fi

    for a in favicon.ico favicon-16.png favicon-32.png apple-touch-icon.png mark-192.png mark-512.png; do
        if [ ! -f "$ASSET_DIR/$a" ]; then
            echo -e "${RED}✗ Missing branding asset: $ASSET_DIR/$a${NC}"
            FAILED=$((FAILED + 1))
            return 1
        fi
    done

    # Start from upstream's dist, so rewrites an older version of this script
    # made (in place, or e.g. /learn and docs links sent to simplifyed.in) are
    # undone too.
    git -c safe.directory="$dir" -C "$dir" checkout -- frontend/dist 2>/dev/null

    # Text pass first: it guards, and refuses to touch anything if upstream has
    # started using "OpenAlgo" as a value. Assets are only swapped once it passes.
    python3 - "$dir" "$BRAND_URL" "$BRAND_NAME" "$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")" <<'PY'
import gzip, hashlib, os, re, sys
from pathlib import Path

root, brand_url, brand_name = Path(sys.argv[1]), sys.argv[2].rstrip("/"), sys.argv[3]
dist = root / "frontend" / "dist"
assets = dist / "assets"

# Branded chunks are written under their OWN names (<chunk>.sfy-<tag>.js) and
# only the branded index.html points at them; upstream's files stay untouched.
# Flask serves /assets/* as immutable for a year, so a chunk rebranded in place
# never reaches a browser or CDN that once fetched it unbranded (every visit
# while the guard below refused to brand, 6 Nov - 2 Dec 2026). The tag hashes
# this script and the brand, so changed rules get new URLs too.
tag = ".sfy-" + hashlib.sha256(Path(sys.argv[4]).read_bytes()
                               + f"{brand_url}|{brand_name}".encode()).hexdigest()[:6]
ours = re.compile(r"\.sfy-[0-9a-f]{6}\.js$")
upstream = sorted(p for p in assets.glob("*.js") if not ours.search(p.name))
renamed = {p.name: p.name[:-3] + tag + ".js" for p in upstream}
# Chunk names hold dots (html2canvas-pro.esm-<hash>.js), so match any file-ish
# name and rename only exact chunk names: ./X.js imports, "assets/X.js" preload
# lists, new URL("X.js", import.meta.url) workers, /assets/X.js in index.html.
chunk_ref = re.compile(r"(?<![\w.-])[\w.-]+\.js(?![\w.-])")

def relink(text):
    return chunk_ref.sub(lambda m: renamed.get(m.group(0), m.group(0)), text)

def write(path, data):
    """Atomic, and only when the bytes differ: a torn read of an immutable
    asset would be cached for a year, and an unchanged file keeps its .gz."""
    if path.is_file() and path.read_bytes() == data:
        return False
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(data)
    os.replace(tmp, path)
    return True

# Social links (footer icons, Login, FAQ, Home) go to Simplifyed's own
# accounts. Exact URLs only: the lookahead leaves e.g. .../openalgo/issues alone.
social_map = {
    r"https://github\.com/marketcalls/openalgo": "https://github.com/jabez4jc",
    r"https://(?:www\.)?openalgo\.in/discord": "https://discord.gg/aGX5aHWMj",
    r"https://(?:www\.)?(?:x|twitter)\.com/openalgoHQ": "https://x.com/jabez4jc",
    r"https://(?:www\.)?youtube\.com/@openalgo": "https://www.youtube.com/@SimplifyedAI",
}
social_map = {re.compile(k + r"(?![\w/.-])"): v for k, v in social_map.items()}
# The openalgo.in HOMEPAGE becomes brand_url, but other openalgo.in pages
# (/learn, /roadmap) and docs.openalgo.in stay upstream: those are OpenAlgo's
# documentation, with no simplifyed.in equivalent.
home_link = re.compile(r"https://(?:www\.)?openalgo\.in(?![\w-]|[./][\w-])")

# This overlay assumes capitalised "OpenAlgo" is ALWAYS display copy — true of
# every occurrence in upstream today. If upstream ever uses it as a VALUE (a
# compared constant, an object/JSON key, a storage key, a URL path), a blind
# replace would silently change behaviour rather than just wording. Refuse to
# brand at all in that case: an unbranded instance is a cosmetic problem, a
# subtly miswired one is not.
suspicious = [
    ("compared as a constant",
     re.compile(r"(?:===?|!==?)\s*[`\"']OpenAlgo")),
    ("compared as a constant",
     re.compile(r"[`\"']OpenAlgo[^`\"'\n]*[`\"']\s*(?:===?|!==?)")),
    ("used as an object or JSON key",
     re.compile(r"[{,]\s*[`\"']OpenAlgo[^`\"'\n]*[`\"']\s*:")),
    ("used as a switch/case constant",
     re.compile(r"\bcase\s+[`\"']OpenAlgo")),
    ("used as a browser storage key",
     re.compile(r"(?:getItem|setItem|removeItem)\(\s*[`\"'][^`\"'\n]*OpenAlgo")),
    ("used inside a URL or request path",
     re.compile(r"[`\"'](?:/|https?://)[^`\"'\n]*OpenAlgo")),
]

# Known-benign matches, reviewed one by one. Each is a comparison where BOTH
# operands are literals in the same chunk, so rewriting them together preserves
# the comparison exactly. Written loosely enough to survive minifier variable
# renaming, but tightly enough that a real change upstream stops matching and
# re-arms the guard.
benign = [
    # usePageTitle: document.title = t === 'OpenAlgo' ? 'OpenAlgo' : `${t} | OpenAlgo`
    re.compile(r"document\.title\s*=\s*\w+\s*===?\s*`OpenAlgo`\s*\?\s*`OpenAlgo`\s*:\s*`\$\{\w+\} \| OpenAlgo`"),
]

# The only "OpenAlgo" the rewrite touches: a standalone word. Skipped: parts of
# identifiers and filenames (OpenAlgoChart-<hash>.js imports, OpenAlgoDataFeed
# exports, OpenAlgoSetup.exe, OpenAlgo.Desktop_<ver>), paths and repo names
# (/Applications/OpenAlgo Desktop.app, marketcalls/OpenAlgo-Excel), and the
# names of OpenAlgo's own products (OpenAlgo MCP / Skills / Desktop).
brand_word = re.compile(r"(?<![\w/.-])OpenAlgo(?![\w-]|\.\w| (?:MCP|Skills|Desktop)\b)")

def guard(text, label):
    allowed = [m.span() for p in benign for m in p.finditer(text)]
    rewritten = [m.start() for m in brand_word.finditer(text)]
    hits = []
    for reason, pattern in suspicious:
        for m in pattern.finditer(text):
            if any(lo <= m.start() and m.end() <= hi for lo, hi in allowed):
                continue
            # Only a value the rewrite would actually change is a problem.
            if not any(m.start() <= s < m.end() for s in rewritten):
                continue
            start = max(0, m.start() - 40)
            hits.append(f"    {label}: {reason}\n      ...{text[start:m.end() + 40]}...")
    return hits

brand_host = brand_url.split("://", 1)[-1]

def rewrite(text):
    for old, new in social_map.items():
        text = old.sub(new, text)
    text = home_link.sub(brand_url, text)
    # Bare hostnames rendered as visible link text (the footer's "www.openalgo.in",
    # a chart annotation) are not URLs and so are missed above. The lookarounds
    # spare docs.openalgo.in, //openalgo.in/... URLs and "openalgo.in/<path>".
    text = re.sub(r"(?<![\w./])(?:www\.)?openalgo\.in(?![\w-]|[./][\w-])", brand_host, text)
    # Capitalised "OpenAlgo" is display copy everywhere in this app. Lowercase
    # `openalgo` is left alone: it is the SDK package name and env-var prefix.
    # See brand_word for what is deliberately left alone.
    text = brand_word.sub(brand_name, text)
    # ...except the lowercase visual wordmark in the Flow / Playground headers,
    # which is the only lowercase occurrence rendered as a brand name.
    text = re.sub(r"(className:.font-semibold text-sm.,children:.)openalgo(.)",
                  lambda m: m.group(1) + brand_name + m.group(2), text)
    # Chart watermark glyph. The label next to it is already rewritten above.
    text = text.replace("/images/openalgo-glyph.svg", "/images/simplifyed-glyph.png")
    return text

targets = upstream + [dist / "index.html"]
findings = []
for path in targets:
    findings += guard(path.read_text(encoding="utf-8"), path.name)
if findings:
    print("  REFUSING TO BRAND: upstream now uses \"OpenAlgo\" as a value, not just\n"
          "  display copy. Rebranding it would change behaviour, not just wording.\n"
          "  Review these and narrow the rewrite rules in oa-apply-branding.sh:\n"
          + "\n".join(findings[:10])
          + (f"\n    ...and {len(findings) - 10} more" if len(findings) > 10 else ""),
          file=sys.stderr)
    sys.exit(2)

changed = 0
for path in upstream:
    data = relink(rewrite(path.read_text(encoding="utf-8"))).encode("utf-8")
    new = assets / renamed[path.name]
    if write(new, data):
        changed += 1
        # serve_assets() prefers <asset>.gz; upstream builds it at startup, but
        # this also runs on live instances, so build it here (after the source:
        # upstream treats a .gz at least as new as its source as current).
        gz = new.with_name(new.name + ".gz")
        if len(data) >= 1024:
            write(gz, gzip.compress(data, compresslevel=9, mtime=0))
        elif gz.exists():
            gz.unlink()

index = dist / "index.html"
text = relink(rewrite(index.read_text(encoding="utf-8")))
text = re.sub(r'(<meta name="description" content=")' + re.escape(brand_name) + r' - [^"]*"',
              r'\g<1>' + brand_name + ' - Algorithmic Trading Platform"', text)
# Browsers cache /favicon.ico hard. A stable query string forces one refetch.
if "?v=sfy1" not in text:
    text = text.replace('href="/favicon.ico"', 'href="/favicon.ico?v=sfy1"')
    text = text.replace('href="/apple-touch-icon.png"', 'href="/apple-touch-icon.png?v=sfy1"')
# Sized favicons + PWA manifest. Flask serves only three root-level files, so
# these live under /images/, which serve_images() exposes from dist/images.
if "/images/favicon-32.png" not in text:
    text = text.replace('<link rel="apple-touch-icon"',
        '<link rel="icon" type="image/png" sizes="16x16" href="/images/favicon-16.png?v=sfy1" />\n'
        '    <link rel="icon" type="image/png" sizes="32x32" href="/images/favicon-32.png?v=sfy1" />\n'
        '    <link rel="manifest" href="/images/site.webmanifest?v=sfy1" />\n'
        '    <link rel="apple-touch-icon"', 1)
write(index, text.encode("utf-8"))
for stale in (dist / "index.html.gz", dist / "index.html.br"):
    if stale.exists():
        stale.unlink()
# Only now, with index.html pointing at the new set: drop branded chunks of
# earlier builds or tags, and .br files nothing generates any more.
keep = set(renamed.values())
for p in assets.iterdir():
    base = p.name[:-3] if p.name.endswith((".gz", ".br")) else p.name
    if (ours.search(base) and base not in keep) or p.name.endswith(".br"):
        p.unlink()

# Terminal banner only. Runtime identifiers (OPENALGO_*, DB paths) untouched.
app = root / "app.py"
if app.exists():
    text = app.read_text(encoding="utf-8")
    text = text.replace("Starting OpenAlgo...", f"Starting {brand_name}...")
    text = text.replace('f" OpenAlgo v{_ver} "', 'f" %s v{_ver} "' % brand_name)
    text = text.replace('"Your Personal Algo Trading Platform"',
                        f'"{brand_name} Algorithmic Trading Platform"')
    app.write_text(text, encoding="utf-8")

print(f"  {changed} asset chunk(s) written as *{tag}.js")
if list(dist.rglob("*")) and "OpenAlgo" in index.read_text(encoding="utf-8"):
    print("  WARNING: index.html still mentions OpenAlgo", file=sys.stderr)
PY

    local rc=$?
    if [ $rc -ne 0 ]; then
        echo -e "${RED}✗ $dir: branding failed — instance left with upstream branding${NC}"
        FAILED=$((FAILED + 1))
        return 1
    fi

    # Square mark fills every square logo slot the app serves.
    install -Dm0644 "$ASSET_DIR/favicon.ico"          "$dist/favicon.ico"
    install -Dm0644 "$ASSET_DIR/apple-touch-icon.png" "$dist/apple-touch-icon.png"
    install -Dm0644 "$ASSET_DIR/mark-192.png"         "$dist/logo.png"
    install -Dm0644 "$ASSET_DIR/mark-192.png"         "$dist/images/android-chrome-192x192.png"
    install -Dm0644 "$ASSET_DIR/mark-192.png"         "$dist/images/simplifyed-glyph.png"
    install -Dm0644 "$ASSET_DIR/favicon-16.png"       "$dist/images/favicon-16.png"
    install -Dm0644 "$ASSET_DIR/favicon-32.png"       "$dist/images/favicon-32.png"
    install -Dm0644 "$ASSET_DIR/mark-192.png"         "$dist/images/favicon-192.png"
    install -Dm0644 "$ASSET_DIR/mark-512.png"         "$dist/images/favicon-512.png"
    cat > "$dist/images/site.webmanifest" <<EOF
{
  "name": "$BRAND_NAME",
  "short_name": "$BRAND_NAME",
  "icons": [
    {"src": "/images/favicon-192.png?v=sfy1", "sizes": "192x192", "type": "image/png"},
    {"src": "/images/favicon-512.png?v=sfy1", "sizes": "512x512", "type": "image/png"}
  ]
}
EOF

    # Branding an instance on purpose also ends an earlier opt-out
    [ "$mark_it" = "mark" ] && touch "$dir/$MARKER_FILE" && rm -f "$dir/.simplifyed-no-branding"
    chown -R www-data:www-data "$dist" 2>/dev/null
    echo -e "${GREEN}✓ $dir branded ($BRAND_NAME)${NC}"
    BRANDED=$((BRANDED + 1))
    return 0
}

self_test() {
    echo -e "${BLUE}Self-test: synthetic dist${NC}"
    local tmp; tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' RETURN
    mkdir -p "$tmp/frontend/dist/assets" "$tmp/frontend/dist/images"

    cat > "$tmp/frontend/dist/index.html" <<'EOF'
<!doctype html><html><head>
<link rel="icon" href="/favicon.ico" />
<link rel="apple-touch-icon" href="/apple-touch-icon.png" />
<meta name="description" content="OpenAlgo - Open Source, Self-Hosted Trading Platform for Algo, Options and Discretionary Traders" />
<title>OpenAlgo</title>
<script type="module" crossorigin src="/assets/index-aaa111.js"></script>
</head><body></body></html>
EOF
    cat > "$tmp/frontend/dist/assets/index-aaa111.js" <<'EOF'
import{a}from"./Home-abc123.js";const d=["assets/Misc-def456.js","assets/index-x.css"];
w=new URL("Misc-def456.js",import.meta.url);x="./x-Home-abc123.js";t=`OpenAlgo`;
EOF
    cat > "$tmp/frontend/dist/assets/Home-abc123.js" <<'EOF'
(0,M.jsx)(`img`,{src:`/logo.png`,alt:`OpenAlgo`,className:`h-8 w-8`}),(0,M.jsx)(`span`,{className:`text-xl font-semibold`,children:`OpenAlgo`})
children:[`OpenAlgo MCP`,a];children:[`OpenAlgo Skills`,b];p=`Connect your OpenAlgo account`
EOF
    cat > "$tmp/frontend/dist/assets/Misc-def456.js" <<'EOF'
a=`https://openalgo.in/discord`;b=`https://docs.openalgo.in/getting-started`;
l=`https://www.openalgo.in/learn`;r=`https://openalgo.in/roadmap`;h=`https://openalgo.in`;
gh=`https://github.com/marketcalls/openalgo`;gi=`https://github.com/marketcalls/openalgo/issues`;
xt=`https://x.com/openalgoHQ`;yt=`https://www.youtube.com/@openalgo`;
w=(0,B.jsx)(`a`,{href:`https://www.openalgo.in`,children:`www.openalgo.in`});
v=(0,B.jsx)(`a`,{href:`https://docs.openalgo.in`,children:`docs.openalgo.in`});
p={text:`openalgo.in`,showarrow:!1};
c=`OpenAlgo Charts`;d=`/images/openalgo-glyph.svg`;
e=(0,q.jsx)(`span`,{className:`font-semibold text-sm`,children:`openalgo`});
f=(0,k.jsx)(`code`,{className:`bg-muted px-1 rounded`,children:`openalgo`});
g=`OPENALGO_API_KEY`;h=localStorage.getItem(`openalgo_theme`);
import{n as Ae}from"./OpenAlgoChart-mu29D_Fk.js";m={OpenAlgoDataFeed:()=>Ju};
dl=`https://github.com/marketcalls/OpenAlgo-Excel/releases/download/v1/OpenAlgoSetup.exe`;
q=`xattr -dr com.apple.quarantine "/Applications/OpenAlgo Desktop.app"`;n={name:`OpenAlgo Desktop`};
EOF
    printf '/*%01100d*/\n' 0 >> "$tmp/frontend/dist/assets/Misc-def456.js"   # >= 1 KB: gets a .gz
    cp "$tmp/frontend/dist/assets/Misc-def456.js" "$tmp/Misc.upstream"
    # Branded chunks of an earlier tag/build: removed once index.html moves on
    printf 'old' > "$tmp/frontend/dist/assets/Old-zzz999.sfy-000000.js"
    printf 'old' > "$tmp/frontend/dist/assets/Old-zzz999.sfy-000000.js.gz"
    printf 'print("Starting OpenAlgo...")\n_t = f" OpenAlgo v{_ver} "\n_sl = "Your Personal Algo Trading Platform"\n' > "$tmp/app.py"

    BRANDED=0; SKIPPED=0; FAILED=0
    brand_instance "$tmp" "nomark" >/dev/null 2>&1

    local fails=0
    check() { # description, expected-to-be-found, file
        if grep -qF "$2" "$3"; then echo -e "  ${GREEN}✓${NC} $1"; else echo -e "  ${RED}✗${NC} $1"; fails=$((fails+1)); fi
    }
    check_absent() {
        if grep -qF "$2" "$3"; then echo -e "  ${RED}✗${NC} $1"; fails=$((fails+1)); else echo -e "  ${GREEN}✓${NC} $1"; fi
    }
    local idx="$tmp/frontend/dist/index.html" a="$tmp/frontend/dist/assets"
    local misc home entry
    misc=$(echo "$a"/Misc-def456.sfy-*.js); home=$(echo "$a"/Home-abc123.sfy-*.js)
    entry=$(echo "$a"/index-aaa111.sfy-*.js)

    check        "title rebranded"                  "<title>Simplifyed</title>" "$idx"
    check        "description rebranded"            "Simplifyed - Algorithmic Trading Platform" "$idx"
    check        "favicon cache-buster added"       "/favicon.ico?v=sfy1" "$idx"
    check        "sized favicon linked"             "/images/favicon-32.png?v=sfy1" "$idx"
    check        "manifest linked"                  "/images/site.webmanifest?v=sfy1" "$idx"
    check        "manifest written"                 "/images/favicon-512.png" "$tmp/frontend/dist/images/site.webmanifest"
    check        "homepage link rebranded"          "h=\`https://simplifyed.in\`" "$misc"
    check        "GitHub link rebranded"            "gh=\`https://github.com/jabez4jc\`" "$misc"
    check        "GitHub sub-path untouched"        "gi=\`https://github.com/marketcalls/openalgo/issues\`" "$misc"
    check        "Discord link rebranded"           "a=\`https://discord.gg/aGX5aHWMj\`" "$misc"
    check        "X link rebranded"                 "xt=\`https://x.com/jabez4jc\`" "$misc"
    check        "YouTube link rebranded"           "yt=\`https://www.youtube.com/@SimplifyedAI\`" "$misc"
    check        "openalgo.in/learn preserved"      "https://www.openalgo.in/learn" "$misc"
    check        "openalgo.in/roadmap preserved"    "https://openalgo.in/roadmap" "$misc"
    check_absent "no docs.simplifyed.in"            "docs.simplifyed" "$misc"
    check        "docs.openalgo.in preserved"       "https://docs.openalgo.in/getting-started" "$misc"
    check        "footer link label rebranded"      "children:\`simplifyed.in\`" "$misc"
    check        "bare hostname in chart rebranded" "text:\`simplifyed.in\`" "$misc"
    check        "docs link label preserved"        "children:\`docs.openalgo.in\`" "$misc"
    check        "display copy rebranded"           "Simplifyed Charts" "$misc"
    check        "chart glyph repointed"            "/images/simplifyed-glyph.png" "$misc"
    check        "lowercase wordmark rebranded"     "text-sm\`,children:\`Simplifyed\`" "$misc"
    check_absent "SDK package name preserved"       "rounded\`,children:\`Simplifyed\`" "$misc"
    check        "SDK package name still openalgo"  "rounded\`,children:\`openalgo\`" "$misc"
    check        "env var preserved"                "OPENALGO_API_KEY" "$misc"
    check        "chunk filename import preserved"  "./OpenAlgoChart-mu29D_Fk.js" "$misc"
    check        "export identifier preserved"      "OpenAlgoDataFeed:" "$misc"
    check        "download URL preserved"           "OpenAlgo-Excel/releases/download/v1/OpenAlgoSetup.exe" "$misc"
    check        "app path preserved"               "/Applications/OpenAlgo Desktop.app" "$misc"
    check        "OpenAlgo Desktop kept"            "name:\`OpenAlgo Desktop\`" "$misc"
    check        "storage key preserved"            "openalgo_theme" "$misc"
    check        "home wordmark is text, rebranded" "children:\`Simplifyed\`" "$home"
    check        "OpenAlgo MCP kept"                "\`OpenAlgo MCP\`" "$home"
    check        "OpenAlgo Skills kept"             "\`OpenAlgo Skills\`" "$home"
    check        "other Home copy rebranded"        "Connect your Simplifyed account" "$home"
    check        "app.py banner rebranded"          "Starting Simplifyed..." "$tmp/app.py"
    # Branded chunks live under their own names, so no browser or CDN can hold
    # an unbranded copy of the URL. Upstream's files are left as they were.
    check        "index.html loads branded entry"   "src=\"/assets/$(basename "$entry")\"" "$idx"
    check        "static import relinked"           "from\"./$(basename "$home")\"" "$entry"
    check        "preload list relinked"            "\"assets/$(basename "$misc")\"" "$entry"
    check        "worker URL relinked"              "new URL(\"$(basename "$misc")\"" "$entry"
    check        "CSS and look-alike names kept"    "\"assets/index-x.css\"]" "$entry"
    check        "name suffix not relinked"         "x=\"./x-Home-abc123.js\"" "$entry"
    check        "entry copy rebranded"             "t=\`Simplifyed\`" "$entry"
    if cmp -s "$a/Misc-def456.js" "$tmp/Misc.upstream"; then echo -e "  ${GREEN}✓${NC} upstream chunk untouched"
    else echo -e "  ${RED}✗${NC} upstream chunk untouched"; fails=$((fails+1)); fi
    if [ ! -e "$a/Old-zzz999.sfy-000000.js" ] && [ ! -e "$a/Old-zzz999.sfy-000000.js.gz" ]; then
        echo -e "  ${GREEN}✓${NC} earlier branded chunks removed"
    else echo -e "  ${RED}✗${NC} earlier branded chunks removed"; fails=$((fails+1)); fi

    # serve_assets() prefers the .gz, so it must hold the branded bytes.
    if [ -f "$misc.gz" ] && gzip -dc "$misc.gz" | cmp -s - "$misc"; then
        echo -e "  ${GREEN}✓${NC} .gz sibling matches the branded chunk"
    else
        echo -e "  ${RED}✗${NC} .gz sibling matches the branded chunk"; fails=$((fails+1))
    fi

    # Idempotency: a second pass must change nothing, file names included.
    snapshot() { (cd "$tmp" && ls -R frontend && cat frontend/dist/index.html frontend/dist/assets/* app.py) | { md5sum 2>/dev/null || md5; }; }
    local before; before=$(snapshot)
    brand_instance "$tmp" "nomark" >/dev/null 2>&1
    local after; after=$(snapshot)
    if [ "$before" = "$after" ]; then
        echo -e "  ${GREEN}✓${NC} idempotent on re-run"
    else
        echo -e "  ${RED}✗${NC} idempotent on re-run"; fails=$((fails+1))
    fi

    # Guard: a future upstream that uses "OpenAlgo" as a value must abort the
    # whole overlay, leaving the instance untouched rather than half-rewritten.
    local guard_dir; guard_dir=$(mktemp -d)
    mkdir -p "$guard_dir/frontend/dist/assets" "$guard_dir/frontend/dist/images"
    cp "$idx" "$guard_dir/frontend/dist/index.html"
    printf 'if(x.platform===`OpenAlgo`){go()}\n' > "$guard_dir/frontend/dist/assets/Danger-000.js"
    local before_guard; before_guard=$(cat "$guard_dir/frontend/dist/assets/Danger-000.js")
    BRANDED=0; SKIPPED=0; FAILED=0
    if brand_instance "$guard_dir" "nomark" >/dev/null 2>&1; then
        echo -e "  ${RED}✗${NC} guard aborts when OpenAlgo is used as a value"; fails=$((fails+1))
    elif [ "$(cat "$guard_dir/frontend/dist/assets/Danger-000.js")" = "$before_guard" ] \
         && [ ! -f "$guard_dir/frontend/dist/logo.png" ] \
         && ! compgen -G "$guard_dir/frontend/dist/assets/*.sfy-*" >/dev/null; then
        echo -e "  ${GREEN}✓${NC} guard aborts and changes nothing when OpenAlgo is a value"
    else
        echo -e "  ${RED}✗${NC} guard aborted but left partial changes"; fails=$((fails+1))
    fi
    rm -rf "$guard_dir"

    if [ $fails -eq 0 ]; then
        echo -e "${GREEN}Self-test passed${NC}"; return 0
    fi
    echo -e "${RED}Self-test failed: $fails check(s)${NC}"; return 1
}

# --- main ---
case "${1:-}" in
    --self-test)
        self_test
        exit $?
        ;;
    "")
        # Update path: re-brand every instance already marked for branding.
        shopt -s nullglob
        for dir in "$BASE_DIR"/openalgo[0-9]*; do
            [ -d "$dir" ] || continue
            [ -f "$dir/$MARKER_FILE" ] || continue
            brand_instance "$dir" "nomark"
        done
        shopt -u nullglob
        if [ $((BRANDED + SKIPPED + FAILED)) -eq 0 ]; then
            echo -e "${BLUE}No instances marked for branding${NC}"
        fi
        ;;
    all)
        # Retrofit: brand and mark every instance on this server.
        shopt -s nullglob
        for dir in "$BASE_DIR"/openalgo[0-9]*; do
            [ -d "$dir" ] || continue
            brand_instance "$dir" "mark"
        done
        shopt -u nullglob
        if [ $((BRANDED + SKIPPED + FAILED)) -eq 0 ]; then
            echo -e "${RED}No instances found in $BASE_DIR${NC}" >&2
            exit 1
        fi
        echo -e "${BLUE}Branded: $BRANDED, skipped: $SKIPPED, failed: $FAILED${NC}"
        ;;
    -h|--help)
        sed -n '2,30p' "${BASH_SOURCE[0]}"
        exit 0
        ;;
    *)
        # An instance directory, or its name (openalgo3)
        dir="$1"; [ -d "$dir" ] || dir="$BASE_DIR/$1"
        if [ ! -f "$dir/app.py" ]; then
            echo -e "${RED}Not an OpenAlgo instance: $1${NC}" >&2
            exit 1
        fi
        brand_instance "$dir" "mark"
        ;;
esac

[ $FAILED -gt 0 ] && exit 1
exit 0
