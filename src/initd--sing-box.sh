#!/bin/sh /etc/rc.common

START=99
STOP=10
USE_PROCD=1

PROG="/usr/bin/sing-box"
COMPILER="/usr/sbin/singbox-compiler"
RUN_CONFIG="/var/run/sing-box_running.json"

TPROXY_PORT="7893"                  # listen_port of the tproxy inbound in the compiler
TPROXY_MARK="0x100"
TPROXY_TABLE="100"
INFRA_LOCAL_PORT="57321-57325"      # source ports of the router's own direct downloads (bypass tproxy)

_port_bound() {
    if command -v ss >/dev/null 2>&1; then
        ss -tnlp 2>/dev/null | grep -qE ":${1}[^0-9]"
    else
        netstat -an 2>/dev/null | grep -qE ":${1}[^0-9]"
    fi
}

init_routing() {
    local timeout=20 success=0

    while [ "$timeout" -gt 0 ]; do
        if _port_bound "${TPROXY_PORT}"; then
            success=1; break
        fi
        sleep 1
        timeout=$((timeout - 1))
    done

    if [ "$success" -eq 0 ]; then
        logger -t sing-box -p daemon.err "Fatal: TProxy port :${TPROXY_PORT} not bound. Routing NOT activated."
        clean_routing
        return 1
    fi

    if ! ip rule show | grep -q "lookup ${TPROXY_TABLE}"; then
        ip rule  add fwmark "${TPROXY_MARK}" table "${TPROXY_TABLE}"
        ip route add local default dev lo   table "${TPROXY_TABLE}"
    fi
    if ! ip -6 rule show | grep -q "lookup ${TPROXY_TABLE}"; then
        ip -6 rule  add fwmark "${TPROXY_MARK}" table "${TPROXY_TABLE}" 2>/dev/null || true
        ip -6 route add local default dev lo   table "${TPROXY_TABLE}" 2>/dev/null || true
    fi

    # the table is rebuilt from scratch (sets are created idempotently, chains flushed)
    nft add table inet singbox
    nft add set   inet singbox bypass_v4 { type ipv4_addr \; flags interval \; }
    nft add set   inet singbox bypass_v6 { type ipv6_addr \; flags interval \; }
    nft add set   inet singbox known_resolvers_v4 { type ipv4_addr \; flags interval \; }
    nft add chain inet singbox prerouting { type filter hook prerouting priority mangle \; policy accept \; }
    nft add chain inet singbox output     { type route   hook output    priority mangle \; policy accept \; }
    nft flush chain inet singbox prerouting
    nft flush chain inet singbox output
    nft flush set   inet singbox bypass_v4
    nft flush set   inet singbox bypass_v6
    nft flush set   inet singbox known_resolvers_v4

    nft add element inet singbox bypass_v4 { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4 }
    nft add element inet singbox bypass_v6 { ::1/128, fc00::/7, fe80::/10, 2001:db8::/32, ::ffff:0:0/96 }

    nft add rule inet singbox prerouting meta mark 0xff return
    # TCP only: sing-box's UDP write-back socket lingers and can silently trap new DNS queries
    nft add rule inet singbox prerouting meta l4proto tcp socket transparent 1 meta mark set "${TPROXY_MARK}" accept

    # DNS from the LAN is always handed to sing-box (before the bypass return, so the router's own
    # resolver is covered too)
    nft add rule inet singbox prerouting ip  protocol tcp th dport 53 tproxy ip  to :"${TPROXY_PORT}" meta mark set "${TPROXY_MARK}" accept
    nft add rule inet singbox prerouting ip  protocol udp th dport 53 tproxy ip  to :"${TPROXY_PORT}" meta mark set "${TPROXY_MARK}" accept
    nft add rule inet singbox prerouting ip6 nexthdr  tcp th dport 53 tproxy ip6 to :"${TPROXY_PORT}" meta mark set "${TPROXY_MARK}" accept
    nft add rule inet singbox prerouting ip6 nexthdr  udp th dport 53 tproxy ip6 to :"${TPROXY_PORT}" meta mark set "${TPROXY_MARK}" accept

    nft add rule inet singbox prerouting ip  daddr @bypass_v4 return
    nft add rule inet singbox prerouting ip6 daddr @bypass_v6 return

    # Known public DNS resolvers (Cloudflare/Google/Quad9/AdGuard/OpenDNS/Yandex/AliDNS/CleanBrowsing/
    # NextDNS anycast; not exhaustive) are rejected by IP: unlike an SNI rule it works with ECH and any
    # port (853, 443). Reject, not drop: the client falls back to plain DNS (intercepted above) at once.
    # After the bypass return, so LAN resolvers stay reachable. A device with strict Private DNS has no
    # fallback and must turn it off.
    if [ "$(uci -q get singbox.main.block_dot || echo 1)" = "1" ]; then
        nft add element inet singbox known_resolvers_v4 { 1.1.1.1, 1.0.0.1, 8.8.8.8, 8.8.4.4, 9.9.9.9, 149.112.112.112, 94.140.14.14, 94.140.15.15, 208.67.222.222, 208.67.220.220, 77.88.8.8, 77.88.8.1, 223.5.5.5, 223.6.6.6, 185.228.168.9, 185.228.169.9, 45.90.28.0/24, 45.90.30.0/24 }
        nft add rule inet singbox prerouting ip daddr @known_resolvers_v4 reject
    fi

    # IPv6 from the LAN is always rejected (after the bypass return: link-local/ULA stay reachable): the
    # client falls back to IPv4 at once instead of going around the tunnel
    nft add rule inet singbox prerouting ip6 nexthdr { tcp, udp } reject
    nft add rule inet singbox prerouting ip  protocol { tcp, udp } tproxy ip to :"${TPROXY_PORT}" meta mark set "${TPROXY_MARK}" accept

    # the router's own traffic follows the same path (marked, re-routed into prerouting); sing-box's own
    # sockets carry mark 0xff, the direct downloads use the INFRA source ports
    nft add rule inet singbox output tcp sport "${INFRA_LOCAL_PORT}" return
    nft add rule inet singbox output meta mark 0xff return
    nft add rule inet singbox output ip daddr @bypass_v4 return
    nft add rule inet singbox output ip6 daddr @bypass_v6 return
    nft add rule inet singbox output ip protocol { tcp, udp } meta mark set "${TPROXY_MARK}" accept
    nft add rule inet singbox output ip6 nexthdr { tcp, udp } reject

    logger -t sing-box "Routing activated on port ${TPROXY_PORT}"
}

clean_routing() {
    nft delete table inet singbox                                               2>/dev/null || true
    while ip rule show | grep -q "lookup ${TPROXY_TABLE}"; do
        ip rule del fwmark "${TPROXY_MARK}" table "${TPROXY_TABLE}" 2>/dev/null
    done
    ip    route del local default dev lo    table "${TPROXY_TABLE}"             2>/dev/null || true
    ip -6 rule  del fwmark "${TPROXY_MARK}" table "${TPROXY_TABLE}"             2>/dev/null || true
    ip -6 route del local default dev lo   table "${TPROXY_TABLE}"              2>/dev/null || true
}

start_service() {
    mkdir -p /var/run/sing-box/sub_cache

    local has_cache=0

    ls /var/run/sing-box/sub_cache/*.json >/dev/null 2>&1 && has_cache=1

    if [ "$has_cache" -eq 0 ] && [ -x "/usr/sbin/singbox-sub-updater" ]; then
        logger -t sing-box "First run: syncing subscriptions synchronously..."
        /usr/sbin/singbox-sub-updater --no-reload || true
    fi

    [ -x "$COMPILER" ] && "$COMPILER" || return 1
    [ -f "$RUN_CONFIG" ] || return 0

    # Background resync of subscriptions on a warm cache: once per service lifetime (reload_service calls
    # start_service too, and the updater reloads sing-box itself - gating on has_cache alone looped forever)
    if [ "$has_cache" -eq 1 ] && [ ! -f /var/run/singbox-bg-synced ] \
        && [ -x "/usr/sbin/singbox-sub-updater" ]; then
        touch /var/run/singbox-bg-synced
        /usr/sbin/singbox-sub-updater >/dev/null 2>&1 &
    fi

    procd_open_instance "sing-box"
    # sing-box runs directly, not as "sh -c 'sing-box | singbox-logtail'": procd tracks only the PID it
    # starts, and a wrapper shell that dies without forwarding the signal leaves an untracked sing-box
    # still routing traffic after "stop" (confirmed in the field)
    procd_set_param command "$PROG" run -c "$RUN_CONFIG"
    # without this procd sees no change in the instance parameters on reload and keeps the old config running
    procd_set_param file "$RUN_CONFIG"
    procd_set_param respawn 3600 5 5
    procd_set_param limits nofile="65535 65535" core="0"
    procd_set_param stdout 1
    procd_set_param stderr 1
    # singbox.main.gomemlimit (MiB; unset = 75, 0 = off): Go's soft memory limit - on a router with little
    # RAM and no swap the GC works harder instead of letting the process balloon into an OOM-kill. procd
    # compares the environment of an instance, so a changed value restarts sing-box on the next apply.
    local sb_env="ENABLE_DEPRECATED_LEGACY_DNS_SERVERS=true ENABLE_DEPRECATED_OUTBOUND_DNS_RULE_ITEM=true ENABLE_DEPRECATED_MISSING_DOMAIN_RESOLVER=true"
    local gml
    gml=$(uci -q get singbox.main.gomemlimit 2>/dev/null)
    [ -z "$gml" ] && gml=75                                       # never set: on by default
    case "$gml" in
        *[!0-9]*) ;;                                              # not a number: off
        *) [ "$gml" -ge 32 ] && sb_env="$sb_env GOMEMLIMIT=${gml}MiB" ;;
    esac
    procd_set_param env $sb_env
    procd_close_instance

    # singbox-logtail is a separate instance following syslog (sing-box writes there via stdout/stderr), so
    # a stray log-tailer can only waste a little RAM and never affects routing. stop_service also kills
    # strays that procd does not track.
    procd_open_instance "sing-box-logtail"
    procd_set_param command /bin/sh -c "exec logread -f -e sing-box | /usr/sbin/singbox-logtail"
    procd_set_param respawn 3600 5 5
    procd_set_param stdout 0
    procd_set_param stderr 0
    procd_close_instance

    # Deep check of the active node (main.watchdog, on by default): its own instance, never in the data path
    if [ "$(uci -q get singbox.main.watchdog || echo 1)" = "1" ] && [ -x /usr/sbin/singbox-watchdog ]; then
        procd_open_instance "sing-box-watchdog"
        procd_set_param command /usr/sbin/singbox-watchdog
        procd_set_param respawn 3600 5 5
        procd_set_param stdout 0
        procd_set_param stderr 0
        procd_close_instance
    fi

    init_routing &
}

stop_service() {
    clean_routing
    rm -f "$RUN_CONFIG"
    rm -f /var/run/singbox-bg-synced
    # kill what procd does not track (orphans of older versions, stray log-tailers); matching nothing is fine
    ( ps w 2>/dev/null || ps ) | grep -F "$PROG run -c" | grep -v grep | \
        awk '{print $1}' | while read -r pid; do kill "$pid" 2>/dev/null; done
    ( ps w 2>/dev/null || ps ) | grep -F "/usr/sbin/singbox-logtail" | grep -v grep | \
        awk '{print $1}' | while read -r pid; do kill "$pid" 2>/dev/null; done
}

reload_service() {
    # procd calls this on every commit of /etc/config/singbox and on every firewall reload: while the
    # proxy is switched off in the panel there is nothing to rebuild and nothing may be started
    [ "$(uci -q get singbox.main.enabled)" = "1" ] || return 0
    exec 9>/var/run/singbox-reload.lock
    if ! flock -n 9; then
        logger -t sing-box "Reload already in progress, skipping this call"
        return 0
    fi
    "$COMPILER"
    rc=$?
    if [ "$rc" -eq 2 ]; then
        # no enabled node left (the compiler exits 2): the running core would go on serving the old config,
        # so it is stopped (routing removed, LAN traffic goes direct); enabling a node starts it again
        logger -t sing-box "No enabled nodes: stopping the core"
        flock -u 9
        /etc/init.d/sing-box stop
        return 0
    fi
    [ "$rc" -eq 0 ] || { flock -u 9; return 1; }
    if [ ! -f "$RUN_CONFIG" ]; then flock -u 9; return 0; fi
    rc_procd start_service
    flock -u 9
}

service_triggers() {
    procd_add_reload_trigger "singbox"
    procd_add_reload_trigger "firewall"
}