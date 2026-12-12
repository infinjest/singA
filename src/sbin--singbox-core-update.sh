#!/bin/sh
# singbox-core-update — update the sing-box-lx core from the singA releases (lean builds of
# Leadaxe/sing-box-lx made by .github/workflows/mirror-singbox.yml; the same source install.sh uses).
# The release tag is the upstream tag plus "-singa-lean"; the archive name and the version the core
# reports are derived from it. Two variants, both from the releases of this repo: "lean" is the small build
# (the latest release), "full" is the unchanged upstream sing-box-lx router build with NaiveProxy (tag
# "<upstream tag>-full", v1.14.8-lx.52-full, the pair of the latest lean release; ~75 MB). The variant is
# the argument, by default UCI singbox.main.core_variant (set by install.sh); after a successful update
# the variant used is stored there, so the next update follows it.
#
#   singbox-core-update check [lean|full]   one JSON line: {"current":"…","latest":"…","update":true|false,"variant":"lean|full"}
#                                           or {"error":"…"}
#   singbox-core-update run [lean|full]     update in place; progress in $STATUS (rpcd: core_update_status)
#
# Safeguards, in order: single instance; free space (RAM for the archive, flash for the binary)
# is checked before anything is written; SHA256SUMS is verified when the release has one; the
# archive must be intact; the new binary must run and report the expected version and must accept
# the CURRENT running config (`sing-box check`); the swap is two renames (no "text file busy"),
# the old binary is kept as sing-box.bak; after the restart the core must come up, answer on the
# Clash API and — if the internet worked through it before — still reach it, otherwise the old
# binary is put back. Old releases are pruned, so rollback comes from the local .bak only.
# The messages are shown in the panel as they are: plain Russian, what happened and what to do.

SB_REPO="${SB_REPO:-infinjest/singA}"
BIN="${BIN:-/usr/bin/sing-box}"
INIT="${INIT:-/etc/init.d/sing-box}"
RUN_CONFIG="${RUN_CONFIG:-/var/run/sing-box_running.json}"
STATUS="${STATUS:-/var/run/singbox-core-update.status}"
LOCK="${LOCK:-/var/run/singbox-core-update.lock}"
WORK="${WORK:-/tmp/singbox-core-update}"
ARCH="linux-arm64"
VARIANT_ARG=""            # lean | full from the command line, empty = the configured one
TMP_MIN_KB=61440          # the archive is downloaded to /tmp (RAM-backed): ~30 MB, 60 MB to be safe
MARGIN_KB=2048

status() { printf 'state=%s\nstep=%s\nmsg=%s\n' "$1" "$2" "$3" > "$STATUS.tmp" && mv "$STATUS.tmp" "$STATUS"; }

# Direct first (source ports 57321-57325 bypass tproxy), then through the current proxy node
# (57330-57334) — the same two-step as update-rules.sh: GitHub itself can be flaky from RU.
fetch() {
    _url="$1"; _out="$2"; _t="${3:-30}"
    curl -fsL --local-port 57321-57325 --connect-timeout 10 --max-time "$_t" "$_url" -o "$_out" 2>/dev/null && return 0
    curl -fsL --local-port 57330-57334 --connect-timeout 10 --max-time "$_t" "$_url" -o "$_out" 2>/dev/null
}

# the core variant: the argument, else the configured one; "lean" (default, also for any unknown value) or "full"
core_variant() {
    case "${VARIANT_ARG:-$(uci -q get singbox.main.core_variant 2>/dev/null)}" in
        full) echo full ;;
        *)    echo lean ;;
    esac
}

cur_version() { "$BIN" version 2>/dev/null | head -1 | sed 's/^sing-box version //'; }

# prints the latest release tag of the variant ("v1.14.4-lx.36-singa-lean" / "v1.14.4-lx.36-full"), nothing on failure.
# The latest release is the lean one; the full mirror of the same upstream tag is its pair
# (v1.14.8-lx.52-singa-lean -> v1.14.8-lx.52-full)
latest_tag() {
    mkdir -p "$WORK" || return 1
    fetch "https://api.github.com/repos/${SB_REPO}/releases/latest" "$WORK/latest.json" 20 || return 1
    _tag=$(grep '"tag_name"' "$WORK/latest.json" | head -1 | sed 's/.*"tag_name": *"\([^"]*\)".*/\1/')
    case "$_tag" in *-singa-lean) ;; *) return 1 ;; esac
    [ "$(core_variant)" = "full" ] && _tag="${_tag%-singa-lean}-full"
    case "$_tag" in
        v[0-9]*) case "$_tag" in *[!0-9A-Za-z._-]*) return 1 ;; esac; echo "$_tag" ;;
        *) return 1 ;;
    esac
}

light_check() {   # 0 when the internet works through the current node
    [ "$(curl -s -o /dev/null -w '%{http_code}' --local-port 57330-57334 --connect-timeout 5 --max-time 8 \
        http://cp.cloudflare.com/generate_204 2>/dev/null)" = "204" ]
}

clash_up() {
    _sec=$(uci -q get singbox.main.clash_secret); [ -n "$_sec" ] || _sec=$(cat /var/run/singbox_clash.sec 2>/dev/null)
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 -H "Authorization: Bearer $_sec" \
        http://127.0.0.1:9090/version 2>/dev/null)" = "200" ]
}

# ── check ───────────────────────────────────────────────────────────────────
cmd_check() {
    _cur=$(cur_version)
    _tag=$(latest_tag)
    rm -rf "$WORK"
    if [ -z "$_tag" ]; then
        printf '{"error":"Не удалось проверить обновление: GitHub недоступен или релиз не найден"}\n'
        exit 0
    fi
    _var=$(core_variant)
    _lat="${_tag#v}"
    # the full core is the upstream binary: it reports the version without the "-full" of the release tag
    if [ "${_lat%-full}" = "$_cur" ]; then _upd=false; else _upd=true; fi
    printf '{"current":"%s","latest":"%s","update":%s,"variant":"%s"}\n' "$_cur" "$_lat" "$_upd" "$_var"
}

# ── run ─────────────────────────────────────────────────────────────────────
FINISHED=0
cleanup() {
    rm -rf "$WORK"
    rm -f "$BIN.new" "$LOCK"
    [ "$FINISHED" -eq 1 ] || status error "" "Обновление прервано"
}
fail() {
    status error "$1" "$2"
    FINISHED=1
    exit 1
}

cmd_run() {
    if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK" 2>/dev/null)" 2>/dev/null; then
        exit 0      # already running: its own status is what the panel shows
    fi
    echo "$$" > "$LOCK"
    trap cleanup EXIT
    trap 'exit 1' INT TERM
    rm -rf "$WORK"; rm -f "$BIN.new"
    mkdir -p "$WORK" || fail "" "Не удалось создать рабочий каталог"

    if [ -f /var/run/singbox-sub.lock ] && kill -0 "$(cat /var/run/singbox-sub.lock 2>/dev/null)" 2>/dev/null; then
        fail "" "Идёт обновление подписок — повторите через минуту"
    fi

    status running "Проверка версии" ""
    cur=$(cur_version)
    tag=$(latest_tag) || fail "Проверка версии" "Не удалось проверить обновление: GitHub недоступен или релиз не найден"
    variant=$(core_variant)
    ver="${tag#v}"
    if [ "${ver%-full}" = "$cur" ]; then
        FINISHED=1; status done "" "Уже установлена последняя версия: $cur"; exit 0
    fi

    tmp_kb=$(df -k /tmp 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "$tmp_kb" ] && [ "$tmp_kb" -lt "$TMP_MIN_KB" ]; then
        fail "Проверка места" "Не хватает оперативной памяти для скачивания: в /tmp свободно $((tmp_kb / 1024)) МБ, нужно не меньше $((TMP_MIN_KB / 1024)) МБ. Ядро не изменено."
    fi

    asset="sing-box-${ver}-${ARCH}.tar.gz"
    base="https://github.com/${SB_REPO}/releases/download/${tag}"
    status running "Скачивание $ver" ""
    fetch "${base}/${asset}" "$WORK/$asset" 300 || fail "Скачивание" "Не удалось скачать $asset"
    [ "$(wc -c < "$WORK/$asset")" -gt 1048576 ] || fail "Скачивание" "Архив слишком мал — скачан не тот файл"

    status running "Проверка архива" ""
    note=""
    if fetch "${base}/SHA256SUMS" "$WORK/SHA256SUMS" 20 && command -v sha256sum >/dev/null 2>&1; then
        want=$(awk -v a="$asset" '$2 == a || $2 == "*" a { print $1; exit }' "$WORK/SHA256SUMS")
        if [ -n "$want" ]; then
            have=$(sha256sum "$WORK/$asset" | awk '{print $1}')
            [ "$want" = "$have" ] || fail "Проверка архива" "Контрольная сумма не совпала — архив повреждён или подменён"
        else
            note=" (без проверки контрольной суммы: в SHA256SUMS нет записи об архиве)"
        fi
    else
        note=" (без проверки контрольной суммы: SHA256SUMS не опубликован)"
    fi
    tar -tzf "$WORK/$asset" > "$WORK/list.txt" 2>/dev/null || fail "Проверка архива" "Архив повреждён"
    member=$(grep -E '(^|/)sing-box$' "$WORK/list.txt" | head -1)
    [ -n "$member" ] || fail "Проверка архива" "В архиве нет файла sing-box"

    size=$(tar -tzvf "$WORK/$asset" "$member" 2>/dev/null | awk '{print $3; exit}')
    case "$size" in ''|*[!0-9]*) size=$(( $(wc -c < "$WORK/$asset") * 4 )) ;; esac   # unknown: assume 4x the archive
    need_kb=$(( size / 1024 + MARGIN_KB ))
    avail_kb=$(df -k "$(dirname "$BIN")" 2>/dev/null | awk 'NR==2{print $4}')
    # the old binary stays until the new one is proven, so the new one needs its own room
    if [ -n "$avail_kb" ] && [ "$avail_kb" -lt "$need_kb" ]; then
        fail "Проверка места" "Не хватает места на flash: свободно $((avail_kb / 1024)) МБ, для нового ядра нужно не меньше $((need_kb / 1024)) МБ (прежнее ядро остаётся, пока новое не проверено). Освободите место и повторите. Ядро не изменено."
    fi

    status running "Распаковка" ""
    if ! tar -xzOf "$WORK/$asset" "$member" > "$BIN.new" 2>/dev/null || [ ! -s "$BIN.new" ]; then
        # busybox tar without -O: extract into the work dir instead
        rm -f "$BIN.new"; mkdir -p "$WORK/x"
        tar -xzf "$WORK/$asset" -C "$WORK/x" "$member" 2>/dev/null && cp "$WORK/x/$member" "$BIN.new" 2>/dev/null \
            || fail "Распаковка" "Не удалось распаковать sing-box"
    fi
    rm -f "$WORK/$asset"
    [ "$(wc -c < "$BIN.new")" -eq "$size" ] || fail "Распаковка" "Новое ядро распаковано не полностью, вероятно не хватило места на flash. Ядро не изменено."
    chmod 755 "$BIN.new"

    status running "Проверка нового ядра" ""
    newver=$("$BIN.new" version 2>/dev/null | head -1 | sed 's/^sing-box version //')
    [ "$newver" = "${ver%-full}" ] || fail "Проверка нового ядра" "Новое ядро не запускается или сообщает другую версию (${newver:-нет ответа})"
    if [ -f "$RUN_CONFIG" ]; then
        ENABLE_DEPRECATED_LEGACY_DNS_SERVERS=true ENABLE_DEPRECATED_OUTBOUND_DNS_RULE_ITEM=true \
        ENABLE_DEPRECATED_MISSING_DOMAIN_RESOLVER=true "$BIN.new" check -c "$RUN_CONFIG" > "$WORK/check.log" 2>&1 \
            || fail "Проверка нового ядра" "Новое ядро не принимает текущую конфигурацию: $(head -n1 "$WORK/check.log" | cut -c1-160)"
    fi

    enabled=$(uci -q get singbox.main.enabled)
    was_ok=0
    if [ "$enabled" = "1" ] && pidof sing-box >/dev/null 2>&1 && light_check; then was_ok=1; fi

    status running "Замена и перезапуск" ""
    mv "$BIN" "$BIN.bak" || fail "Замена" "Не удалось сохранить старое ядро"
    mv "$BIN.new" "$BIN" || { mv "$BIN.bak" "$BIN"; fail "Замена" "Не удалось установить новое ядро"; }

    if [ "$enabled" != "1" ]; then
        rm -f "$BIN.bak"
        FINISHED=1; status done "" "Ядро обновлено: $cur → $ver (прокси выключен, новое ядро запустится при включении)$note"; exit 0
    fi

    "$INIT" restart >/dev/null 2>&1
    status running "Проверка после запуска" ""
    healthy=0; n=0
    while [ "$n" -lt 20 ]; do
        sleep 3; n=$((n + 1))
        if pidof sing-box >/dev/null 2>&1 && clash_up; then
            # the core is up; if the internet worked through the old one it has to work through this one too
            if [ "$was_ok" -eq 0 ] || light_check; then healthy=1; break; fi
        fi
    done
    if [ "$healthy" -ne 1 ]; then
        "$INIT" stop >/dev/null 2>&1
        mv -f "$BIN.bak" "$BIN"
        "$INIT" start >/dev/null 2>&1
        fail "Откат" "Новое ядро $ver не прошло проверку после запуска — возвращено $cur"
    fi
    rm -f "$BIN.bak"
    FINISHED=1
    [ "$(uci -q get singbox.main.core_variant 2>/dev/null)" = "$variant" ] || { uci -q set singbox.main.core_variant="$variant" && uci -q commit singbox; }
    status done "" "Ядро обновлено: $cur → $ver$note"
    exit 0
}

case "$2" in lean|full) VARIANT_ARG="$2" ;; esac
case "$1" in
    check) cmd_check ;;
    run)   cmd_run ;;
    *)     echo "usage: $0 check|run [lean|full]" >&2; exit 2 ;;
esac
