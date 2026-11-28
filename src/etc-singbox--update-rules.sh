#!/bin/sh
# /etc/sing-box/update-rules.sh
# Updates the routing rule databases.
# Behavior is driven by singbox.main.route_mode:
#   Mode 2 → geosite-ru.srs + geoip-ru.srs (runetfreedom), remove mode-3 files
#   Mode 3 → ru-blocked.srs + geoip-ru-blocked.srs (runetfreedom), remove mode-2 files
#   Mode 1 → no SRS needed, remove all
#
# IMPORTANT: every download goes through a temp file + a validity check
# (magic bytes, see check_srs_valid/check_zip_valid below), and only then an
# atomic mv over the live path. If a download fails validation, the working
# file is left untouched (compiler.lua keeps using the old but valid
# database instead of getting a corrupt rule_set and crashing sing-box).

# --no-reload: fetch/validate rule databases as usual but skip the final
# "reload sing-box if running" step. Used by compiler-test.sh, which calls
# this script per route_mode purely to get fresh SRS files for `sing-box
# check` — it must NOT push its temporary dummy-node/route_mode UCI state
# into the actually-running service via a real reload.
#
# Output: one "[rules] ..." line per step, the same style for every mode (no URLs: they are above).
NO_RELOAD=0
[ "$1" = "--no-reload" ] && NO_RELOAD=1

say() { echo "[rules] $*"; }

SING_BOX_DIR="/etc/sing-box"
# Mode 3 files (runetfreedom)
MODE3_FILES="ru-blocked.srs geoip-ru-blocked.srs"
MODE3_ZIP_URL="https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/sing-box.zip"
# Mode 2 files: two base datasets of the "RU zone" (both from runetfreedom, per-file URLs on the
# "release" branch: the same files that are inside sing-box.zip, without downloading ~30 MB for them).
#   geosite-ru.srs  <- geosite-category-ru.srs  (domains)
#   geoip-ru.srs    <- geoip-ru.srs             (addresses; catches RU hosts whose domain is in no list)
# There is no fallback source: a file that cannot be fetched or fails the check is left as it was.
MODE2_GEOSITE_FILE="geosite-ru.srs"
MODE2_GEOSITE_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/sing-box/rule-set-geosite/geosite-category-ru.srs"
MODE2_GEOIP_FILE="geoip-ru.srs"
MODE2_GEOIP_URL="https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/sing-box/rule-set-geoip/geoip-ru.srs"
MODE2_FILES="$MODE2_GEOSITE_FILE $MODE2_GEOIP_FILE"

TMP_ZIP="/tmp/sb-rules.$$.zip"
TMP_DIR="/tmp/sb-rules.$$"
TMP_SRS="/tmp/sb-rules.$$.srs"
# Panel (the refresh button next to the database date): a pid lock while this runs and a
# state file (ok / error) written on exit, whatever the exit path was. rpcd writes
# "state=running" before it starts the script.
RULES_LOCK="/var/run/singbox-rules.lock"
RULES_STATE="/var/run/singbox-rules.state"
echo "$$" > "$RULES_LOCK" 2>/dev/null
cleanup() {
    rc=$?
    rm -rf "$TMP_ZIP" "$TMP_DIR" "$TMP_SRS"
    rm -f "$RULES_LOCK"
    if [ "$rc" = "0" ]; then st=ok; else st=error; fi
    printf 'state=%s\nts=%s\n' "$st" "$(date +%s)" > "$RULES_STATE" 2>/dev/null
}
trap cleanup EXIT

mkdir -p "$SING_BOX_DIR"
ROUTE_MODE=$(uci -q get singbox.main.route_mode 2>/dev/null || echo "2")
say "route_mode ${ROUTE_MODE}"

# Validate an .srs file by its magic bytes ("SRS" at the start), not by size.
# Legitimate geosite categories can be just a few KB (e.g. category-ru.srs
# ~7.5KB), so a size threshold would either let garbage through or wrongly
# reject small-but-valid databases.
# IMPORTANT: uses `head -c`, not `od` — BusyBox od on the router formats
# output differently (`-An -c -N3` doesn't behave like GNU coreutils), so a
# magic-byte comparison against it would always fail, even on a valid file.
check_srs_valid() {
    f="$1"
    [ -s "$f" ] || return 1
    magic=$(head -c 3 "$f" 2>/dev/null)
    [ "$magic" = "SRS" ] || return 1
    return 0
}

# Validate a .zip file by its magic bytes ("PK").
check_zip_valid() {
    f="$1"
    [ -s "$f" ] || return 1
    magic=$(head -c 2 "$f" 2>/dev/null)
    [ "$magic" = "PK" ] || return 1
    return 0
}

# Download $1 into $2 (at most $3 seconds): first directly (source ports 57321-57325 bypass
# tproxy), then through the current proxy node (57330-57334).
# raw.githubusercontent.com / github.com can themselves be flaky in RU directly (unrelated to
# node health), hence the retry over the node.
download() {
    curl -fsL --local-port 57321-57325 --connect-timeout 15 --max-time "$3" "$1" -o "$2" && return 0
    say "direct download failed, retrying through the proxy node"
    curl -fsL --local-port 57330-57334 --connect-timeout 15 --max-time "$3" "$1" -o "$2"
}

fetch_srs() { download "$1" "$TMP_SRS" 60; }

# ── Mode 2: everything via proxy except RU (default) ─────────────────────────
if [ "$ROUTE_MODE" = "2" ]; then
    # Remove mode-3 files if they're still around
    for f in $MODE3_FILES; do
        [ -f "${SING_BOX_DIR}/${f}" ] && rm -f "${SING_BOX_DIR}/${f}" && say "removed ${f}"
    done

    # Each file is fetched and checked on its own; one failing does not stop the other, and the
    # exit code is non-zero if either failed (the panel shows "error", the old file stays in use).
    MODE2_FAIL=0
    fetch_mode2_file() {   # $1 = file name, $2 = url
        if fetch_srs "$2" && check_srs_valid "$TMP_SRS"; then
            sz=$(wc -c < "$TMP_SRS")
            mv "$TMP_SRS" "${SING_BOX_DIR}/${1}"
            say "${1}: OK (${sz} bytes)"
        else
            say "${1}: FAILED, the previous file is kept"
            rm -f "$TMP_SRS"
            MODE2_FAIL=1
        fi
    }
    fetch_mode2_file "$MODE2_GEOSITE_FILE" "$MODE2_GEOSITE_URL"
    fetch_mode2_file "$MODE2_GEOIP_FILE"   "$MODE2_GEOIP_URL"
    [ "$MODE2_FAIL" = "0" ] || exit 1

# ── Mode 3: ru-blocked (bypass RKN blocking) ──────────────────────────────────
elif [ "$ROUTE_MODE" = "3" ]; then
    # Remove the mode-2 files if they're still around
    for f in $MODE2_FILES; do
        [ -f "${SING_BOX_DIR}/${f}" ] && rm -f "${SING_BOX_DIR}/${f}" && say "removed ${f}"
    done

    if ! download "$MODE3_ZIP_URL" "$TMP_ZIP" 180; then
        say "sing-box.zip: FAILED to download, the previous files are kept"
        exit 1
    fi
    if ! check_zip_valid "$TMP_ZIP"; then
        say "sing-box.zip: FAILED (not a zip file), the previous files are kept"
        exit 1
    fi

    mkdir -p "$TMP_DIR"
    if ! unzip -o -q "$TMP_ZIP" \
        "rule-set-geosite/geosite-ru-blocked.srs" \
        "rule-set-geoip/geoip-ru-blocked.srs" \
        -d "$TMP_DIR"; then
        say "sing-box.zip: FAILED to unpack, the previous files are kept"
        exit 1
    fi

    NEW_GEOSITE="$TMP_DIR/rule-set-geosite/geosite-ru-blocked.srs"
    NEW_GEOIP="$TMP_DIR/rule-set-geoip/geoip-ru-blocked.srs"

    if check_srs_valid "$NEW_GEOSITE" && check_srs_valid "$NEW_GEOIP"; then
        mv "$NEW_GEOSITE" "${SING_BOX_DIR}/ru-blocked.srs"
        mv "$NEW_GEOIP"   "${SING_BOX_DIR}/geoip-ru-blocked.srs"
        for f in $MODE3_FILES; do
            say "${f}: OK ($(wc -c < "${SING_BOX_DIR}/${f}") bytes)"
        done
    else
        say "sing-box.zip: FAILED (the files inside are not valid), the previous files are kept"
        exit 1
    fi

# ── Mode 1 (and any other value): no SRS needed ───────────────────────────────
else
    say "no rule databases needed in this mode"
    for f in $MODE3_FILES $MODE2_FILES; do
        [ -f "${SING_BOX_DIR}/${f}" ] && rm -f "${SING_BOX_DIR}/${f}" && say "removed ${f}"
    done
fi

# ── Reload sing-box if it's running ───────────────────────────────────────────
if [ "$NO_RELOAD" != "1" ] && pidof sing-box > /dev/null 2>&1; then
    say "reloading sing-box"
    /etc/init.d/sing-box reload
fi
say "done"