#!/bin/sh
# singA — Transparent Proxy Gateway Installer
# Supports: OpenWrt snapshot (apk-based), MT7981/arm64 (Netis NX31, Xiaomi AX3000T, etc.)
# Usage:    sh install.sh [--dry-run]
#           SINGA_CORE=lean|full sh install.sh   (skips the question about the core variant)

set -e

DRY_RUN=0
[ "$1" = "--dry-run" ] && DRY_RUN=1

# ── REPOSITORY SETUP FOR AUTO-DOWNLOADING UTILITIES ───────────────────────────
SB_REPO="infinjest/singA"
BRANCH="main"
RAW_BASE="https://raw.githubusercontent.com/${SB_REPO}/${BRANCH}"
SINGA_VERSION="0.11.1"

# ── Helpers ───────────────────────────────────────────────────────────────────
log() { echo "[singA] $*"; }
ok()  { echo "        ✓ $*"; }
die() { echo "        ✗ $*" >&2; exit 1; }

run() {
    if [ "$DRY_RUN" = "1" ]; then
        echo "        ~ $*"
    else
        eval "$*"
    fi
}

inst() {
    if [ "$DRY_RUN" = "1" ]; then
        echo "        ~ install -m $1 $2 → $3"
    else
        cp "$2" "$3"
        chmod "$1" "$3"
    fi
}

# Flexible deploy: prefer local files, fall back to downloading from GitHub
deploy_utility() {
    local file_name="$1" system_path="$2" mode="$3"
    if [ -f "${SCRIPT_DIR}/${file_name}" ]; then
        inst "$mode" "${SCRIPT_DIR}/${file_name}" "$system_path"
    elif [ -f "${SRC}/${file_name}" ]; then
        inst "$mode" "${SRC}/${file_name}" "$system_path"
    else
        log "       File ${file_name} not found locally. Downloading from GitHub..."
        if [ "$DRY_RUN" != "1" ]; then
            mkdir -p "$(dirname "$system_path")"
            curl -sL --http1.1 --max-time 30 --retry 5 --retry-delay 3 --retry-connrefused \
                "${RAW_BASE}/${file_name}" -o "$system_path" || die "Failed to download ${file_name}"
            chmod "$mode" "$system_path"
        else
            echo "        ~ curl -sL ${RAW_BASE}/${file_name} -o $system_path"
        fi
    fi
}

# ── Configuration & Arch Detection ────────────────────────────────────────────
UNAME_M=$(uname -m)
case "$UNAME_M" in
    aarch64|arm64) ARCH="linux-arm64" ;;
    # only linux-arm64 is mirrored (.github/workflows/mirror-singbox.yml): another arch would 404 below
    *) die "Unsupported architecture: $UNAME_M — only arm64 is currently built/mirrored. Supported hardware: MT7981/arm64 (Netis NX31, Xiaomi AX3000T, etc.)" ;;
esac

log "Detected architecture: ${UNAME_M} -> Target build: ${ARCH}"

SING_BOX_DIR="/etc/sing-box"
LIB_DIR="/usr/lib/singbox"
PKG_LOG="${LIB_DIR}/installed-packages"     # packages added by this installer; uninstall --purge removes them
RPCD_DIR="/usr/libexec/rpcd"
ACL_DIR="/usr/share/rpcd/acl.d"
WWW_DIR="/www/singbox"
UI_PORT="1104"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="${SCRIPT_DIR}/src"

# ── 1. Dependencies (apk vs opkg) ─────────────────────────────────────────────
log "[1/8] Checking dependencies..."
PKGS="curl ca-bundle kmod-nft-tproxy kmod-nft-socket lua luac libuci-lua libubus-lua unzip luci-lib-jsonc rpcd-mod-rpcsys uhttpd openssl-util coreutils-base64"

# installs one package if it is missing and records it (the uninstaller removes only what was added here)
ensure_pkg() {
    local mgr="$1" pkg="$2"
    case "$mgr" in
        apk)  apk info -e "$pkg" >/dev/null 2>&1 && return 0 ;;
        opkg) opkg list-installed 2>/dev/null | grep -q "^${pkg} " && return 0 ;;
    esac
    log "       Installing ${pkg} via ${mgr}..."
    if [ "$DRY_RUN" = "1" ]; then echo "        ~ ${mgr} install ${pkg}"; return 0; fi
    local installed=1
    case "$mgr" in
        apk)  apk add "$pkg" >/dev/null 2>&1 && installed=0 ;;
        opkg) opkg install "$pkg" >/dev/null 2>&1 && installed=0 ;;
    esac
    if [ "$installed" = "0" ]; then
        mkdir -p "$LIB_DIR"
        echo "$pkg" >> "$PKG_LOG"
    else
        echo "       WARNING: failed to install ${pkg}, continuing..."
    fi
}

PKG_MGR=""
if command -v apk >/dev/null 2>&1; then PKG_MGR="apk"; elif command -v opkg >/dev/null 2>&1; then PKG_MGR="opkg"; fi
if [ -n "$PKG_MGR" ]; then
    log "       Package manager: ${PKG_MGR}"
    run "${PKG_MGR} update >/dev/null 2>&1 || true"
    for pkg in $PKGS; do ensure_pkg "$PKG_MGR" "$pkg"; done
else
    echo "       WARNING: No known package manager found (neither apk nor opkg). Skipping."
fi
ok "Dependencies handling complete"

# ── 2. Download sing-box-lx ─────────────────────────────────────────────
log "[2/8] Downloading sing-box-lx..."

# Core variant. Both come from the releases of this repo (mirror-singbox.yml): lean = the small build, tag
# "<upstream tag>-singa-lean" (the latest release, the default); full = the unchanged upstream sing-box-lx router
# build, tag "<upstream tag>-full", with NaiveProxy but ~75 MB on flash. Asked once, the answer is kept in UCI
# (singbox.main.core_variant): the panel and singbox-core-update update that variant unless another is picked.
# SINGA_CORE=lean|full skips the question; without a terminal the answer is the installed variant, else lean.
CORE_VARIANT="${SINGA_CORE:-}"
case "$CORE_VARIANT" in lean|full|"") ;; *) die "SINGA_CORE must be 'lean' or 'full', got '${CORE_VARIANT}'" ;; esac
if [ -z "$CORE_VARIANT" ]; then
    CORE_PREV=$(uci -q get singbox.main.core_variant 2>/dev/null || true)
    [ "$CORE_PREV" = "full" ] || CORE_PREV="lean"
    CORE_ANS=""
    if [ -t 0 ] || { [ -t 2 ] && [ -r /dev/tty ]; }; then
        echo "        Core variant:" >&2
        echo "          L  lean - small build (~43 MB), no NaiveProxy" >&2
        echo "          F  full - upstream build with NaiveProxy (~75 MB): on devices with <=128 MB flash it may not fit" >&2
        printf '        Choose [L/F] (Enter = %s): ' "$CORE_PREV" >&2
        if [ -t 0 ]; then
            read -r CORE_ANS || CORE_ANS=""
        else
            { read -r CORE_ANS < /dev/tty; } 2>/dev/null || CORE_ANS=""    # curl | sh: stdin is the pipe
        fi
    fi
    case "$CORE_ANS" in
        [Ff]|[Ff][Uu][Ll][Ll]) CORE_VARIANT="full" ;;
        [Ll]|[Ll][Ee][Aa][Nn]) CORE_VARIANT="lean" ;;
        "") CORE_VARIANT="$CORE_PREV" ;;
        *) log "       Unrecognised answer '${CORE_ANS}', using ${CORE_PREV}"; CORE_VARIANT="$CORE_PREV" ;;
    esac
fi
log "       Core variant: ${CORE_VARIANT}"

# The latest release is the lean one (v1.14.8-lx.52-singa-lean); its pair, the full mirror of the same upstream
# tag, is v1.14.8-lx.52-full
LATEST=$(curl -sL --max-time 15 "https://api.github.com/repos/${SB_REPO}/releases/latest" \
    | grep '"tag_name"' | head -1 | sed 's/.*"tag_name": *"\([^"]*\)".*/\1/')
case "$LATEST" in *-singa-lean) ;; *) die "Cannot find the latest core release — check the internet connection" ;; esac
[ "$CORE_VARIANT" = "full" ] && LATEST="${LATEST%-singa-lean}-full"
[ -n "$LATEST" ] || die "Cannot find a ${CORE_VARIANT} core release — check the internet connection"
# the tag ends up in a URL and in an eval'ed command below: accept only what singbox-core-update accepts
case "$LATEST" in
    v[0-9]*) case "$LATEST" in *[!0-9A-Za-z._-]*) die "Unexpected release tag: ${LATEST}" ;; esac ;;
    *) die "Unexpected release tag: ${LATEST}" ;;
esac
log "       Version: ${LATEST}"

SB_VER="${LATEST#v}"
CORE_BASE="https://github.com/${SB_REPO}/releases/download/${LATEST}"
TARBALL_URL="${CORE_BASE}/sing-box-${SB_VER}-${ARCH}.tar.gz"
SB_TMP="/tmp/singa-sb"
run "rm -rf ${SB_TMP} && mkdir -p ${SB_TMP}"
# a progress bar on a terminal (the download is the longest pause of the install); silent otherwise
CURL_PROGRESS="-s"; [ -t 2 ] && CURL_PROGRESS="-#"
log "       Downloading sing-box-${SB_VER}-${ARCH}.tar.gz..."
run "curl -fL ${CURL_PROGRESS} --max-time 300 '${TARBALL_URL}' -o ${SB_TMP}/sb.tar.gz" || die "Download failed: ${TARBALL_URL}"
if [ "$DRY_RUN" != "1" ]; then
    # the archive is checked against the SHA256SUMS of the release when there is one
    if command -v sha256sum >/dev/null 2>&1; then
        if curl -fsL --max-time 20 "${CORE_BASE}/SHA256SUMS" -o "${SB_TMP}/SHA256SUMS" 2>/dev/null; then
            SUM_WANT=$(awk -v a="sing-box-${SB_VER}-${ARCH}.tar.gz" '$2 == a || $2 == "*" a { print $1; exit }' "${SB_TMP}/SHA256SUMS")
            if [ -n "$SUM_WANT" ]; then
                SUM_HAVE=$(sha256sum "${SB_TMP}/sb.tar.gz" | awk '{print $1}')
                [ "$SUM_WANT" = "$SUM_HAVE" ] || die "Checksum mismatch for the downloaded core: the archive is damaged or was replaced"
                log "       Checksum OK"
            else
                log "       ~ no entry for the archive in SHA256SUMS, checksum not verified"
            fi
        else
            log "       ~ SHA256SUMS not available, checksum not verified"
        fi
    fi
    # Room on flash: the size of the binary comes from the archive listing, the old binary is replaced
    # (its space is freed). Nothing is touched when it does not fit.
    NEW_B=$(tar -tzvf "${SB_TMP}/sb.tar.gz" 2>/dev/null | awk '$NF ~ /(^|\/)sing-box$/ {print $3; exit}')
    AVAIL_KB=$(df -k /overlay 2>/dev/null | awk 'NR==2{print $4}')
    case "$NEW_B" in ''|*[!0-9]*) NEW_B="" ;; esac
    if [ -n "$NEW_B" ] && [ -n "$AVAIL_KB" ]; then
        OLD_KB=0; [ -f /usr/bin/sing-box ] && OLD_KB=$(( $(wc -c < /usr/bin/sing-box) / 1024 ))
        NEED_KB=$(( NEW_B / 1024 + 1024 ))
        if [ $((AVAIL_KB + OLD_KB)) -lt "$NEED_KB" ]; then
            die "Not enough flash space: $((AVAIL_KB / 1024)) MB free (+$((OLD_KB / 1024)) MB of the old core), the ${CORE_VARIANT} core needs $((NEED_KB / 1024)) MB. Free up space or choose lean."
        fi
        log "       Free space in /overlay: $((AVAIL_KB / 1024)) MB, the core needs $((NEED_KB / 1024)) MB — OK"
    fi
fi
log "       Unpacking..."
run "tar -xzf ${SB_TMP}/sb.tar.gz -C ${SB_TMP} 2>/dev/null"
run "rm -f ${SB_TMP}/sb.tar.gz"      # /tmp is RAM: free the archive before the binary is copied

if [ "$DRY_RUN" != "1" ]; then
    SB_BIN=$(find "$SB_TMP" -name "sing-box" -type f 2>/dev/null | head -1)
    [ -n "$SB_BIN" ] || die "sing-box binary not found in archive"
    cp "$SB_BIN" /usr/bin/sing-box || die "Cannot write /usr/bin/sing-box (no space left?)"
    chmod 755 /usr/bin/sing-box
    rm -rf "$SB_TMP"
    ok "$(/usr/bin/sing-box version 2>/dev/null | head -1)"
else
    ok "sing-box binary (dry-run)"
fi

# ── 3. Create directory tree ──────────────────────────────────────────────────
log "[3/8] Creating directories..."
run "mkdir -p ${SING_BOX_DIR} ${WWW_DIR} ${LIB_DIR} ${RPCD_DIR}"

if [ "$DRY_RUN" != "1" ]; then
    rm -rf "${SING_BOX_DIR}/sub_cache"
    ln -sf /var/run/sing-box/sub_cache "${SING_BOX_DIR}/sub_cache"
else
    echo "        ~ rm -rf ${SING_BOX_DIR}/sub_cache && ln -sf /var/run/sing-box/sub_cache ${SING_BOX_DIR}/sub_cache"
fi
ok "Directories ready (sub_cache → RAM, SRS → Flash)"

# ── 4. Install project files from src/ ───────────────────────────────────────
log "[4/8] Installing project files and automation tools..."

SRC_TARBALL_URL="https://codeload.github.com/${SB_REPO}/tar.gz/refs/heads/${BRANCH}"
if [ "$DRY_RUN" != "1" ]; then
    if curl -sL --http1.1 --max-time 30 --retry 3 --retry-delay 3 --retry-connrefused \
        "${SRC_TARBALL_URL}" -o /tmp/singa-src.tar.gz; then
        mkdir -p /tmp/singa-src
        tar -xzf /tmp/singa-src.tar.gz -C /tmp/singa-src
        SRC=$(find /tmp/singa-src -mindepth 1 -maxdepth 1 -type d | head -1)
        ok "Project files archive downloaded"
    else
        echo "       WARNING: archive download failed, falling back to per-file download"
    fi
fi

deploy_utility "src/rpcd--singbox.lua"            "${RPCD_DIR}/singbox"              "755"
deploy_utility "src/sbin--singbox-compiler.lua"   "/usr/sbin/singbox-compiler"       "755"
deploy_utility "src/sbin--singbox-sub-updater.sh" "/usr/sbin/singbox-sub-updater"    "755"
deploy_utility "src/sbin--singbox-watchdog.lua"    "/usr/sbin/singbox-watchdog"       "755"
deploy_utility "src/sbin--singbox-core-update.sh"  "/usr/sbin/singbox-core-update"    "755"
deploy_utility "src/sbin--singbox-node-probe.lua"  "/usr/sbin/singbox-node-probe"      "755"

# ── singbox-logtail (inlined: one file less to keep in sync) ─────────────────
# Runs as its own procd instance ("sing-box-logtail" in the init script): `logread -f -e sing-box |
# singbox-logtail` keeps the last 100 lines of sing-box's output in a tmpfs ring buffer that rpcd get_log
# reads. Independent of the sing-box instance on purpose: a broken pipe here can only cost the log viewer.
if [ "$DRY_RUN" != "1" ]; then
cat > "/usr/sbin/singbox-logtail" << 'SINGBOX_LOGTAIL_LUA'
#!/usr/bin/lua
package.path = package.path .. ";/usr/lib/singbox/?.lua"
local C = require "common"

local LOG_FILE  = "/var/run/sing-box_log.txt"
local MAX_LINES = 100

local buf = {}
for line in io.stdin:lines() do
    buf[#buf + 1] = C.strip_ansi(line)
    if #buf > MAX_LINES then table.remove(buf, 1) end
    -- a full rewrite per line: tmpfs only (no flash wear), 100 lines are cheap
    local f = io.open(LOG_FILE, "w")
    if f then
        f:write(table.concat(buf, "\n"), "\n")
        f:close()
    end
end
SINGBOX_LOGTAIL_LUA
chmod 755 "/usr/sbin/singbox-logtail"
else
    echo "        ~ install -m 755 (inlined) -> /usr/sbin/singbox-logtail"
fi
ok "/usr/sbin/singbox-logtail (inlined)"
deploy_utility "src/initd--sing-box.sh"           "/etc/init.d/sing-box"             "755"
deploy_utility "src/etc-singbox--update-rules.sh" "${SING_BOX_DIR}/update-rules.sh"  "755"
deploy_utility "src/lib--singbox-validate.lua"    "${LIB_DIR}/validate.lua"          "644"
deploy_utility "src/lib--singbox-common.lua"      "${LIB_DIR}/common.lua"            "644"
deploy_utility "src/www--singbox.html"            "${WWW_DIR}/singbox.html"           "644"
deploy_utility "src/www--singbox-logo.gif"        "${WWW_DIR}/logo.gif"               "644"
if [ "$DRY_RUN" != "1" ]; then
    sed -i "s/@@SINGA_VERSION@@/${SINGA_VERSION}/g" "${WWW_DIR}/singbox.html"
fi
deploy_utility "integrity-test.sh"          "/usr/sbin/singbox-integrity-test"    "755"
deploy_utility "compiler-test.sh"           "/usr/sbin/singbox-compiler-test"     "755"
deploy_utility "uninstall.sh"  "/usr/sbin/singbox-uninstall"  "755"
[ "$DRY_RUN" != "1" ] && rm -rf /tmp/singa-src /tmp/singa-src.tar.gz
ok "Core files and automation utilities installed successfully"

# ── 5. Write RPcd ACL (inlined) ───────────────────────────────────────────────
log "[5/8] Writing RPcd ACL..."
if [ "$DRY_RUN" != "1" ]; then
cat > "${ACL_DIR}/singbox.json" << 'EOF'
{
  "singbox-ui": {
    "description": "Sing-Box Control Plane UI access",
    "read": {
      "ubus": { "singbox": ["status", "get_config", "get_active_node", "get_node_health", "get_stats", "core_update_status", "node_probe_status"] },
      "uci":  { "singbox": ["*"] }
    },
    "write": {
      "ubus": { "singbox": [
        "add_node", "edit_node", "del_node", "set_settings",
        "add_rule", "del_rule",
        "add_host", "import_hosts", "del_host", "set_sub_cron",
        "add_subscription", "update_sub", "toggle_sub_node", "toggle_sub_dedicated", "toggle_all_sub_nodes",
        "apply", "update_rules", "check_connectivity", "get_running_config", "get_log",
        "core_update_check", "core_update_start", "node_probe_start"
      ]},
      "uci": { "singbox": ["*"] }
    }
  }
}
EOF
fi
ok "${ACL_DIR}/singbox.json"

# ── 6. UCI default config (inlined, preserved if exists) ─────────────────────
log "[6/8] Setting up UCI config..."
if command -v uci >/dev/null 2>&1; then
    if ! uci -q get singbox.main >/dev/null 2>&1; then
        if [ "$DRY_RUN" != "1" ]; then
            touch /etc/config/singbox
            uci batch << 'UCI'
set singbox.main=main
set singbox.main.enabled=0
set singbox.main.route_mode=2
set singbox.main.custom_dns="https://1.1.1.1/dns-query, https://8.8.8.8/dns-query, https://94.140.15.15/dns-query"
set singbox.main.local_dns="tcp://1.1.1.1, tcp://8.8.8.8, tcp://94.140.14.14"
set singbox.main.dns_remote_detour=direct
set singbox.main.block_dot=1
set singbox.main.watchdog=1
set singbox.main.gomemlimit=75
set singbox.main.cron_schedule="0 4 * * 1"
commit singbox
UCI
        else
            echo "        ~ uci batch: create singbox.main defaults"
        fi
        ok "Default config created"
    else
        # Upgrade — migrate rdbypass → route_mode if needed
        if [ -z "$(uci -q get singbox.main.route_mode 2>/dev/null)" ]; then
            uci set singbox.main.route_mode=3
            uci -q delete singbox.main.rdbypass   2>/dev/null || true
            uci -q delete singbox.main.tproxy_port 2>/dev/null || true   # long gone: the port is fixed
            [ -z "$(uci -q get singbox.main.cron_schedule 2>/dev/null)" ] && \
                uci set singbox.main.cron_schedule="0 4 * * 1"
            uci commit singbox
            ok "Migrated: rdbypass → route_mode=$(uci -q get singbox.main.route_mode)"
        else
            ok "Existing config up to date (route_mode=$(uci -q get singbox.main.route_mode))"
        fi
        # retired options: failover (0.10.3), block_quic / block_ipv6 (0.11.0: both blockings are always on)
        for retired in failover block_quic block_ipv6; do
            if [ -n "$(uci -q get singbox.main.${retired} 2>/dev/null)" ]; then
                uci -q delete singbox.main.${retired}
                uci commit singbox
                ok "Removed retired option singbox.main.${retired}"
            fi
        done
        # block_dot (reject of known public DNS resolvers) is read by the init script with a default of 1,
        # so it is on after an upgrade without being written to UCI; disable: uci set singbox.main.block_dot=0
        if [ -z "$(uci -q get singbox.main.block_dot 2>/dev/null)" ]; then
            log "       Blocking of known public DNS resolvers is on by default (uci set singbox.main.block_dot=0 to disable)"
        fi
        # 0.11.0: Watchdog and GOMEMLIMIT (75 MiB) are on by default; an upgrade turns them on only
        # where the option was never set (an explicit 0 is respected)
        for opt_def in watchdog=1 gomemlimit=75; do
            opt_name="${opt_def%%=*}"; opt_val="${opt_def#*=}"
            if [ -z "$(uci -q get singbox.main.${opt_name} 2>/dev/null)" ]; then
                uci set singbox.main.${opt_name}="${opt_val}"
                uci commit singbox
                ok "Migrated: ${opt_name}=${opt_val} (on by default)"
            fi
        done
        # 0.11.0: "DNS for specific domains" is gone: drop leftover dns_rule sections
        dns_rule_found=0
        for dr_sec in $(uci -q show singbox 2>/dev/null | sed -n "s/^singbox\.\([^.=]*\)=dns_rule$/\1/p"); do
            uci -q delete "singbox.${dr_sec}" 2>/dev/null || true
            dns_rule_found=1
        done
        if [ "$dns_rule_found" = "1" ]; then
            uci commit singbox
            ok "Removed retired dns_rule sections (DNS for specific domains was removed)"
        fi
        # 0.11.0: drop main.sub_dedicated entries ("<subscription>|<tag>") of subscriptions that no longer
        # exist; only a whole entry is matched (tags may contain spaces)
        if [ -n "$(uci -q get singbox.main.sub_dedicated 2>/dev/null)" ]; then
            ded_before="$(uci -q get singbox.main.sub_dedicated 2>/dev/null)"
            for ded_entry in $ded_before; do
                case "$ded_entry" in *\|*) ;; *) continue ;; esac
                ded_sub="${ded_entry%%|*}"
                if [ "$(uci -q get singbox.${ded_sub} 2>/dev/null)" != "subscription" ]; then
                    uci -q del_list singbox.main.sub_dedicated="${ded_entry}" 2>/dev/null || true
                fi
            done
            if [ "$(uci -q get singbox.main.sub_dedicated 2>/dev/null)" != "$ded_before" ]; then
                uci commit singbox
                ok "Removed obsolete singbox.main.sub_dedicated entries"
            fi
        fi
    fi
    # the core variant chosen in step 2 (read by singbox-core-update and the panel)
    if [ "$DRY_RUN" != "1" ]; then
        uci set singbox.main.core_variant="${CORE_VARIANT}"
        uci commit singbox
    else
        echo "        ~ uci set singbox.main.core_variant=${CORE_VARIANT}"
    fi
    ok "Core variant: ${CORE_VARIANT}"
else
    echo "        ~ Skipping UCI setup (command 'uci' not found — pure Docker context?)"
fi

# ── 7. Configure uhttpd on dedicated port ────────────────────────────────────
log "[7/8] Configuring UI on port ${UI_PORT}..."
if command -v uci >/dev/null 2>&1; then
    if ! uci -q get uhttpd.singbox >/dev/null 2>&1; then
        run "uci set uhttpd.singbox=uhttpd"
        run "uci set uhttpd.singbox.listen_http='0.0.0.0:${UI_PORT}'"
        run "uci set uhttpd.singbox.home='${WWW_DIR}'"
        run "uci set uhttpd.singbox.index_page='singbox.html'"
        run "uci set uhttpd.singbox.rfc1918_filter='1'"
        run "uci set uhttpd.singbox.ubus_prefix='/ubus'"
        run "uci commit uhttpd"
        ok "UI on port ${UI_PORT} (LAN only)"
    else
        # Upgrade: make sure ubus_prefix is set
        run "uci set uhttpd.singbox.ubus_prefix='/ubus'"
        run "uci commit uhttpd"
        ok "uhttpd instance updated"
    fi
else
    echo "        ~ Skipping uhttpd config (command 'uci' not found)"
fi

# ── 8. Blocklists, services, cron ─────────────────────────────────────────────
log "[8/8] Final setup..."

if [ "$DRY_RUN" != "1" ]; then
    "${SING_BOX_DIR}/update-rules.sh" && ok "Blocklists downloaded" \
        || echo "        WARNING: blocklist download failed — run update-rules.sh manually later"
else
    echo "        ~ ${SING_BOX_DIR}/update-rules.sh"
fi

if [ -x "/etc/init.d/sing-box" ] && [ -x "/etc/init.d/rpcd" ]; then
    run "/etc/init.d/sing-box enable"
    run "/etc/init.d/rpcd restart"
    run "/etc/init.d/uhttpd restart"
else
    echo "        ~ Skipping service management (not a fully booted OpenWrt system)"
fi

# Cron lines come from the UCI settings (uninstall removes the lines, not the settings): rule databases
# (cron_schedule, default weekly) and subscriptions (sub_cron, saved by the panel; none = no auto-update)
cron_ok() { printf '%s' "$1" | grep -qE '^[0-9*/,-]+( [0-9*/,-]+){4}$'; }
if command -v crontab >/dev/null 2>&1; then
    RULES_CRON="0 4 * * 1"
    if command -v uci >/dev/null 2>&1; then
        _c=$(uci -q get singbox.main.cron_schedule 2>/dev/null || true)
        cron_ok "$_c" && RULES_CRON="$_c"
    fi
    if ! crontab -l 2>/dev/null | grep -qF "update-rules.sh"; then
        run "(crontab -l 2>/dev/null; echo '${RULES_CRON} ${SING_BOX_DIR}/update-rules.sh >/dev/null 2>&1') | crontab -"
        ok "Rule databases update scheduled (${RULES_CRON})"
    fi
    SUB_CRON=""
    command -v uci >/dev/null 2>&1 && SUB_CRON=$(uci -q get singbox.main.sub_cron 2>/dev/null || true)
    if cron_ok "$SUB_CRON" && ! crontab -l 2>/dev/null | grep -qF "singbox-sub-updater"; then
        run "(crontab -l 2>/dev/null; echo '${SUB_CRON} /usr/sbin/singbox-sub-updater >/dev/null 2>&1') | crontab -"
        ok "Subscription auto-update restored (${SUB_CRON})"
    fi
    run "/etc/init.d/cron restart 2>/dev/null || true"
else
    echo "        ~ Skipping crontab setup (command 'crontab' not found)"
fi

# Subscription auto-update: the updater now reloads sing-box itself (only when nodes changed),
# so drop the old "; [ ... ] && /etc/init.d/sing-box reload" tail from an existing crontab line
if [ -f /etc/crontabs/root ] && grep -q 'singbox-sub-updater.*reload' /etc/crontabs/root 2>/dev/null; then
    run "sed -i '/singbox-sub-updater/s#\\(singbox-sub-updater >/dev/null 2>&1\\);.*#\\1#' /etc/crontabs/root"
    run "/etc/init.d/cron restart 2>/dev/null || true"
    ok "Subscription auto-update crontab line migrated"
fi

# Subscriptions are refreshed right away (the cache lives in RAM and the install wiped it); the core is started
# again when it was switched on (main.enabled=1): the init script then syncs the subscriptions itself
if [ "$DRY_RUN" != "1" ] && command -v uci >/dev/null 2>&1 && [ -x /etc/init.d/sing-box ]; then
    if [ "$(uci -q get singbox.main.enabled 2>/dev/null)" = "1" ]; then
        log "       Starting sing-box..."
        /etc/init.d/sing-box restart >/dev/null 2>&1 || true
        sleep 2
        if pidof sing-box >/dev/null 2>&1; then ok "sing-box started"; else echo "        ~ sing-box is not running: no enabled nodes yet (add one in the panel)"; fi
    elif uci -q show singbox 2>/dev/null | grep -q '=subscription$'; then
        log "       Updating subscriptions..."
        /usr/sbin/singbox-sub-updater --no-reload >/dev/null 2>&1 || true
        ok "Subscriptions updated"
    fi
fi

# ── Done ──────────────────────────────────────────────────────────────────────
LAN_IP="127.0.0.1"
if command -v uci >/dev/null 2>&1; then
    LAN_IP=$(uci -q get network.lan.ipaddr 2>/dev/null | cut -d/ -f1 || echo "192.168.1.1")
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "$DRY_RUN" = "1" ]; then
echo "  Dry-run complete — no changes were made"
else
echo "  singA installed successfully"
echo "  → http://${LAN_IP}:${UI_PORT}/singbox.html"
echo ""
echo "  Useful commands:"
echo "  Integration tests (only right after a clean install):  sh /usr/sbin/singbox-integrity-test"
echo "  Check compiled JSON for every route_mode: sh /usr/sbin/singbox-compiler-test"
echo "  Update rule databases manually: sh /etc/sing-box/update-rules.sh"
echo "  Uninstall (--purge to also remove the UCI config and project directories):   sh /usr/sbin/singbox-uninstall"
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
