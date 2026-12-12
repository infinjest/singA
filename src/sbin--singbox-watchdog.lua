#!/usr/bin/lua
-- singbox-watchdog — deep end-to-end check of the ACTIVE node (singbox.main.watchdog, on by default).
--
-- Why: the urltest probe is a tiny request. A path that shapes or cuts real traffic (e.g. an ISP
-- throttling UDP) can pass it while pages and downloads die, and the broken node keeps being
-- "selected and fine". This fetches >= 20 KB over HTTPS through the active node, the way
-- update-rules.sh reaches the net through the node (source ports 57330-57334 → "proxy").
--
-- On two failures in a row (second one 15 s after the first) it pins the selector (Clash API
-- PUT /proxies/proxy) to the best other node that passes the same check. After COOLDOWN it hands
-- control back to the auto group — unless that would pick a node that failed recently. With a
-- single node it only reports. Last check / last action: /var/run/singbox_watchdog.state
-- (shown in the panel). The compiler lists every node in the selector only while the watchdog is on.

package.path = package.path .. ";/usr/lib/singbox/?.lua"
local C = require "common"

local STATE      = "/var/run/singbox_watchdog.state"
local INTERVAL   = 60      -- seconds between checks (~45 MB/day with a 32 KB fetch); a dead node is noticed in at most ~75 s
local RETRY      = 15      -- seconds before the confirming second check
local COOLDOWN   = 900     -- seconds a rotation is held before the auto group is given another go
local QUARANTINE = 3600    -- seconds a node that failed the check is not chosen again
local MIN_BYTES  = 20000
local MAX_TRIES  = 5       -- candidates tried per rotation
local DEFAULT_URL = "https://speed.cloudflare.com/__down?bytes=32768"

local clash_get, shq, sh_out = C.clash_get, C.shq, C.sh_out
local function log(msg) C.log("singbox-watchdog", msg) end
local function select_node(tag) return C.clash_select("proxy", tag) end

local function check_url()
    local u = C.uci_main("watchdog_url")
    -- goes into a shell command: plain https URLs only
    if u and u:match("^https://[%w%.%-]+/?[%w%-%._~/?=&%%]*$") then return u end
    return DEFAULT_URL
end

-- last passing test delay of a proxy entry (nil: none)
local function last_delay(p)
    local h = C.last_history(p)
    return h and tonumber(h.delay) or nil
end

-- {px = all proxies, sel = what the selector points at, active = the node carrying traffic,
--  members = urltest members or nil when there is a single node}
local function snapshot()
    local all = clash_get("/proxies")
    local px = type(all) == "table" and all.proxies
    if type(px) ~= "table" or type(px.proxy) ~= "table" then return nil end
    -- Only the general pool is looked at: proxy-auto and the "proxy" selector never list the dedicated
    -- nodes (their own urltest group "dedicated" is deliberately not watched).
    local grp = px["proxy-auto"]
    local snap = { px = px, sel = px.proxy.now, active = px.proxy.now }
    if type(grp) == "table" and type(grp.all) == "table" then
        snap.members = grp.all
        if snap.sel == "proxy-auto" then snap.active = grp.now end
    end
    return snap
end

-- ── the check itself ───────────────────────────────────────────────────────
local function deep_check()
    local out = sh_out("curl -s -o /dev/null --local-port 57330-57334 --connect-timeout 8 --max-time 12 "
        .. "-w '%{http_code} %{size_download}' " .. shq(check_url()) .. " 2>/dev/null")
    local code, bytes = out:match("^(%d+) (%d+)")
    bytes = tonumber(bytes) or 0
    return (code == "200" and bytes >= MIN_BYTES), bytes
end

-- ── state ──────────────────────────────────────────────────────────────────
local st = { ts = 0, ok = "", bytes = 0, node = "", pinned = "", action = "", action_ts = 0 }
local action_failed = false  -- the last action is a failure note ("no working node"): dropped on the next passing check
local bad = {}          -- tag → time of the last failed deep check
local pinned, pinned_ts = nil, 0

local function save()
    local f = io.open(STATE .. ".tmp", "w")
    if not f then return end
    for _, k in ipairs({ "ts", "ok", "bytes", "node", "pinned", "action", "action_ts" }) do
        f:write(k, "=", (tostring(st[k]):gsub("[\r\n]", " ")), "\n")
    end
    f:close()
    os.rename(STATE .. ".tmp", STATE)
end

local function act(text, failed)
    st.action, st.action_ts, action_failed = text, os.time(), failed and true or false
    log(text)
end

local function quarantined(tag)
    return bad[tag] ~= nil and os.time() - bad[tag] < QUARANTINE
end

-- ── rotation ───────────────────────────────────────────────────────────────
local function rotate(snap)
    local cands = {}
    for _, t in ipairs(snap.members) do
        if t ~= snap.active and not quarantined(t) then
            cands[#cands + 1] = { tag = t, delay = last_delay(snap.px[t]) or 1e9 }
        end
    end
    table.sort(cands, function(a, b) return a.delay < b.delay end)
    for i = 1, math.min(#cands, MAX_TRIES) do
        local t = cands[i].tag
        if select_node(t) then
            os.execute("sleep 2")
            local ok, bytes = deep_check()
            if ok then return t, bytes end
            bad[t] = os.time()
        end
    end
    select_node("proxy-auto")
    return nil
end

local function back_to_auto()
    if not select_node("proxy-auto") then return end
    os.execute("sleep 1")
    local s2 = snapshot()
    if s2 and s2.active and quarantined(s2.active) then
        -- the auto group still prefers a node that recently failed: stay on the good one
        select_node(pinned)
        pinned_ts = os.time()
    else
        pinned, st.pinned = nil, ""
        act("срок закрепления вышел, возврат к автовыбору узла")
    end
end

local function cycle()
    local snap = snapshot()
    if not snap then return end                      -- core restarting / Clash API down
    if snap.active == nil or snap.active == "direct" or snap.active == "proxy-auto" then return end
    if pinned and snap.sel == "proxy-auto" then pinned, st.pinned = nil, "" end   -- config reloaded: the pin is gone

    st.node = snap.active
    local ok, bytes = deep_check()
    if not ok then
        os.execute("sleep " .. RETRY)
        ok, bytes = deep_check()
    end
    st.ts, st.ok, st.bytes = os.time(), ok and "1" or "0", bytes

    if ok then
        -- recovered: a failure note would stay in the panel next to the green check for 15 minutes
        if action_failed then st.action, st.action_ts, action_failed = "", 0, false end
        if pinned and os.time() - pinned_ts >= COOLDOWN then back_to_auto() end
        save()
        return
    end

    bad[snap.active] = os.time()
    if not snap.members or #snap.members < 2 then
        act("проверка не пройдена, переключаться некуда (один узел): " .. snap.active, true)
        save()
        return
    end
    local to, to_bytes = rotate(snap)
    if to then
        pinned, pinned_ts, st.pinned, st.node = to, os.time(), to, to
        st.ts, st.ok, st.bytes = os.time(), "1", to_bytes
        act("проверка не пройдена на " .. snap.active .. ", переключено на " .. to)
    else
        act("проверка не пройдена на " .. snap.active .. ", другой рабочий узел не найден", true)
    end
    save()
end

local function main()
    os.execute("sleep 60")                           -- let the core and the first urltest round settle
    while true do
        cycle()
        os.execute("sleep " .. INTERVAL)
    end
end

if not WATCHDOG_TEST then main() end
