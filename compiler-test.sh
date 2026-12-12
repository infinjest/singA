#!/bin/sh
# singA — Compiled JSON Validity Test
# Runs the compiler for every route_mode (1, 2, 3) and validates the compiled
# sing-box JSON via `sing-box check`.
# Doesn't touch the user's existing nodes — adds three temporary dummy nodes
# (VLESS, MASQUE and NaiveProxy → sb.outbounds, AmneziaWG 2.0 and 3.1 → sb.endpoints,
# different compiler branches), removes them afterwards, and restores route_mode and the SRS
# files once the test is done.
#
# Usage: sh compiler-test.sh [--verbose]

VERBOSE=0
[ "$1" = "--verbose" ] && VERBOSE=1

PASS=0
FAIL=0

grn() { printf '\033[32m%s\033[0m\n' "$*"; }
red() { printf '\033[31m%s\033[0m\n' "$*"; }
ylw() { printf '\033[33m%s\033[0m\n' "$*"; }

ok()   { PASS=$((PASS+1)); grn "  ✓ $1"; }
fail() { FAIL=$((FAIL+1)); red "  ✗ $1"; [ "$VERBOSE" = "1" ] && echo "    $2"; }

COMPILER="/usr/sbin/singbox-compiler"
COMPILED_JSON="/var/run/sing-box_running.json"
TEST_SECTION_VLESS="__json_valid_test_vless"
TEST_SECTION_AWG="__json_valid_test_awg"
TEST_SECTION_AWG3="__json_valid_test_awg3"
TEST_SECTION_MASQUE="__json_valid_test_masque"
TEST_SECTION_NAIVE="__json_valid_test_naive"
TEST_SECTION_RULE="__json_valid_test_rule"
TEST_SECTION_BT="__json_valid_test_bt"
TEST_SECTION_DEDRULE="__json_valid_test_dedrule"
DED_BACKUP="/tmp/singbox_ded_test_backup.$$"

# ── Save current state ────────────────────────────────────────────────────────
ORIG_ROUTE_MODE=$(uci -q get singbox.main.route_mode 2>/dev/null || echo "2")
ORIG_ENABLED=$(uci -q get singbox.main.enabled 2>/dev/null || echo "0")
# options the optional-features check below overwrites ("-" = was unset)
for opt in custom_dns local_dns node_mode watchdog; do
    eval "ORIG_$opt=\$(uci -q get singbox.main.$opt 2>/dev/null || echo -)"
done

cleanup() {
    uci -q delete singbox.${TEST_SECTION_VLESS} 2>/dev/null
    uci -q delete singbox.${TEST_SECTION_AWG} 2>/dev/null
    uci -q delete singbox.${TEST_SECTION_AWG3} 2>/dev/null
    uci -q delete singbox.${TEST_SECTION_MASQUE} 2>/dev/null
    uci -q delete singbox.${TEST_SECTION_NAIVE} 2>/dev/null
    uci -q delete singbox.${TEST_SECTION_RULE} 2>/dev/null
    uci -q delete singbox.${TEST_SECTION_BT} 2>/dev/null
    uci -q delete singbox.main.log_level 2>/dev/null
    uci -q delete singbox.${TEST_SECTION_DEDRULE} 2>/dev/null
    # the "all nodes dedicated" scenario rewrites the node flags: put the saved config back
    if [ -s "$DED_BACKUP" ]; then
        uci import singbox < "$DED_BACKUP" 2>/dev/null
        uci commit singbox 2>/dev/null
        rm -f "$DED_BACKUP"
    fi
    for opt in custom_dns local_dns node_mode watchdog; do
        eval "val=\$ORIG_$opt"
        if [ "$val" = "-" ]; then uci -q delete singbox.main.$opt; else uci set singbox.main.$opt="$val"; fi
    done
    uci set singbox.main.route_mode="$ORIG_ROUTE_MODE" 2>/dev/null
    uci set singbox.main.enabled="$ORIG_ENABLED" 2>/dev/null
    uci commit singbox 2>/dev/null
    echo ""
    ylw "Restoring original route_mode=${ORIG_ROUTE_MODE}, updating SRS files..."
    /etc/sing-box/update-rules.sh
    ylw "Done, state restored."
}
trap cleanup EXIT

if [ ! -x "$COMPILER" ]; then
    red "Compiler not found at $COMPILER — install singA first"
    exit 1
fi
if ! command -v sing-box >/dev/null 2>&1 && [ ! -x /usr/bin/sing-box ]; then
    red "sing-box binary not found — cannot validate"
    exit 1
fi
SING_BOX_BIN="/usr/bin/sing-box"
command -v sing-box >/dev/null 2>&1 && SING_BOX_BIN="sing-box"

# ── Temporary test nodes: VLESS (outbounds) + AmneziaWG (endpoints) ──────────
# Dummy data is only used to pass the structural `sing-box check` — the test
# never establishes a real connection.
uci set singbox.${TEST_SECTION_VLESS}=node
uci set singbox.${TEST_SECTION_VLESS}.type="vless"
uci set singbox.${TEST_SECTION_VLESS}.tag="json-valid-test-vless"
uci set singbox.${TEST_SECTION_VLESS}.server="127.0.0.1"
uci set singbox.${TEST_SECTION_VLESS}.server_port="443"
uci set singbox.${TEST_SECTION_VLESS}.uuid="00000000-0000-0000-0000-000000000000"
uci set singbox.${TEST_SECTION_VLESS}.security="none"
uci set singbox.${TEST_SECTION_VLESS}.enabled="1"

uci set singbox.${TEST_SECTION_AWG}=node
uci set singbox.${TEST_SECTION_AWG}.type="amneziawg"
uci set singbox.${TEST_SECTION_AWG}.tag="json-valid-test-awg"
uci set singbox.${TEST_SECTION_AWG}.server="127.0.0.1"
uci set singbox.${TEST_SECTION_AWG}.server_port="51820"
uci set singbox.${TEST_SECTION_AWG}.private_key="47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="
uci set singbox.${TEST_SECTION_AWG}.peer_public_key="47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="
uci set singbox.${TEST_SECTION_AWG}.local_address="10.0.0.2/32"
uci set singbox.${TEST_SECTION_AWG}.enabled="1"

# AmneziaWG 3.1: every 3.x field set. On a core older than sing-box-lx 1.14.0-lx.32
# the compiler drops them (so the check still passes); on a newer core this is the
# real test that `sing-box check` accepts the fields exactly as the compiler writes them.
uci set singbox.${TEST_SECTION_AWG3}=node
uci set singbox.${TEST_SECTION_AWG3}.type="amneziawg"
uci set singbox.${TEST_SECTION_AWG3}.tag="json-valid-test-awg3"
uci set singbox.${TEST_SECTION_AWG3}.server="127.0.0.1"
uci set singbox.${TEST_SECTION_AWG3}.server_port="51821"
uci set singbox.${TEST_SECTION_AWG3}.private_key="47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="
uci set singbox.${TEST_SECTION_AWG3}.peer_public_key="47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="
uci set singbox.${TEST_SECTION_AWG3}.pre_shared_key="47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="
uci set singbox.${TEST_SECTION_AWG3}.local_address="10.0.0.3/32"
uci set singbox.${TEST_SECTION_AWG3}.mtu="1376"
for kv in jc=4 jmin=10 jmax=50 s1=55 s2=42 s3=40 s4=12 h1=1 h2=2 h3=3 h4=4 \
    header_protection_key=47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU= \
    content_padding_addition=10-100 rekey_after_time=100-120 rekey_timeout=3-7 \
    reject_after_time=150-180 keepalive_timeout=5-15 max_handshake_attempts=15-20 \
    random_trailers=1 disable_cookies=1 persistent_keepalive=25-35; do
    uci set singbox.${TEST_SECTION_AWG3}.${kv%%=*}="${kv#*=}"
done
uci set singbox.${TEST_SECTION_AWG3}.enabled="1"

# MASQUE (WARP over CONNECT-IP): an outbound, not an endpoint. The keys are a throwaway P-256 pair (base64 DER,
# the format usque / the WARP registration writes): the core parses them at `sing-box check`, so they must be
# well-formed. On a core older than sing-box-lx 1.14.0-lx.32 the compiler skips the node (a warning in syslog).
uci set singbox.${TEST_SECTION_MASQUE}=node
uci set singbox.${TEST_SECTION_MASQUE}.type="masque"
uci set singbox.${TEST_SECTION_MASQUE}.tag="json-valid-test-masque"
uci set singbox.${TEST_SECTION_MASQUE}.server="162.159.198.2"
uci set singbox.${TEST_SECTION_MASQUE}.server_port="443"
uci set singbox.${TEST_SECTION_MASQUE}.private_key="MHcCAQEEIO8aB60eNLhrlbrK4FJalqV360EohNPCOkGRvJGGRw6foAoGCCqGSM49AwEHoUQDQgAEKQ9fFZgXzCJVZRGOnR0pU/mPf5DELNBff4XlEVfGOAvbgJs+4gpXeN1Ds/kFeR6SQQk7p1FFEvr6LDHRGhuv8A=="
uci set singbox.${TEST_SECTION_MASQUE}.peer_public_key="MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEcU3qD1Ffdqcmkk42EchfB5gFD488BL2LhFBv509Py4N9Geeztp/zyz32w9aGNycgNYW5Keqr/M4aq1eh3TldwQ=="
uci set singbox.${TEST_SECTION_MASQUE}.local_address="172.16.0.2/32, 2606:4700:110:8a36:df92:102a:9602:fa18/128"
uci set singbox.${TEST_SECTION_MASQUE}.vhttp="h2"
uci set singbox.${TEST_SECTION_MASQUE}.sni="www.apple.com"
uci set singbox.${TEST_SECTION_MASQUE}.mtu="1280"
uci set singbox.${TEST_SECTION_MASQUE}.enabled="1"
# does the installed core take the node? (same rule as the compiler: (1,14,0,32) or newer, unknown = yes)
MASQUE_EXPECTED=$("$SING_BOX_BIN" version 2>/dev/null | head -n1 | awk '{
    if (match($0, /[0-9]+\.[0-9]+\.[0-9]+-lx\.[0-9]+/)) {
        split(substr($0, RSTART, RLENGTH), p, /[.-]/)   # 1 14 4 lx 36
        v = (p[1] > 1) || (p[1] == 1 && (p[2] > 14 || (p[2] == 14 && (p[3] > 0 || p[5] >= 32))))
        print v ? 1 : 0
    } else print 1 }')
# NaiveProxy (0.11.1): every field the panel can set. A core built without NaiveProxy (the lean one) gets the
# node left out by the compiler, so the check below still passes; the full core has to accept the fields as
# the compiler writes them. extra_headers is the percent-encoded "X-Test: 1" CRLF "X-Other: 2".
uci set singbox.${TEST_SECTION_NAIVE}=node
uci set singbox.${TEST_SECTION_NAIVE}.type="naive"
uci set singbox.${TEST_SECTION_NAIVE}.tag="json-valid-test-naive"
uci set singbox.${TEST_SECTION_NAIVE}.server="naive.example.org"
uci set singbox.${TEST_SECTION_NAIVE}.server_port="443"
uci set singbox.${TEST_SECTION_NAIVE}.username="user"
uci set singbox.${TEST_SECTION_NAIVE}.password="pass"
uci set singbox.${TEST_SECTION_NAIVE}.quic="1"
uci set singbox.${TEST_SECTION_NAIVE}.sni="front.example.org"
uci set singbox.${TEST_SECTION_NAIVE}.extra_headers="X-Test%3A%201%0D%0AX-Other%3A%202"
uci set singbox.${TEST_SECTION_NAIVE}.enabled="1"

# A routing exception and a source/BitTorrent rule: they must be compiled in EVERY route mode
uci set singbox.${TEST_SECTION_RULE}=custom_rule
uci set singbox.${TEST_SECTION_RULE}.domain="route-test.example.org"
uci set singbox.${TEST_SECTION_RULE}.outbound="direct"
uci set singbox.${TEST_SECTION_BT}=custom_rule
uci set singbox.${TEST_SECTION_BT}.source="192.168.1.50, 192.168.1.60:6881, [fd00::5]:1000-2000, :51413"
uci set singbox.${TEST_SECTION_BT}.protocol="bittorrent"
uci set singbox.${TEST_SECTION_BT}.outbound="direct"

uci set singbox.main.enabled="1"
uci commit singbox

echo ""
echo "── Compiler output validity per route_mode ──────────────────"

for MODE in 1 2 3; do
    uci set singbox.main.route_mode="$MODE"
    uci commit singbox

    ylw "route_mode=$MODE: updating SRS files (if needed)..."
    # --no-reload: this call only needs fresh SRS files to validate against;
    # a live reload here would push the temporary dummy VLESS/AmneziaWG test
    # nodes (and this loop's test route_mode) into an actually-running
    # sing-box instance, disrupting real traffic mid-test. The final
    # cleanup() call below (no flag) does the one real, wanted reload once
    # the original UCI state has been restored.
    /etc/sing-box/update-rules.sh --no-reload >/tmp/rules_mode${MODE}.log 2>&1

    if "$COMPILER" >/tmp/compiler_mode${MODE}.log 2>&1; then
        :
    else
        fail "route_mode=$MODE: compiler exited with error" "$(cat /tmp/compiler_mode${MODE}.log)"
        continue
    fi

    if [ ! -s "$COMPILED_JSON" ]; then
        fail "route_mode=$MODE: $COMPILED_JSON missing or empty"
        continue
    fi

    if "$SING_BOX_BIN" check -c "$COMPILED_JSON" >/tmp/sb_check_mode${MODE}.log 2>&1; then
        ok "route_mode=$MODE: compiled JSON is valid (VLESS, MASQUE and NaiveProxy outbounds + AmneziaWG 2.0 and 3.1 endpoints)"
    else
        fail "route_mode=$MODE: sing-box check failed" "$(cat /tmp/sb_check_mode${MODE}.log)"
    fi
    # the MASQUE node reaches the config in the shape the core documents (or is skipped on an old core)
    if [ "$MASQUE_EXPECTED" = "1" ]; then
        if grep -q '"type": *"masque"' "$COMPILED_JSON" && grep -q '"profile": *"cloudflare"' "$COMPILED_JSON" \
            && grep -q '"vhttp": *"h2"' "$COMPILED_JSON" && grep -q '"server_name": *"www.apple.com"' "$COMPILED_JSON"; then
            ok "route_mode=$MODE: MASQUE outbound is compiled (profile, vhttp, tls.server_name)"
        else
            fail "route_mode=$MODE: MASQUE outbound missing from the config"
        fi
    elif grep -q '"type": *"masque"' "$COMPILED_JSON"; then
        fail "route_mode=$MODE: MASQUE outbound compiled for a core that is too old for it"
    else
        ok "route_mode=$MODE: MASQUE node skipped, the core is older than sing-box-lx 1.14.0-lx.32"
    fi
    # routing exception, source-port / BitTorrent rules and the node-probe path exist in every mode
    if grep -q 'route-test.example.org' "$COMPILED_JSON"; then
        ok "route_mode=$MODE: custom routing rule is compiled"
    else
        fail "route_mode=$MODE: custom routing rule missing from the config"
    fi
    if grep -q '"bittorrent"' "$COMPILED_JSON" && grep -q '"source_port_range"' "$COMPILED_JSON" \
        && grep -q '"source_port"' "$COMPILED_JSON" && grep -q '192.168.1.60' "$COMPILED_JSON"; then
        ok "route_mode=$MODE: BitTorrent condition and source ports are compiled (one rule per entry with a port)"
    else
        fail "route_mode=$MODE: BitTorrent / source-port rules missing from the config"
    fi
    if grep -q '"probe-in"' "$COMPILED_JSON" && grep -q '"probe"' "$COMPILED_JSON"; then
        ok "route_mode=$MODE: node-probe inbound and selector are in the config"
    else
        fail "route_mode=$MODE: node-probe inbound/selector missing from the config"
    fi
    rm -f /tmp/compiler_mode${MODE}.log /tmp/sb_check_mode${MODE}.log /tmp/rules_mode${MODE}.log
done

echo ""
echo "── NaiveProxy (0.11.1) ──────────────────────────────────────"
uci set singbox.main.route_mode="2"
uci commit singbox
if "$COMPILER" >/tmp/compiler_naive.log 2>&1 && [ -s "$COMPILED_JSON" ]; then
    if "$SING_BOX_BIN" version 2>/dev/null | grep -q 'with_naive_outbound'; then
        if grep -q '"type": *"naive"' "$COMPILED_JSON" && grep -q '"quic": *true' "$COMPILED_JSON" \
            && grep -q '"X-Test": *"1"' "$COMPILED_JSON" && grep -q '"server_name": *"front.example.org"' "$COMPILED_JSON"; then
            ok "naive outbound is in the config (quic, extra_headers, server_name)"
        else
            fail "naive outbound is missing or incomplete in the config" "$(grep -n 'naive' "$COMPILED_JSON" | head -5)"
        fi
        if "$SING_BOX_BIN" check -c "$COMPILED_JSON" >/tmp/sb_check_naive.log 2>&1; then
            ok "naive: sing-box check accepts the compiled outbound"
        else
            fail "naive: sing-box check failed" "$(cat /tmp/sb_check_naive.log)"
        fi
    else
        if grep -q '"type": *"naive"' "$COMPILED_JSON"; then
            fail "naive node compiled for a core without NaiveProxy (it would break the whole config)"
        else
            ok "core without NaiveProxy (lean): the naive node is left out and the config stays valid"
        fi
    fi
else
    fail "naive: compiler exited with error" "$(cat /tmp/compiler_naive.log)"
fi
rm -f /tmp/compiler_naive.log /tmp/sb_check_naive.log

echo ""
echo "── Log level ────────────────────────────────────────────────"
uci set singbox.main.route_mode="2"
uci set singbox.main.log_level="warn"
uci commit singbox
if "$COMPILER" >/tmp/compiler_log.log 2>&1 && grep -q '"level": *"warn"' "$COMPILED_JSON"; then
    ok "log_level=warn reaches the config"
else
    fail "log_level=warn missing from the config" "$(cat /tmp/compiler_log.log)"
fi
uci -q delete singbox.main.log_level
uci commit singbox
rm -f /tmp/compiler_log.log

echo ""
echo "── Optional lx features (DNS group, selection mode, watchdog selector) ──"
# The compiler drops these and retries when the core refuses them, so a pass alone does not prove
# they are active: the output is inspected too.
uci set singbox.main.route_mode="3"
uci set singbox.main.custom_dns="https://1.1.1.1/dns-query, https://8.8.8.8/dns-query, https://94.140.15.15/dns-query"
uci set singbox.main.local_dns="tcp://1.1.1.1, tcp://8.8.8.8, tcp://94.140.14.14"
uci set singbox.main.node_mode="failover"
uci set singbox.main.watchdog="1"
uci commit singbox
if "$COMPILER" >/tmp/compiler_opt.log 2>&1 && [ -s "$COMPILED_JSON" ]; then
    if "$SING_BOX_BIN" check -c "$COMPILED_JSON" >/tmp/sb_check_opt.log 2>&1; then
        ok "optional features: compiled JSON is valid"
    else
        fail "optional features: sing-box check failed" "$(cat /tmp/sb_check_opt.log)"
    fi
    if grep -q '"type": *"group"' "$COMPILED_JSON"; then
        ok "DNS group is in the config (core accepts it)"
    else
        ylw "  ~ DNS group was dropped: the core refused it (core older than the group feature?)"
    fi
    if grep -q '"protocol": *"quic"' "$COMPILED_JSON"; then
        ok "QUIC reject rule is in the config (hardcoded since 0.11.0)"
    else
        fail "QUIC reject rule is missing from the config"
    fi
    if grep -q '"mode": *"failover"' "$COMPILED_JSON"; then
        ok "urltest mode=failover is in the config (core accepts it)"
    else
        ylw "  ~ urltest mode was dropped: the core refused it (core too old?)"
    fi
else
    fail "optional features: compiler exited with error" "$(cat /tmp/compiler_opt.log)"
fi
rm -f /tmp/compiler_opt.log /tmp/sb_check_opt.log

echo ""
echo "── Dedicated nodes (0.11.0) ─────────────────────────────────"
# Own scenarios on top of the temporary nodes: the config must stay valid for the real core in each.
# The compiler's own warnings go to syslog; here the output is inspected instead.
uci set singbox.main.route_mode="2"
uci set singbox.main.node_mode="least_test"
uci -q delete singbox.main.custom_dns; uci -q delete singbox.main.local_dns
uci set singbox.${TEST_SECTION_DEDRULE}=custom_rule
uci set singbox.${TEST_SECTION_DEDRULE}.domain="dedicated-test.example.org"
uci set singbox.${TEST_SECTION_DEDRULE}.outbound="dedicated"

ded_compile() {   # $1 = label; sets DED_OK=1 when the compiler and `sing-box check` both pass
    DED_OK=0
    if ! "$COMPILER" >/tmp/compiler_ded.log 2>&1 || [ ! -s "$COMPILED_JSON" ]; then
        fail "$1: compiler exited with error" "$(cat /tmp/compiler_ded.log)"; return
    fi
    if "$SING_BOX_BIN" check -c "$COMPILED_JSON" >/tmp/sb_check_ded.log 2>&1; then
        ok "$1: compiled JSON is valid"; DED_OK=1
    else
        fail "$1: sing-box check failed" "$(cat /tmp/sb_check_ded.log)"
    fi
}

# baseline: with no node flagged the config has no dedicated group; an explicit dedicated=0 changes nothing
uci -q delete singbox.${TEST_SECTION_DEDRULE}.outbound; uci set singbox.${TEST_SECTION_DEDRULE}.outbound="direct"
uci commit singbox
ded_compile "no dedicated nodes"
if [ "$DED_OK" = "1" ]; then
    SUM_PLAIN=$(md5sum < "$COMPILED_JSON")
    for sec in ${TEST_SECTION_VLESS} ${TEST_SECTION_AWG} ${TEST_SECTION_AWG3}; do uci set singbox.$sec.dedicated="0"; done
    uci commit singbox
    ded_compile "dedicated=0 on every node"
    if [ "$DED_OK" = "1" ] && [ "$(md5sum < "$COMPILED_JSON")" = "$SUM_PLAIN" ]; then
        ok "dedicated=0 gives a config identical to no flag"
    else
        fail "dedicated=0 changed the compiled config"
    fi
    if grep -q '"tag": *"dedicated"' "$COMPILED_JSON"; then
        fail "dedicated group present although no node is flagged"
    else
        ok "no dedicated group without flagged nodes"
    fi
fi
uci set singbox.${TEST_SECTION_DEDRULE}.outbound="dedicated"
for sec in ${TEST_SECTION_VLESS} ${TEST_SECTION_AWG} ${TEST_SECTION_AWG3}; do uci -q delete singbox.$sec.dedicated; done
uci commit singbox

# a rule for "dedicated" with no dedicated nodes: skipped, the config stays valid
ded_compile "rule dedicated without dedicated nodes"
if [ "$DED_OK" = "1" ]; then
    if grep -q '"outbound": *"dedicated"' "$COMPILED_JSON"; then
        fail "rule dedicated was compiled although there are no dedicated nodes"
    else
        ok "rule dedicated is skipped without dedicated nodes"
    fi
fi

# REJECT: a pure domain rule is compiled to a route rule and a DNS rule with action reject (no outbound);
# with a source condition only the route rule is written (a DNS rule would block the name for every client)
uci set singbox.${TEST_SECTION_DEDRULE}.outbound="reject"
uci commit singbox
ded_compile "rule reject"
if [ "$DED_OK" = "1" ]; then
    if grep -q '"action": *"reject"' "$COMPILED_JSON" && ! grep -q '"outbound": *"reject"' "$COMPILED_JSON"; then
        ok "rule reject is compiled to action reject"
    else
        fail "rule reject was not compiled to action reject"
    fi
    if [ "$(grep -c 'dedicated-test.example.org' "$COMPILED_JSON")" -ge 2 ]; then
        ok "rule reject is present in both route and DNS rules"
    else
        fail "rule reject is missing from the route or the DNS rules"
    fi
fi
uci set singbox.${TEST_SECTION_DEDRULE}.source="192.168.1.50"
uci commit singbox
ded_compile "rule reject with a source"
if [ "$DED_OK" = "1" ] && [ "$(grep -c 'dedicated-test.example.org' "$COMPILED_JSON")" -eq 1 ]; then
    ok "rule reject with a source stays out of the DNS rules"
else
    fail "rule reject with a source leaked into the DNS rules"
fi
uci -q delete singbox.${TEST_SECTION_DEDRULE}.source
uci set singbox.${TEST_SECTION_DEDRULE}.outbound="dedicated"
uci commit singbox

# one dedicated node (its group must be urltest even for a single member)
uci set singbox.${TEST_SECTION_VLESS}.dedicated="1"
uci commit singbox
ded_compile "1 dedicated node"
if [ "$DED_OK" = "1" ]; then
    if grep -q '"tag": *"dedicated"' "$COMPILED_JSON" && grep -q '"outbound": *"dedicated"' "$COMPILED_JSON"; then
        ok "1 dedicated node: group and rule are in the config"
    else
        fail "1 dedicated node: group or rule missing from the config"
    fi
fi

# two dedicated nodes, one of them an endpoint (AmneziaWG)
uci set singbox.${TEST_SECTION_AWG}.dedicated="1"
uci commit singbox
ded_compile "2 dedicated nodes (outbound + endpoint)"

# every UCI node dedicated: the flag is ignored (warning), the config is still built. Skipped when a
# subscription exists - its nodes cannot be flagged from here and would stay in the pool.
if [ -n "$(uci -X show singbox 2>/dev/null | awk -F'[.=]' '/^singbox\.[^.]+=subscription$/ {print $2}')" ]; then
    ylw "  ~ 'all nodes dedicated' skipped: subscriptions are configured"
else
    uci export singbox > "$DED_BACKUP" 2>/dev/null
    for sec in $(uci -X show singbox 2>/dev/null | awk -F'[.=]' '/^singbox\.[^.]+=node$/ {print $2}'); do
        uci set singbox.$sec.dedicated="1"
    done
    uci commit singbox
    ded_compile "all nodes dedicated (flag ignored)"
    if [ "$DED_OK" = "1" ]; then
        if grep -q '"tag": *"proxy-auto"' "$COMPILED_JSON" && ! grep -q '"tag": *"dedicated"' "$COMPILED_JSON"; then
            ok "all nodes dedicated: they stay in the general pool, no dedicated group"
        else
            fail "all nodes dedicated: expected proxy-auto and no dedicated group"
        fi
    fi
    # one enabled node: it still sits behind a urltest group (ping / health history of the table and the header)
    FIRST=1
    for sec in $(uci -X show singbox 2>/dev/null | awk -F'[.=]' '/^singbox\.[^.]+=node$/ {print $2}'); do
        uci set singbox.$sec.dedicated="0"
        if [ "$FIRST" = "1" ]; then FIRST=0; uci set singbox.$sec.enabled="1"; else uci set singbox.$sec.enabled="0"; fi
    done
    uci commit singbox
    ded_compile "single enabled node"
    if [ "$DED_OK" = "1" ]; then
        if grep -q '"tag": *"proxy-auto"' "$COMPILED_JSON"; then ok "single node: behind the proxy-auto urltest group"; else fail "single node: no proxy-auto group"; fi
    fi
    # no enabled node at all: exit code 2 (the init script stops the core on it)
    for sec in $(uci -X show singbox 2>/dev/null | awk -F'[.=]' '/^singbox\.[^.]+=node$/ {print $2}'); do uci set singbox.$sec.enabled="0"; done
    uci commit singbox
    "$COMPILER" >/dev/null 2>&1; RC=$?
    if [ "$RC" = "2" ]; then ok "no enabled nodes: compiler exits with code 2"; else fail "no enabled nodes: expected exit code 2, got $RC"; fi
    uci import singbox < "$DED_BACKUP" 2>/dev/null
    uci commit singbox
    rm -f "$DED_BACKUP"
fi
for sec in ${TEST_SECTION_VLESS} ${TEST_SECTION_AWG}; do uci -q delete singbox.$sec.dedicated; done
uci commit singbox
rm -f /tmp/compiler_ded.log /tmp/sb_check_ded.log

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
TOTAL=$((PASS + FAIL))
grn "  Passed: $PASS / $TOTAL"
[ "$FAIL" -gt 0 ] && red "  Failed: $FAIL / $TOTAL"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "(UCI state and SRS files restored automatically)"

[ "$FAIL" -eq 0 ] && exit 0 || exit 1