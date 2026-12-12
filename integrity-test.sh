#!/bin/sh
# singA — Integration Test Suite (filesystem, UCI, RPCD, network, web UI)
# Run on router after install.sh: sh integrity-test.sh
# Usage: sh integrity-test.sh [--verbose]

VERBOSE=0
[ "$1" = "--verbose" ] && VERBOSE=1

PASS=0
FAIL=0
SKIP=0

# ── Helpers ───────────────────────────────────────────────────────────────────
grn() { printf '\033[32m%s\033[0m\n' "$*"; }
red() { printf '\033[31m%s\033[0m\n' "$*"; }
ylw() { printf '\033[33m%s\033[0m\n' "$*"; }

ok()   { PASS=$((PASS+1)); grn "  ✓ $1"; }
fail() { FAIL=$((FAIL+1)); red "  ✗ $1"; [ "$VERBOSE" = "1" ] && echo "    got: $2"; }
skip() { SKIP=$((SKIP+1)); ylw "  ~ $1 (skipped)"; }

ubus_call() {
    ubus call singbox "$1" "$2" 2>/dev/null
}

section() {
    echo ""
    echo "── $* ──────────────────────────────────────"
}

# ── 1. Filesystem ─────────────────────────────────────────────────────────────
section "Filesystem"

for f in \
    /usr/bin/sing-box \
    /usr/sbin/singbox-compiler \
    /usr/sbin/singbox-sub-updater \
    /usr/sbin/singbox-watchdog \
    /usr/sbin/singbox-core-update \
    /usr/sbin/singbox-node-probe \
    /usr/sbin/singbox-logtail \
    /usr/lib/singbox/validate.lua \
    /usr/lib/singbox/common.lua \
    /usr/libexec/rpcd/singbox \
    /etc/init.d/sing-box \
    /etc/sing-box/update-rules.sh \
    /www/singbox/singbox.html \
    /www/singbox/logo.gif \
    /usr/share/rpcd/acl.d/singbox.json \
    /etc/config/singbox
do
    if [ -f "$f" ]; then
        ok "$f exists"
    else
        fail "$f missing"
    fi
done

for f in \
    /usr/bin/sing-box \
    /usr/sbin/singbox-compiler \
    /usr/sbin/singbox-sub-updater \
    /usr/sbin/singbox-watchdog \
    /usr/sbin/singbox-core-update \
    /usr/sbin/singbox-node-probe \
    /etc/init.d/sing-box \
    /etc/sing-box/update-rules.sh \
    /usr/libexec/rpcd/singbox
do
    if [ -x "$f" ]; then
        ok "$f is executable"
    else
        fail "$f not executable"
    fi
done

# ── 2. Binaries ───────────────────────────────────────────────────────────────
section "Binaries"

if /usr/bin/sing-box version >/dev/null 2>&1; then
    VER=$(/usr/bin/sing-box version 2>/dev/null | head -1)
    ok "sing-box runs: $VER"
else
    fail "sing-box failed to execute"
fi

for f in /usr/sbin/singbox-compiler /usr/libexec/rpcd/singbox /usr/sbin/singbox-watchdog \
         /usr/sbin/singbox-node-probe /usr/sbin/singbox-logtail \
         /usr/lib/singbox/validate.lua /usr/lib/singbox/common.lua
do
    if luac -p "$f" >/dev/null 2>&1; then
        ok "$f: valid Lua syntax"
    else
        fail "$f: Lua syntax error"
    fi
done

if sh -n /usr/sbin/singbox-core-update >/dev/null 2>&1; then
    ok "singbox-core-update: valid shell syntax"
else
    fail "singbox-core-update: shell syntax error"
fi

# every rpcd method the panel calls must be allowed by the ACL, or it fails with a bare "permission denied"
for m in get_node_health get_stats update_rules core_update_status core_update_check core_update_start node_probe_start node_probe_status toggle_sub_dedicated toggle_all_sub_nodes import_hosts; do
    if grep -q "\"$m\"" /usr/share/rpcd/acl.d/singbox.json 2>/dev/null; then
        ok "ACL allows $m"
    else
        fail "ACL does not list $m (the panel would get permission denied)"
    fi
done

if sh -n /usr/sbin/singbox-sub-updater >/dev/null 2>&1; then
    ok "singbox-sub-updater: valid shell syntax"
else
    fail "singbox-sub-updater: shell syntax error"
fi

if sh -n /etc/init.d/sing-box >/dev/null 2>&1; then
    ok "init.d/sing-box: valid shell syntax"
else
    fail "init.d/sing-box: shell syntax error"
fi

# ── 3. UCI config ─────────────────────────────────────────────────────────────
section "UCI config"

for key in enabled route_mode custom_dns local_dns cron_schedule; do
    VAL=$(uci -q get singbox.main.$key)
    if [ -n "$VAL" ]; then
        ok "singbox.main.$key = $VAL"
    else
        fail "singbox.main.$key missing"
    fi
done

# ── 4. RPCD / UBUS ────────────────────────────────────────────────────────────
section "RPCD / UBUS"

if pgrep rpcd >/dev/null 2>&1; then
    ok "rpcd is running"
else
    fail "rpcd is not running"
fi

# Check singbox object is visible on ubus
if ubus list singbox >/dev/null 2>&1; then
    ok "singbox object registered on ubus"
else
    fail "singbox object NOT found on ubus (rpcd not loaded?)"
fi

# status method
RES=$(ubus_call "status" "{}")
if echo "$RES" | grep -q "running"; then
    ok "status method responds correctly"
else
    fail "status method" "$RES"
fi

# get_config returns main section
RES=$(ubus_call "get_config" "{}")
if echo "$RES" | grep -q "route_mode"; then
    ok "get_config returns main config"
else
    fail "get_config missing main section" "$RES"
fi

# get_config returns custom_rules key
if echo "$RES" | grep -q "custom_rules"; then
    ok "get_config returns custom_rules"
else
    fail "get_config missing custom_rules" "$RES"
fi

# add_node rejects empty input
RES=$(ubus_call "add_node" '{"node":{}}')
if echo "$RES" | grep -q "error"; then
    ok "add_node validates empty node"
else
    fail "add_node accepted invalid node" "$RES"
fi

# subscriptions, settings and node fields are validated before anything is written
RES=$(ubus_call "add_subscription" '{"label":"x","url":"ftp://example.com/sub"}')
if echo "$RES" | grep -q "error"; then
    ok "add_subscription rejects a non-http(s) URL"
else
    fail "add_subscription accepted ftp:// URL" "$RES"
fi
RES=$(ubus_call "set_settings" '{"settings":{"route_mode":"9"}}')
if echo "$RES" | grep -q "error"; then
    ok "set_settings rejects an unknown route_mode"
else
    fail "set_settings accepted route_mode=9" "$RES"
fi
RES=$(ubus_call "add_node" '{"node":{"tag":"t","type":"vless","server":"1.2.3.4","server_port":"443","uuid":"bad uuid"}}')
if echo "$RES" | grep -q "error"; then
    ok "add_node rejects a malformed VLESS id"
else
    fail "add_node accepted a VLESS id with a space" "$RES"
fi
RES=$(ubus_call "add_node" '{"node":{"tag":"t","type":"naive","server":"1.2.3.4","server_port":"443","password":"p","extra_headers":"bad%zz"}}')
if echo "$RES" | grep -q "error"; then
    ok "add_node rejects malformed NaiveProxy extra_headers"
else
    fail "add_node accepted NaiveProxy extra_headers with a broken percent sequence" "$RES"
fi
RES=$(ubus_call "add_node" '{"node":{"tag":"t","type":"naive","server":"1.2.3.4","server_port":"443","quic":"2"}}')
if echo "$RES" | grep -q "error"; then
    ok "add_node rejects NaiveProxy quic outside 0/1"
else
    fail "add_node accepted NaiveProxy quic=2" "$RES"
fi
# the core variant is reported for the panel's core widget
RES=$(ubus_call "status" '{}')
if echo "$RES" | grep -q '"core_variant": *"\(lean\|full\)"'; then
    ok "status reports core_variant"
else
    fail "status has no core_variant" "$RES"
fi

# add_rule rejects missing outbound
RES=$(ubus_call "add_rule" '{"rule":{"domain":"test.com"}}')
if echo "$RES" | grep -q "error"; then
    ok "add_rule validates missing outbound"
else
    fail "add_rule accepted rule without outbound" "$RES"
fi

# add_rule: source syntax is validated (port range, IPv6 port without brackets), protocol is bittorrent only
RES=$(ubus_call "add_rule" '{"rule":{"source":"1.1.1.1:70000","outbound":"direct"}}')
if echo "$RES" | grep -q "error"; then
    ok "add_rule rejects a source port out of range"
else
    fail "add_rule accepted source port 70000" "$RES"
fi
RES=$(ubus_call "add_rule" '{"rule":{"source":"fd00::1:80-90","outbound":"direct"}}')
if echo "$RES" | grep -q "error"; then
    ok "add_rule rejects an IPv6 source with a port and no brackets"
else
    fail "add_rule accepted fd00::1:80-90" "$RES"
fi
RES=$(ubus_call "add_rule" '{"rule":{"protocol":"http","outbound":"direct"}}')
if echo "$RES" | grep -q "error"; then
    ok "add_rule rejects an unknown protocol"
else
    fail "add_rule accepted protocol http" "$RES"
fi

# import_hosts rejects an empty file
RES=$(ubus_call "import_hosts" '{"text":""}')
if echo "$RES" | grep -q "error"; then
    ok "import_hosts rejects an empty file"
else
    fail "import_hosts accepted an empty file" "$RES"
fi

# add_rule rejects invalid outbound value
RES=$(ubus_call "add_rule" '{"rule":{"domain":"test.com","outbound":"garbage"}}')
if echo "$RES" | grep -q "error"; then
    ok "add_rule validates outbound value"
else
    fail "add_rule accepted invalid outbound" "$RES"
fi

# dedicated nodes (0.11.0): the flag of a subscription node needs an existing subscription
RES=$(ubus_call "toggle_sub_dedicated" '{"subscription":"__no_such_sub__","tag":"x","dedicated":"1"}')
if echo "$RES" | grep -q "error"; then
    ok "toggle_sub_dedicated rejects an unknown subscription"
else
    fail "toggle_sub_dedicated accepted an unknown subscription" "$RES"
fi

# a rule may point at "dedicated": a rule with an invalid domain is refused for the DOMAIN, not for
# the outbound (and nothing is written, so the test leaves no rule behind)
RES=$(ubus_call "add_rule" '{"rule":{"domain":"bad domain!!","outbound":"dedicated"}}')
if echo "$RES" | grep -q "outbound must be"; then
    fail "add_rule rejects outbound=dedicated" "$RES"
else
    ok "add_rule accepts outbound=dedicated (the value passes the outbound check)"
fi

# ── 5. Compiler ───────────────────────────────────────────────────────────────
section "Compiler"

# Compiler should exit 0 when disabled (enabled=0)
CURRENT=$(uci -q get singbox.main.enabled)
uci set singbox.main.enabled=0 2>/dev/null
if /usr/sbin/singbox-compiler >/dev/null 2>&1; then
    ok "Compiler exits cleanly when disabled"
else
    fail "Compiler did not exit cleanly when disabled"
fi
# Restore
uci set singbox.main.enabled="$CURRENT" 2>/dev/null

# Compiler should fail gracefully with no nodes
uci set singbox.main.enabled=1 2>/dev/null
if ! /usr/sbin/singbox-compiler >/dev/null 2>&1; then
    ok "Compiler fails gracefully with no nodes"
else
    fail "Compiler succeeded with no nodes (should require at least one)"
fi
uci set singbox.main.enabled="$CURRENT" 2>/dev/null

# ── 6. Network / nftables ─────────────────────────────────────────────────────
section "Network"

if lsmod 2>/dev/null | grep -q nft_tproxy; then
    ok "kmod-nft-tproxy loaded"
else
    fail "kmod-nft-tproxy NOT loaded"
fi

if lsmod 2>/dev/null | grep -q nft_socket; then
    ok "kmod-nft-socket loaded"
else
    fail "kmod-nft-socket NOT loaded"
fi

# sing-box not running yet — nftables table should not exist
if ! nft list table inet singbox >/dev/null 2>&1; then
    ok "nftables table absent (sing-box not started — expected)"
else
    ylw "  ~ nftables table inet singbox exists (sing-box may already be running)"
fi

LAN_IP=$(uci -q get network.lan.ipaddr 2>/dev/null || echo "")
if [ -n "$LAN_IP" ]; then
    ok "LAN IP: $LAN_IP"
else
    fail "Cannot determine LAN IP"
fi

# ── 7. Web UI ─────────────────────────────────────────────────────────────────
section "Web UI"

UI_PORT=$(uci -q get uhttpd.singbox.listen_http 2>/dev/null | sed 's/.*://')
if [ -n "$UI_PORT" ]; then
    ok "uhttpd singbox instance configured on port $UI_PORT"
else
    fail "uhttpd singbox instance not found"
fi

if curl -s --max-time 3 "http://127.0.0.1:${UI_PORT:-1104}/" | grep -q "singbox\|Sing-Box"; then
    ok "UI responds on port ${UI_PORT:-1104}"
else
    fail "UI not responding on port ${UI_PORT:-1104}"
fi

# ── 8. Blocklists ─────────────────────────────────────────────────────────────
section "Blocklists"

ROUTE_MODE=$(uci -q get singbox.main.route_mode 2>/dev/null || echo "2")
if [ "$ROUTE_MODE" = "3" ]; then
    for f in ru-blocked.srs geoip-ru-blocked.srs; do
        if [ -f "/etc/sing-box/$f" ] && [ -s "/etc/sing-box/$f" ]; then
            SIZE=$(wc -c < "/etc/sing-box/$f")
            ok "$f present (${SIZE} bytes)"
        else
            fail "$f missing or empty — run update-rules.sh"
        fi
    done
    for f in geosite-ru.srs geoip-ru.srs; do
        if [ -f "/etc/sing-box/$f" ]; then
            fail "$f present alongside mode-3 files (should be removed)"
        else
            ok "$f absent (correct for route_mode=3)"
        fi
    done
elif [ "$ROUTE_MODE" = "2" ]; then
    if [ -f "/etc/sing-box/geosite-ru.srs" ] && [ -s "/etc/sing-box/geosite-ru.srs" ]; then
        SIZE=$(wc -c < "/etc/sing-box/geosite-ru.srs")
        ok "geosite-ru.srs present (${SIZE} bytes)"
    else
        fail "geosite-ru.srs missing or empty — run update-rules.sh"
    fi
    if [ -f "/etc/sing-box/geoip-ru.srs" ] && [ -s "/etc/sing-box/geoip-ru.srs" ]; then
        SIZE=$(wc -c < "/etc/sing-box/geoip-ru.srs")
        ok "geoip-ru.srs present (${SIZE} bytes)"
    else
        fail "geoip-ru.srs missing or empty — run update-rules.sh"
    fi
    for f in ru-blocked.srs geoip-ru-blocked.srs; do
        if [ -f "/etc/sing-box/$f" ]; then
            fail "$f present alongside mode-2 file (should be removed)"
        else
            ok "$f absent (correct for route_mode=2)"
        fi
    done
else
    skip "route_mode=$ROUTE_MODE — no SRS files expected"
fi

if crontab -l 2>/dev/null | grep -q "update-rules.sh"; then
    ok "Cron job for blocklist updates present"
else
    fail "Cron job missing"
fi

ylw "  ~ Run 'sh /usr/sbin/singbox-compiler-test' separately to validate compiler output for all 3 route modes"

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
TOTAL=$((PASS + FAIL + SKIP))
grn "  Passed: $PASS / $TOTAL"
[ "$FAIL" -gt 0 ] && red "  Failed: $FAIL / $TOTAL"
[ "$SKIP" -gt 0 ] && ylw "  Skipped: $SKIP / $TOTAL"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

[ "$FAIL" -eq 0 ] && exit 0 || exit 1