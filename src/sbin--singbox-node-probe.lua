#!/usr/bin/lua
-- singbox-node-probe — country check of every node, one node at a time
-- (panel: the "Seen as" column of the nodes table; started by rpcd node_probe_start).
--
-- Reaching a node without touching LAN traffic: the compiler adds a SOCKS inbound 127.0.0.1:57340 routed
-- to its own selector "probe" (all nodes). This script moves that selector through the Clash API and
-- sends its requests through the inbound (curl -x socks5h://...). The "proxy" selector is not moved
-- for the node path.
--
-- Two measurements per node:
--   * node path (r.code): where THAT NODE exits; always through the probe inbound, whatever route_mode is.
--   * client path (r.cl): the same test sent the way a LAN client's traffic goes (a plain request from
--     the router is marked by the nft output chain and follows tproxy and route.rules) with THAT NODE
--     selected in "proxy", i.e. what a client sees on 2ip.io when this node is active.
--     In route_mode 3 only RKN-blocked resources use a node, so this service exits outside the node
--     there (RU) for every node - that is the real result, not a probe error.
--     It needs the node in the "proxy" selector (2+ nodes with the Watchdog on); the selection is moved
--     node by node during the scan (LAN traffic follows it) and put back afterwards. Without the selector
--     only the active node gets a client-path result (st.lan).
--
-- Geo: ONE service for the whole scan (2ip.io, else ipinfo.io), chosen by whether it answers for the
-- router itself. The router's IP/ASN and every exit IP/ASN thus come from the same service in the same
-- format. Each request is retried; one failed request leaves only its own cell empty.
--
-- Result: /var/run/singbox_probe.json (tmpfs), rewritten after every node (the panel shows progress).
-- One scan at a time (pid lock).

package.path = package.path .. ";/usr/lib/singbox/?.lua"
local json = require "luci.jsonc"
local C    = require "common"

local STATE = "/var/run/singbox_probe.json"
local LOCK  = "/var/run/singbox-node-probe.lock"
local SOCKS = "socks5h://127.0.0.1:57340"      -- PROBE_PORT in the compiler
local TRIES       = 3                            -- attempts per request that may fail
local GEO_SERVICES = {
    { name = "2ip.io",    url = "https://api.2ip.io/" },
    { name = "ipinfo.io", url = "https://ipinfo.io/json" },
}

local shq, sh_out = C.shq, C.sh_out
local function log(msg) C.log("singbox-node-probe", msg) end
local function pause(s) os.execute("sleep " .. s) end

-- ── requests ───────────────────────────────────────────────────────────────
-- via = "node": through the probe inbound; "direct": from the router itself, source ports 57321-57325
-- bypass tproxy (the update-rules.sh convention); "lan": a plain request from the router, which the nft
-- output chain sends through tproxy and route.rules like the traffic of a LAN client
local function fetch(url, via, max)
    local cmd = "curl -s -f -L --connect-timeout 5 --max-time " .. (max or 9) .. " "
    if via == "direct" then cmd = cmd .. "--local-port 57321-57325 "
    elseif via == "node" then cmd = cmd .. "-x " .. SOCKS .. " " end
    return sh_out(cmd .. shq(url) .. " 2>/dev/null")
end

-- ── parsing (format-agnostic) ──────────────────────────────────────────────
-- AS number (digits) out of whatever a service puts there: 12389, "12389", "AS12389",
-- "AS12389 Rostelecom", { id = 12389 }, { asn = "AS12389", name = "..." }. nil when there is none.
local function extract_asn(v, depth)
    depth = depth or 0
    local t = type(v)
    if t == "number" then
        return (v >= 0 and v == math.floor(v)) and string.format("%d", v) or nil
    elseif t == "string" then
        local n = v:match("^%s*[Aa][Ss][Nn]?%s*:?%s*(%d+)") or v:match("^%s*(%d+)%s*$")
        return n and (n:gsub("^0+(%d)", "%1")) or nil
    elseif t == "table" and depth < 2 then
        for _, k in ipairs({ "asn", "id", "number", "as", "autonomous_system_number" }) do
            local n = extract_asn(v[k], depth + 1)
            if n then return n end
        end
    end
    return nil
end

local function asn_of(d)
    for _, k in ipairs({ "asn", "as", "org", "autonomous_system" }) do
        local n = extract_asn(d[k])
        if n then return n end
    end
    return nil
end

-- ISO 3166-1 alpha-2 code ("DE") from a record, or nil: 2ip.io has it in "code" ("country" is a name there),
-- ipinfo.io in "country"
local function iso_of(d)
    for _, k in ipairs({ "country_code", "code", "countryCode", "country_iso", "country" }) do
        local v = d[k]
        if type(v) == "string" and v:match("^%a%a$") then return v:upper() end
    end
    return nil
end

-- Answer of either geo service → { code = "DE" (ISO), country = name|nil, ip, asn = "24940"|nil, src }
local function parse_geo(body, src)
    local d = json.parse(body)
    if type(d) ~= "table" then return nil end
    local code = iso_of(d)
    if not code then return nil end
    local g = { code = code, asn = asn_of(d), src = src }
    if type(d.ip) == "string" then g.ip = d.ip end
    -- a full country name (not the ISO code, which ipinfo.io puts into "country")
    for _, k in ipairs({ "country_name", "country" }) do
        if type(d[k]) == "string" and #d[k] > 2 then g.country = d[k]; break end
    end
    return g
end

-- ── geo (single service) ───────────────────────────────────────────────────
local geo_service = GEO_SERVICES[1]
local geo_token = C.uci_main("geo_token")

local function geo_url(svc)
    if svc.name == "2ip.io" and geo_token and geo_token:match("^[%w%-_%.]+$") then
        return svc.url .. "?token=" .. geo_token
    end
    return svc.url
end

-- Retried: a transient failure must not blank a cell
local function geo(via, svc)
    svc = svc or geo_service
    for attempt = 1, TRIES do
        local g = parse_geo(fetch(geo_url(svc), via), svc.name)
        if g then return g end
        if attempt < TRIES then pause(1) end
    end
    return nil
end

-- Picks the service for the whole scan: the first one that answers for the router itself
local function choose_service()
    for _, svc in ipairs(GEO_SERVICES) do
        local g = geo("direct", svc)
        if g then geo_service = svc; return g end
    end
    return nil
end

-- ── state ──────────────────────────────────────────────────────────────────
local st = { state = "running", done = 0, total = 0, msg = "", ts = os.time(), nodes = {} }

local function save()
    st.ts = os.time()
    local f = io.open(STATE .. ".tmp", "w")
    if not f then return end
    f:write(json.stringify(st))
    f:close()
    os.rename(STATE .. ".tmp", STATE)
end

local function fail(msg)
    st.state, st.msg = "error", msg
    save()
    log(msg)
end

local function acquire()
    if C.pid_file_alive(LOCK) then return false end
    local wf = io.open(LOCK, "w")
    if wf then wf:write(C.own_pid() or tostring(os.time())); wf:close() end
    return true
end

-- ── scan ───────────────────────────────────────────────────────────────────
local PINNED_BEFORE = nil            -- the "proxy" selection to put back if the scan dies halfway

local function scan()
    local grp = C.clash_get("/proxies/probe")
    if type(grp) ~= "table" or type(grp.all) ~= "table" or #grp.all == 0 then
        return fail("В работающем конфиге нет probe-выхода: остановите и снова запустите ядро (точка в плашке sing-box)")
    end

    -- results of the previous scan stay until a node is checked again (the panel keeps showing them)
    local prev = {}
    local old = json.parse(C.read_file(STATE) or "")
    if type(old) == "table" and type(old.nodes) == "table" then prev = old.nodes end

    local keys = {}
    for i, full in ipairs(grp.all) do
        keys[i] = tostring(full):gsub("^node_%d+_", ""):gsub("^sub_%d+_", "")
    end
    local keep = {}
    for _, k in ipairs(keys) do keep[k] = prev[k] end
    st.nodes, st.total, st.done = keep, #keys, 0
    save()

    -- where the router itself is (direct); also picks the geo service of the whole scan
    local home = choose_service()
    st.home = home and { code = home.code, country = home.country, asn = home.asn, ip = home.ip, src = home.src } or nil
    st.mode = C.uci_main("route_mode") or "2"
    save()

    local function client_test()
        local g = geo("lan")
        if not g then return nil end
        return { code = g.code, country = g.country, ip = g.ip, asn = g.asn, src = g.src }
    end

    -- can every node be selected in the "proxy" selector (the one the LAN traffic follows)?
    local px = C.clash_get("/proxies/proxy")
    local pinnable, before = {}, nil
    if type(px) == "table" and type(px.all) == "table" and type(px.now) == "string" then
        for _, t in ipairs(px.all) do pinnable[t] = true end
        before = px.now
    end
    PINNED_BEFORE = before
    -- Dedicated nodes are not members of "proxy", so one node (grp.all[1]) says nothing about whether the
    -- selector can be steered: look for ANY node it offers.
    local any_pinnable = false
    for _, t in ipairs(grp.all) do
        if pinnable[t] then any_pinnable = true; break end
    end
    -- dedicated nodes have no client path (LAN traffic reaches them only through rules): the cell shows
    -- the node's own egress
    local dedicated = {}
    local dg = C.clash_get("/proxies/dedicated")
    if type(dg) == "table" and type(dg.all) == "table" then
        for _, t in ipairs(dg.all) do dedicated[t] = true end
    end
    if not before or not any_pinnable then
        st.lan = client_test()          -- only the node that is active now
        before = nil
    else
        st.lan = nil
    end
    save()

    for i, full in ipairs(grp.all) do
        local r = { ts = os.time() }
        if dedicated[full] then r.ded = true end
        if before and pinnable[full] and C.clash_select("proxy", full) then
            pause(2)                                  -- the client path follows the selected node
            r.cl = client_test()
        end
        r.ok = false
        if C.clash_select("probe", full) then
            pause(1)                                  -- let the selector settle before the first connection
            local g = geo("node")
            if g then
                r.ok, r.code, r.country, r.ip, r.asn, r.src = true, g.code, g.country, g.ip, g.asn, g.src
            end
        end
        st.nodes[keys[i]] = r
        st.done = i
        save()
    end
    if before then C.clash_select("proxy", before); PINNED_BEFORE = nil end   -- LAN traffic goes back to what it followed
    st.state = "done"
    save()
end

local function main()
    if not acquire() then os.exit(0) end
    local ok, err = pcall(scan)
    if not ok then
        if PINNED_BEFORE then C.clash_select("proxy", PINNED_BEFORE) end
        fail("Проверка прервана: " .. tostring(err):sub(1, 120))
    end
    os.remove(LOCK)
end

-- tests load the file with PROBE_TEST set and get the pure functions
if PROBE_TEST then
    return { extract_asn = extract_asn, asn_of = asn_of, iso_of = iso_of, parse_geo = parse_geo }
end
main()
