#!/bin/sh
# singA uninstaller. Usage: sh /usr/sbin/singbox-uninstall [--purge]
#   (no flag)  removes the program, the web UI, the routing rules and the runtime state; keeps the UCI
#              config /etc/config/singbox (nodes, rules, settings) and the list of packages the installer added
#   --purge    also removes the UCI config and removes the packages the installer added (so the device
#              is back to its state before the install)

PURGE=0
[ "$1" = "--purge" ] && PURGE=1

LIB_DIR="/usr/lib/singbox"
PKG_LOG="${LIB_DIR}/installed-packages"      # written by install.sh: one package per line

echo "[singA] Removing singA..."

# 1. Stop the service and the helpers, drop it from autostart
echo "[singA] Stopping sing-box..."
if [ -x /etc/init.d/sing-box ]; then
    /etc/init.d/sing-box stop 2>/dev/null || true
    /etc/init.d/sing-box disable 2>/dev/null || true
    rm -f /etc/init.d/sing-box
fi
for helper in singbox-node-probe singbox-core-update singbox-sub-updater update-rules.sh singbox-watchdog singbox-logtail; do
    pkill -f "$helper" 2>/dev/null || true
done

# 2. Network rules (the init script removes them on stop; this covers a service that was already gone)
echo "[singA] Removing TProxy routing..."
nft delete table inet singbox 2>/dev/null || true
for fam in "-4" "-6"; do
    while ip $fam rule show 2>/dev/null | grep -q "lookup 100"; do
        ip $fam rule del fwmark 0x100 table 100 2>/dev/null || break
    done
    ip $fam route del local default dev lo table 100 2>/dev/null || true
done

# 3. uhttpd instance of the panel
echo "[singA] Removing the uhttpd instance..."
if uci -q get uhttpd.singbox >/dev/null 2>&1; then
    uci -q delete uhttpd.singbox
    uci commit uhttpd
fi

# 4. UCI config (--purge only); uncommitted changes of the panel live in /tmp/.uci
if [ "$PURGE" = "1" ]; then
    rm -f /etc/config/singbox /tmp/.uci/singbox
    echo "[singA] /etc/config/singbox removed (--purge)"
else
    echo "[singA] /etc/config/singbox kept (use --purge to remove the settings too)"
fi

# 5. Program files, web UI, databases
echo "[singA] Removing program files and the web UI..."
rm -f /usr/bin/sing-box /usr/bin/sing-box.bak /usr/bin/sing-box.new
rm -f /usr/sbin/singbox-compiler /usr/sbin/singbox-sub-updater /usr/sbin/singbox-watchdog \
      /usr/sbin/singbox-core-update /usr/sbin/singbox-node-probe /usr/sbin/singbox-logtail \
      /usr/sbin/singbox-integrity-test /usr/sbin/singbox-compiler-test
rm -f /usr/libexec/rpcd/singbox /usr/share/rpcd/acl.d/singbox.json
rm -f "${LIB_DIR}/validate.lua" "${LIB_DIR}/common.lua"
rm -rf /www/singbox /etc/sing-box

# 6. Runtime state and temporary files
echo "[singA] Clearing runtime state..."
rm -rf /var/run/sing-box /tmp/singbox-core-update /tmp/singa-src
rm -f /var/run/sing-box_running.json /var/run/sing-box_tmp_*.json /var/run/sing-box_log.txt \
      /var/run/singbox_*.json /var/run/singbox_check.log /var/run/singbox_clash.sec \
      /var/run/singbox_watchdog.state /var/run/singbox_core_ver /var/run/singbox-*.lock /var/run/singbox-*.state \
      /var/run/singbox-*.status /var/run/singbox-sub.result /var/run/singbox-bg-synced
rm -f /tmp/singa-src.tar.gz /tmp/sb.tar.gz /tmp/sub_parser.awk /tmp/sub_raw.tmp* /tmp/parsed_nodes.txt
rm -rf /tmp/sb-rules.*

# 7. Cron lines
echo "[singA] Removing cron jobs..."
if [ -f /etc/crontabs/root ]; then
    # the subscription schedule survives a reinstall: it is kept in UCI (install.sh puts the line back)
    if [ "$PURGE" != "1" ] && command -v uci >/dev/null 2>&1 && [ -f /etc/config/singbox ]; then
        SUB_LINE=$(grep 'singbox-sub-updater' /etc/crontabs/root | head -n1 | awk '{print $1" "$2" "$3" "$4" "$5}')
        if [ -n "$SUB_LINE" ]; then
            uci set singbox.main.sub_cron="$SUB_LINE" 2>/dev/null && uci commit singbox 2>/dev/null
        fi
    fi
    sed -i -e '/update-rules\.sh/d' -e '/singbox-sub-updater/d' /etc/crontabs/root
fi

# 8. Packages the installer added (--purge only). A package another one depends on is left in place.
if [ "$PURGE" = "1" ]; then
    if [ -f "$PKG_LOG" ]; then
        echo "[singA] Removing packages added by the installer..."
        while read -r pkg; do
            [ -n "$pkg" ] || continue
            if command -v apk >/dev/null 2>&1; then
                if [ -n "$(apk info -r "$pkg" 2>/dev/null | sed '1d;/^$/d')" ]; then
                    echo "        ~ kept $pkg (other packages need it)"
                else
                    apk del "$pkg" >/dev/null 2>&1 && echo "        ✓ removed $pkg"
                fi
            elif command -v opkg >/dev/null 2>&1; then
                opkg remove "$pkg" >/dev/null 2>&1 && echo "        ✓ removed $pkg" || echo "        ~ kept $pkg (other packages need it)"
            fi
        done < "$PKG_LOG"
    fi
    rm -rf "$LIB_DIR"
    # shared with other packages: rmdir removes a directory only when it is empty
    rmdir /usr/libexec/rpcd 2>/dev/null || true
fi

# 9. Reload what had the panel / the cron entries
echo "[singA] Restarting uhttpd, rpcd and cron..."
/etc/init.d/uhttpd restart 2>/dev/null || true
/etc/init.d/rpcd restart 2>/dev/null || true
/etc/init.d/cron restart 2>/dev/null || true

echo "[singA] Done: singA has been removed"

# the script removes itself last
rm -f "$0"
