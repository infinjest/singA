#!/usr/bin/lua
local json = require "luci.jsonc"
local uci  = require "uci".cursor()
package.path = package.path .. ";/usr/lib/singbox/?.lua"
local validate = require "validate"
local C        = require "common"
local clash_get, last_history, read_kv = C.clash_get, C.last_history, C.read_kv


local method = arg[1]
local action = arg[2]

if method == "list" then
    print('{"status":{},"get_config":{},"add_node":{"node":"table"},"del_node":{"section":"string"},"edit_node":{"section":"string","node":"table"},"set_settings":{"settings":"table"},"add_rule":{"rule":"table"},"del_rule":{"section":"string"},"set_sub_cron":{"schedule":"string"},"toggle_sub_node":{"subscription":"string","tag":"string","enabled":"string"},"toggle_all_sub_nodes":{"enabled":"string"},"toggle_sub_dedicated":{"subscription":"string","tag":"string","dedicated":"string"},"add_host":{"host":"table"},"import_hosts":{"text":"string"},"del_host":{"section":"string"},"add_subscription":{"label":"string","url":"string"},"update_sub":{"section":"string"},"apply":{},"update_rules":{},"check_connectivity":{},"get_running_config":{},"get_log":{},"get_active_node":{},"get_node_health":{},"get_stats":{},"node_probe_start":{},"node_probe_status":{},"core_update_check":{"variant":"string"},"core_update_start":{"variant":"string"},"core_update_status":{}}')
    os.exit(0)
end

if method ~= "call" then os.exit(1) end

local input = io.read("*a")
local req   = (input and input ~= "") and json.parse(input) or {}

local function respond(data)
    print(json.stringify(data))
    os.exit(0)
end

-- Quotes, backslashes and control characters never go into a UCI value (it is later read by shell scripts)
local function uci_safe(v) return (tostring(v):gsub("['\"\\\n\r\t]", "")) end
local function host_safe(v) return (tostring(v):gsub("['\"\\]", "")) end

local function core_running() return C.exec_ok(os.execute("pidof sing-box >/dev/null 2>&1")) end

-- mtime (epoch seconds, as text) of a file; "" when unknown
local function file_mtime(path)
    local p = io.popen("date -r '" .. path .. "' +%s 2>/dev/null")
    if not p then return "" end
    local out = (p:read("*l") or ""):gsub("%s+$", "")
    p:close()
    return out
end

-- Hysteria2 node fields (port hopping, obfuscation). partial=true (edit_node):
-- only the fields actually present in `node` are checked, the rest stay as in UCI.
local function check_hy2_fields(node, partial)
    local function present(k) return node[k] ~= nil end
    local ok, err
    if present("password") or not partial then
        ok, err = validate.secret(node.password, "пароль (auth)")
        if not ok then return false, err end
    end
    ok, err = validate.host_opt(node.sni, "SNI")
    if not ok then return false, err end
    ok, err = validate.one_of(node.insecure, validate.FLAG, "insecure")
    if not ok then return false, err end
    if present("obfs_password") and node.obfs_password ~= "" then
        ok, err = validate.secret(node.obfs_password, "пароль obfs")
        if not ok then return false, err end
    end
    if present("server_port") and tostring(node.server_port) ~= "" then
        ok, err = validate.port(node.server_port)
        if not ok then return false, "Порт: " .. err end
    end
    if present("server_ports") then
        ok, err = validate.port_list(node.server_ports)
        if not ok then return false, "Port hopping: " .. err end
    end
    if present("obfs") then
        ok, err = validate.hy2_obfs(node.obfs)
        if not ok then return false, err end
    end
    local obfs = node.obfs
    if obfs and obfs ~= "" then
        local pw_missing = (not partial and (node.obfs_password == nil or node.obfs_password == ""))
            or (present("obfs_password") and node.obfs_password == "")
        if pw_missing then return false, "Не указан пароль obfs для " .. tostring(obfs) end
    end
    ok, err = validate.gecko_sizes(node.obfs_min_packet_size, node.obfs_max_packet_size)
    if not ok then return false, "Gecko: " .. err end
    return true
end

-- Value of a node field: from the request, else (edit_node) the one already in UCI.
local function eff(node, section, k)
    if node[k] ~= nil then return tostring(node[k]) end
    if section then return uci:get("singbox", section, k) or "" end
    return ""
end

-- Node fields a request may write to UCI (the type of an existing node cannot be changed by edit_node)
local NODE_FIELDS = {}
for k in ([[tag server server_port uuid security sni pbk sid
    private_key peer_public_key local_address jc jmin jmax s1 s2 s3 s4 pre_shared_key h1 h2 h3 h4
    i1 i2 i3 i4 i5 mtu
    header_protection_key content_padding_addition random_trailers disable_cookies
    rekey_after_time rekey_timeout reject_after_time keepalive_timeout max_handshake_attempts persistent_keepalive
    password obfs obfs_password obfs_min_packet_size obfs_max_packet_size insecure server_ports
    username quic extra_headers
    transport path thost mode flow encryption vhttp enabled dedicated]]):gmatch("%S+") do NODE_FIELDS[k] = true end

local LAST_POOL_NODE_MSG = "Нельзя назначить выделенным последний узел общего пула: сначала нужен ещё хотя бы один обычный узел"

local NODE_TYPES = { vless = true, hysteria2 = true, amneziawg = true, wireguard = true, masque = true, naive = true }
local VLESS_SECURITY  = { [""] = true, none = true, tls = true, reality = true }
local VLESS_TRANSPORT = { [""] = true, none = true, tcp = true, raw = true, ws = true, http = true,
                          httpupgrade = true, grpc = true, xhttp = true }
local VLESS_FLOW = { [""] = true, ["xtls-rprx-vision"] = true, ["xtls-rprx-vision-udp443"] = true }
local MASQUE_VHTTP = { auto = true, h3 = true, h2 = true }
local VLESS_XHTTP_MODE = { auto = true, ["packet-up"] = true, ["stream-up"] = true, ["stream-one"] = true }

-- AmneziaWG 3.x (core sing-box-lx >= 1.14.0-lx.32): padding and timing values are a
-- number or a "from-to" range (bytes / seconds / attempts)
local AWG3_RANGE_KEYS = { "content_padding_addition", "rekey_after_time", "rekey_timeout",
                         "reject_after_time", "keepalive_timeout", "max_handshake_attempts" }

-- Checks for every node type. section=nil → add_node (all required fields must be present),
-- otherwise edit_node. A value that sing-box rejects at `sing-box check` would block rebuilding
-- the whole config, so it is better refused here, with a readable message.
local function check_node_fields(node, section)
    local ntype = section and uci:get("singbox", section, "type") or node.type
    if not NODE_TYPES[ntype] then return false, "Неизвестный тип узла: " .. tostring(ntype) end
    local ok, err

    -- every value must be a scalar; free-text fields are checked for length and control characters
    for k, v in pairs(node) do
        if type(v) == "table" then return false, "Некорректное значение поля " .. tostring(k) end
    end
    if node.tag ~= nil or not section then
        ok, err = validate.label(node.tag, "тег")
        if not ok then return false, "Тег: " .. err end
    end
    if node.enabled ~= nil then
        ok, err = validate.one_of(node.enabled, validate.FLAG, "enabled")
        if not ok then return false, err end
    end
    if node.dedicated ~= nil then
        ok, err = validate.one_of(node.dedicated, validate.FLAG, "dedicated")
        if not ok then return false, err end
    end
    if node.server ~= nil or not section then
        ok, err = validate.node_host(node.server)
        if not ok then return false, "Сервер: " .. err end
    end
    if node.server_port ~= nil and tostring(node.server_port) ~= "" then
        ok, err = validate.port(node.server_port)
        if not ok then return false, "Порт: " .. err end
    end

    if ntype == "vless" then
        if eff(node, section, "uuid") == "" then return false, "Не указан UUID" end
        local sec = eff(node, section, "security")
        if not VLESS_SECURITY[sec] then return false, 'Неизвестный security "' .. sec .. '" (none, tls, reality)' end
        if sec == "reality" and eff(node, section, "pbk") == "" then
            return false, "Для reality нужен публичный ключ (pbk)"
        end
        local tr = eff(node, section, "transport")
        if not VLESS_TRANSPORT[tr] then
            return false, 'Транспорт "' .. tr .. '" не поддерживается (tcp, ws, grpc, xhttp, http, httpupgrade)'
        end
        local fl = eff(node, section, "flow")
        if not VLESS_FLOW[fl] then return false, 'Неизвестный flow "' .. fl .. '"' end
        ok, err = validate.vless_encryption(eff(node, section, "encryption"))
        if not ok then return false, "encryption: " .. err end
        -- the remaining VLESS fields are checked as submitted (a value already stored is not re-judged on an edit)
        if node.uuid ~= nil or not section then
            ok, err = validate.vless_id(node.uuid)
            if not ok then return false, err end
        end
        ok, err = validate.host_opt(node.sni, "SNI");           if not ok then return false, err end
        ok, err = validate.host_opt(node.thost, "Host");        if not ok then return false, err end
        ok, err = validate.path(node.path);                     if not ok then return false, err end
        ok, err = validate.short_id(node.sid);                  if not ok then return false, err end
        ok, err = validate.one_of(node.mode, VLESS_XHTTP_MODE, "mode"); if not ok then return false, err end
        if node.pbk ~= nil and node.pbk ~= "" then
            ok, err = validate.reality_key(node.pbk)
            if not ok then return false, err end
        end
    elseif ntype == "naive" then
        -- NaiveProxy: login and password are optional (a server may be open), the TLS server name defaults to
        -- the host; "quic" selects HTTP/3. extra_headers is the percent-encoded "Name: value" CRLF list.
        for _, k in ipairs({ "username", "password" }) do
            if node[k] ~= nil and node[k] ~= "" then
                ok, err = validate.secret(node[k], k == "username" and "логин" or "пароль")
                if not ok then return false, err end
            end
        end
        ok, err = validate.host_opt(node.sni, "SNI");                                if not ok then return false, err end
        ok, err = validate.one_of(node.quic, validate.FLAG, "quic");                 if not ok then return false, err end
        ok, err = validate.extra_headers(node.extra_headers);                        if not ok then return false, err end
    elseif ntype == "amneziawg" or ntype == "wireguard" then
        local function key(k, label, required)
            local v = eff(node, section, k)
            if v == "" then
                if required then return false, "Не указан " .. label end
                return true
            end
            local kok, kerr = validate.wg_key(v)
            if not kok then return false, label .. ": " .. kerr end
            return true
        end
        ok, err = key("private_key", "приватный ключ", true);        if not ok then return false, err end
        ok, err = key("peer_public_key", "публичный ключ сервера", true); if not ok then return false, err end
        ok, err = key("pre_shared_key", "pre-shared key", false);    if not ok then return false, err end
        ok, err = validate.ip_cidr_list(eff(node, section, "local_address"))
        if not ok then return false, "Локальный адрес: " .. err end
        ok, err = validate.uint(eff(node, section, "mtu"), 576, 65535)
        if not ok then return false, "MTU: " .. err end
        for _, k in ipairs({ "jc", "jmin", "jmax", "s1", "s2", "s3", "s4" }) do
            ok, err = validate.uint(eff(node, section, k))
            if not ok then return false, k:upper() .. ": " .. err end
        end
        for _, k in ipairs({ "h1", "h2", "h3", "h4" }) do
            ok, err = validate.awg_h(eff(node, section, k))
            if not ok then return false, k:upper() .. ": " .. err end
        end
        -- AmneziaWG 3.x
        local hpk = eff(node, section, "header_protection_key")
        ok, err = validate.awg_hpk(hpk)
        if not ok then return false, "Header protection key: " .. err end
        if hpk ~= "" then
            -- the header cipher takes its nonce from the junk padding of each message kind
            for _, k in ipairs({ "s1", "s2", "s3", "s4" }) do
                if (tonumber(eff(node, section, k)) or 0) < 12 then
                    return false, "При header_protection_key каждый из S1–S4 должен быть не меньше 12 (" .. k:upper() .. " меньше)"
                end
            end
        end
        for _, k in ipairs(AWG3_RANGE_KEYS) do
            ok, err = validate.awg_h(eff(node, section, k))
            if not ok then return false, k .. ": " .. err end
        end
        ok, err = validate.awg_h(eff(node, section, "persistent_keepalive"), 65535)
        if not ok then return false, "PersistentKeepalive: " .. err end
        for _, k in ipairs({ "i1", "i2", "i3", "i4", "i5" }) do
            ok, err = validate.cps(node[k])
            if not ok then return false, k:upper() .. ": " .. err end
        end
        for _, k in ipairs({ "random_trailers", "disable_cookies" }) do
            ok, err = validate.one_of(node[k], { ["1"] = true, on = true, ["true"] = true, yes = true, ["0"] = true }, k)
            if not ok then return false, err end
        end
    elseif ntype == "masque" then
        -- Cloudflare WARP over MASQUE (core sing-box-lx >= 1.14.0-lx.32). Keys are base64 DER, not 32-byte
        -- WireGuard keys: private_key = our EC key, peer_public_key = the endpoint's public key.
        local function mkey(k, label)
            local v = eff(node, section, k)
            if v == "" then return false, "Не указан " .. label end
            local kok, kerr = validate.masque_key(v)
            if not kok then return false, label .. ": " .. kerr end
            return true
        end
        ok, err = mkey("private_key", "приватный ключ");              if not ok then return false, err end
        ok, err = mkey("peer_public_key", "публичный ключ endpoint'а"); if not ok then return false, err end
        local addrs = eff(node, section, "local_address")
        if not addrs:find("%S") then return false, "Не указан локальный адрес (IPv4 и/или IPv6 внутри туннеля)" end
        ok, err = validate.ip_cidr_list(addrs)
        if not ok then return false, "Локальный адрес: " .. err end
        ok, err = validate.uint(eff(node, section, "mtu"), 576, 16000)
        if not ok then return false, "MTU: " .. err end
        ok, err = validate.host_opt(node.sni, "SNI"); if not ok then return false, err end
        ok, err = validate.one_of(node.vhttp, MASQUE_VHTTP, "vhttp"); if not ok then return false, err end
    end
    return true
end

-- "<subscription>|<tag>" entries of a UCI list in `main`: sub_disabled (nodes the user switched off),
-- sub_dedicated (nodes flagged "dedicated")
local function sub_off_set() return C.uci_set_of(uci, "sub_disabled") end
local function sub_ded_set() return C.uci_set_of(uci, "sub_dedicated") end

-- A name from a request reduced to what a UCI section name / shell argument may contain
local function safe_name(v) return (tostring(v or ""):gsub("[^%w_%-]", "")) end

-- The subscription node a request points at ({ subscription, tag }): section name and tag, or an error
-- reply (a subscription that does not exist, an empty or oversized tag)
local function sub_node_ref(req)
    local sec, tag = safe_name(req.subscription), tostring(req.tag or "")
    if sec == "" or tag == "" or #tag > 512 or uci:get("singbox", sec) ~= "subscription" then
        respond({ error = "Subscription or node not found" })
    end
    return sec, tag
end

-- Write a set back as a sorted UCI list (an empty one removes the option)
local function sub_list_save(opt, set)
    local list = {}
    for k in pairs(set) do table.insert(list, k) end
    table.sort(list)
    if #list > 0 then uci:set("singbox", "main", opt, list) else uci:delete("singbox", "main", opt) end
end

-- Subscription nodes read from the cache (the updater's tmpfs copy first, then the flash one)
local function sub_cache_nodes(sec)
    local content = C.sub_cache(sec)
    local nodes = content and json.parse(content)
    return type(nodes) == "table" and nodes or {}
end

-- Size of the general pool (what proxy / proxy-auto / Watchdog work with): enabled nodes that are not
-- flagged dedicated. `except_section` / `except_sub` (a "<subscription>|<tag>" key) are left out, to
-- ask "how many would stay if this node were flagged".
local function general_pool_size(except_section, except_sub)
    local n = 0
    local sub_off, sub_ded = sub_off_set(), sub_ded_set()
    uci:foreach("singbox", "node", function(s)
        if not (s.tag and s.type and s.server) or s.enabled == "0" or s.dedicated == "1" then return end
        if s[".name"] == except_section then return end
        n = n + 1
    end)
    uci:foreach("singbox", "subscription", function(sub)
        local sec = sub[".name"]
        for _, node in ipairs(sub_cache_nodes(sec)) do
            local key = sec .. "|" .. tostring(node.tag or "")
            if node.tag and node.type and node.server and not sub_off[key] and not sub_ded[key] and key ~= except_sub then
                n = n + 1
            end
        end
    end)
    return n
end

local function urlenc(s)
    return (tostring(s):gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", c:byte()) end))
end

-- Node probe (singbox-node-probe): state file written by the scanner, pid lock while it runs
local PROBE_STATE = "/var/run/singbox_probe.json"
local PROBE_LOCK  = "/var/run/singbox-node-probe.lock"

local function read_probe_state()
    local d = C.read_file(PROBE_STATE)
    local t = d and json.parse(d)
    return type(t) == "table" and t or nil
end

-- Rule databases (update-rules.sh): state file + pid lock
local RULES_STATE = "/var/run/singbox-rules.state"
local RULES_LOCK  = "/var/run/singbox-rules.lock"

-- Core version for the header. Asking the binary starts a whole Go process (a burst of tens of MB of RSS on
-- a router that is short of RAM) and the panel polls `status` every few seconds, so the answer is cached in
-- tmpfs and asked again only when the binary changes (size + mtime: core update, rollback, reinstall).
-- Without `stat` the binary is simply asked every time, as before.
local CORE_BIN       = "/usr/bin/sing-box"
local CORE_VER_CACHE = "/var/run/singbox_core_ver"

local function core_version()
    local sig = (C.sh_out("stat -c '%s %Y' " .. CORE_BIN .. " 2>/dev/null"):gsub("%s+$", ""))
    local cached = sig ~= "" and C.read_file(CORE_VER_CACHE)
    if cached then
        local csig, cver = cached:match("^([^\n]*)\n([^\n]+)")
        if csig == sig then return cver end
    end
    local ver = (C.sh_out(CORE_BIN .. " version 2>/dev/null | head -n1"):gsub("%s+$", ""))
    ver = ver:match("sing%-box version (.+)") or ver
    if ver ~= "" and sig ~= "" then
        local f = io.open(CORE_VER_CACHE, "w")
        if f then f:write(sig, "\n", ver, "\n"); f:close() end
    end
    return ver
end

if action == "status" then
    local running = core_running()
    local sub_updating = C.pid_file_alive("/var/run/singbox-sub.lock")
    local sb_ver = core_version()
    -- Database date (mode 2: geosite-ru.srs, mode 3: ru-blocked.srs); mode 1 has no databases.
    -- (Mode 2 has a second file, geoip-ru.srs, refreshed by the same script at the same time.)
    -- RuNF = runetfreedom, the source of both.
    local route_mode_now = uci:get("singbox", "main", "route_mode") or "2"
    local db_mtime, db_label = "", ""
    local db_file = (route_mode_now == "2" and "/etc/sing-box/geosite-ru.srs")
                 or (route_mode_now == "3" and "/etc/sing-box/ru-blocked.srs") or nil
    if db_file then
        db_label = "Базы RuNF"
        db_mtime = file_mtime(db_file)
    end
    -- outcome of the last subscription update (written by singbox-sub-updater when it finishes)
    local sub_result
    local rf = io.open("/var/run/singbox-sub.result", "r")
    if rf then
        sub_result = {}
        for line in rf:lines() do
            local k, v = line:match("^(%w+)=(%d+)$")
            if k then sub_result[k] = tonumber(v) end
        end
        rf:close()
    end
    -- manual / cron update of the rule databases (update-rules.sh): "running" is written by the
    -- update_rules method before the script starts, the script itself keeps a pid lock and writes
    -- ok/error when it finishes. A "running" state whose process is gone (and older than 20 s)
    -- is reported as an error, never as "updating forever".
    local db_updating, db_result = false, ""
    do
        local rs = read_kv(RULES_STATE)
        if rs then
            if rs.state == "running" then
                db_updating = C.pid_file_alive(RULES_LOCK) or (os.time() - (tonumber(rs.ts) or 0) < 20)
                if not db_updating then db_result = "error" end
            elseif rs.state == "ok" or rs.state == "error" then
                db_result = rs.state
            end
        end
    end
    -- the core variant the panel keeps updating (lean / full, see singbox-core-update)
    local core_variant = uci:get("singbox", "main", "core_variant") == "full" and "full" or "lean"
    respond({ running = running, sub_updating = sub_updating, sub_result = sub_result, sb_version = sb_ver, core_variant = core_variant, db_mtime = db_mtime, db_label = db_label,
              db_updating = db_updating, db_result = db_result })

elseif action == "get_config" then
    local cfg = { main = {}, nodes = {}, custom_rules = {}, hosts = {}, subscriptions = {}, sub_nodes = {} }
    uci:foreach("singbox", "main",         function(s) cfg.main = s end)
    uci:foreach("singbox", "node",         function(s) cfg.nodes[s[".name"]] = s end)
    uci:foreach("singbox", "custom_rule",  function(s) cfg.custom_rules[s[".name"]] = s end)
    uci:foreach("singbox", "hosts_entry",  function(s) cfg.hosts[s[".name"]] = s end)
    local sub_off, sub_ded = sub_off_set(), sub_ded_set()
    uci:foreach("singbox", "subscription", function(sub)
        local sec = sub[".name"]
        cfg.subscriptions[sec] = sub
        local content, used_path = C.sub_cache(sec)
        if not content then return end
        -- last update time = mtime of the cache file (the updater rewrites the tmpfs copy on every successful run)
        sub._updated = tonumber(file_mtime(used_path):match("%d+"))
        local nodes = json.parse(content)
        if type(nodes) ~= "table" then return end
        for _, n in ipairs(nodes) do
            n._subscription = sec
            n._sub_label    = sub.label or sec
            if sub_off[sec .. "|" .. tostring(n.tag or "")] then n._sub_off = "1" end
            if sub_ded[sec .. "|" .. tostring(n.tag or "")] then n._sub_ded = "1" end
            table.insert(cfg.sub_nodes, n)
        end
    end)
    -- schedule of subscription auto-update: the crontab line is the source of truth
    cfg.sub_cron = "disable"
    local cf = io.open("/etc/crontabs/root", "r")
    if cf then
        for line in cf:lines() do
            if line:find("singbox-sub-updater", 1, true) then
                cfg.sub_cron = line:match("^%s*(%S+%s+%S+%s+%S+%s+%S+%s+%S+)%s") or "disable"
                break
            end
        end
        cf:close()
    end
    respond(cfg)

elseif action == "add_subscription" then
    if not req.label or not req.url then respond({ error = "Missing label or url" }) end
    local ok, err = validate.label(req.label, "имя подписки")
    if not ok then respond({ error = err }) end
    ok, err = validate.url(req.url)
    if not ok then respond({ error = err }) end
    local sname = uci:add("singbox", "subscription")
    uci:set("singbox", sname, "label",   req.label)
    uci:set("singbox", sname, "url",     req.url)
    uci:set("singbox", sname, "enabled", "1")
    uci:save("singbox")
    respond({ status = "ok", section = sname })

elseif action == "add_rule" then
    if type(req.rule) ~= "table" or not req.rule.outbound then respond({ error = "Invalid rule data" }) end
    if req.rule.outbound ~= "proxy" and req.rule.outbound ~= "direct" and req.rule.outbound ~= "dedicated"
       and req.rule.outbound ~= "reject" then
        respond({ error = "outbound must be 'proxy', 'direct', 'dedicated' or 'reject'" })
    end
    for _, k in ipairs({ "source", "domain", "ip", "protocol" }) do
        if req.rule[k] ~= nil and type(req.rule[k]) ~= "string" then respond({ error = "Некорректное поле: " .. k }) end
    end
    for k, limit in pairs({ source = 2048, domain = 4096, ip = 2048 }) do
        local ok, err = validate.max_len(req.rule[k], limit, k)
        if not ok then respond({ error = err }) end
    end
    if req.rule.domain then
        local ok, err = validate.domain_list(req.rule.domain)
        if not ok then respond({ error = "Домен: " .. err }) end
    end
    if req.rule.source then
        local ok, err = validate.source_list(req.rule.source)
        if not ok then respond({ error = "Источник: " .. err }) end
    end
    if req.rule.protocol ~= nil and req.rule.protocol ~= "" and req.rule.protocol ~= "bittorrent" then
        respond({ error = "Протокол: допустимо только bittorrent" })
    end
    if req.rule.ip then
        local ok, err = validate.ip_cidr_list(req.rule.ip)
        if not ok then respond({ error = "IP назначения: " .. err }) end
    end
    -- Download any missing geosite:<category> rule-sets (sing-box .srs format).
    -- Source: runetfreedom/russia-v2ray-rules-dat (release branch) only; there is no fallback.
    if req.rule.domain then
        os.execute("mkdir -p /etc/sing-box/rule-sets")
        for cat in tostring(req.rule.domain):gmatch("geosite:([%w%-%_%.]+)") do
            local safe_cat = cat:gsub("[^%w%-%_%.]", "")
            local dest = "/etc/sing-box/rule-sets/geosite-" .. safe_cat .. ".srs"
            if not C.file_exists(dest) then
                local tmp = dest .. ".tmp"
                local url = "https://raw.githubusercontent.com/runetfreedom/russia-v2ray-rules-dat/release/sing-box/rule-set-geosite/geosite-" .. safe_cat .. ".srs"
                -- Same approach as update-rules.sh: source ports 57321-57325 bypass tproxy (direct),
                -- 57330-57334 go through the current proxy node. Plain wget goes through tproxy and times out.
                local function fetch(lp)
                    return C.exec_ok(os.execute("curl -fsL --local-port " .. lp .. " --connect-timeout 8 --max-time 15 -o '" .. tmp .. "' '" .. url .. "' 2>/dev/null"))
                end
                if not fetch("57321-57325") then fetch("57330-57334") end
                -- valid .srs starts with the magic bytes "SRS"
                local tf = io.open(tmp, "rb")
                local magic = tf and tf:read(3) or nil
                if tf then tf:close() end
                local got = (magic == "SRS")
                if not got then os.execute("rm -f '" .. tmp .. "'") end
                if got then
                    os.execute("mv '" .. tmp .. "' '" .. dest .. "'")
                else
                    respond({ error = "Не удалось скачать geosite:" .. safe_cat .. " (категории нет или GitHub недоступен)" })
                end
            end
        end
    end
    local allowed = { source = true, domain = true, ip = true, outbound = true, protocol = true }
    local sname = uci:add("singbox", "custom_rule")
    for k, v in pairs(req.rule) do
        if allowed[k] and v ~= "" then
            uci:set("singbox", sname, k, uci_safe(v))
        end
    end
    uci:save("singbox")
    respond({ status = "ok", section = sname })

elseif action == "del_rule" then
    if not req.section then respond({ error = "Missing section" }) end
    local sec_type = uci:get("singbox", req.section)
    if sec_type ~= "custom_rule" then respond({ error = "Invalid section type" }) end
    uci:delete("singbox", req.section)
    uci:save("singbox")
    respond({ status = "ok" })

elseif action == "del_node" then
    if not req.section then respond({ error = "Missing section" }) end
    local sec_type = uci:get("singbox", req.section)
    if sec_type ~= "node" and sec_type ~= "subscription" then
        respond({ error = "Invalid section type" })
    end
    if sec_type == "subscription" then
        -- Subscription-derived nodes only ever live in the tmpfs/sub_cache JSON
        -- cache below, never as their own "node" UCI sections, so there is
        -- nothing further to hunt down in UCI here.
        os.remove("/var/run/singbox_sub_" .. req.section .. ".json")
        os.remove(C.SUB_CACHE_DIR .. "/" .. req.section .. ".json")
        -- forget the "switched off" and "dedicated" marks of this subscription's nodes
        local prefix = req.section .. "|"
        for _, opt in ipairs({ "sub_disabled", "sub_dedicated" }) do
            local keep = {}
            for k in pairs(C.uci_set_of(uci, opt)) do
                if k:sub(1, #prefix) ~= prefix then keep[k] = true end
            end
            sub_list_save(opt, keep)
        end
    end
    uci:delete("singbox", req.section)
    uci:save("singbox")
    respond({ status = "ok" })

elseif action == "add_node" then
    if type(req.node) ~= "table" or not req.node.type or not req.node.tag then respond({ error = "Invalid or missing node data" }) end
    do
        local ok, err = check_node_fields(req.node, nil)
        if not ok then respond({ error = err }) end
    end
    if req.node.type == "hysteria2" then
        local ok, err = check_hy2_fields(req.node, false)
        if not ok then respond({ error = err }) end
    end
    -- "dedicated" takes a node out of the general pool: the last node of the pool cannot be flagged
    -- (proxy / proxy-auto / Watchdog would be left without nodes)
    if tostring(req.node.dedicated) == "1" and req.node.enabled ~= "0" and general_pool_size(nil, nil) < 1 then
        respond({ error = LAST_POOL_NODE_MSG })
    end
    local sname = uci:add("singbox", "node")
    for k, v in pairs(req.node) do
        if NODE_FIELDS[k] or k == "type" then
            local safe = uci_safe(v)
            if safe ~= "" then uci:set("singbox", sname, k, safe) end
        end
    end
    uci:save("singbox")
    respond({ status = "ok", section = sname })

elseif action == "edit_node" then
    if not req.section then respond({ error = "Missing section" }) end
    local sec_type = uci:get("singbox", req.section)
    if sec_type ~= "node" then respond({ error = "Invalid section type" }) end
    if type(req.node) ~= "table" then respond({ error = "Invalid node data" }) end
    do
        local ok, err = check_node_fields(req.node, req.section)
        if not ok then respond({ error = err }) end
    end
    if uci:get("singbox", req.section, "type") == "hysteria2" then
        local ok, err = check_hy2_fields(req.node, true)
        if not ok then respond({ error = err }) end
    end
    -- a node that is already off does not count; flagging an enabled, general-pool node must leave another one behind
    if tostring(req.node.dedicated) == "1" and uci:get("singbox", req.section, "dedicated") ~= "1"
       and uci:get("singbox", req.section, "enabled") ~= "0" and req.node.enabled ~= "0"
       and general_pool_size(req.section, nil) < 1 then
        respond({ error = LAST_POOL_NODE_MSG })
    end
    for k, v in pairs(req.node) do
        if NODE_FIELDS[k] then
            local safe = uci_safe(v)
            if safe == "" then
                uci:delete("singbox", req.section, k)
            else
                uci:set("singbox", req.section, k, safe)
            end
        end
    end
    uci:save("singbox")
    respond({ status = "ok" })

elseif action == "set_settings" then
    local allowed = { enabled=true, route_mode=true, custom_dns=true, local_dns=true, cron_schedule=true, dns_remote_detour=true, block_dot=true,
                      node_mode=true, watchdog=true, gomemlimit=true, log_level=true }
    if type(req.settings) ~= "table" then respond({ error = "Invalid settings" }) end
    for k, set in pairs({ enabled = validate.FLAG, block_dot = validate.FLAG, watchdog = validate.FLAG,
                          route_mode = { ["1"] = true, ["2"] = true, ["3"] = true },
                          dns_remote_detour = { direct = true, proxy = true },
                          node_mode = { least_test = true, failover = true, round_robin = true },
                          log_level = validate.LOG_LEVELS }) do
        local v = req.settings[k]
        if v ~= nil then
            local ok, err = validate.one_of(tostring(v), set, k)
            if not ok or tostring(v) == "" then respond({ error = err or (k .. ": пустое значение") }) end
        end
    end
    if req.settings.custom_dns then
        local ok, err = validate.dns_addr_list(req.settings.custom_dns)
        if not ok then respond({ error = "Upstream DNS: " .. err }) end
    end
    if req.settings.local_dns then
        local ok, err = validate.dns_addr_list(req.settings.local_dns)
        if not ok then respond({ error = "Local DNS: " .. err }) end
    end
    -- GOMEMLIMIT in MiB; 0 = off (the init script ignores anything below 32)
    if req.settings.gomemlimit ~= nil then
        local g = tostring(req.settings.gomemlimit)
        local n = g:match("^%d+$") and tonumber(g)
        if not n or (n ~= 0 and (n < 32 or n > 16384)) then
            respond({ error = "GOMEMLIMIT: 0 (выключено) или от 32 до 16384 МиБ" })
        end
        req.settings.gomemlimit = tostring(n)   -- "075" -> "75"
    end
    if req.settings.cron_schedule then
        local ok, err = validate.cron(req.settings.cron_schedule)
        if not ok then respond({ error = "Cron: " .. err }) end
    end
    local old_mode = uci:get("singbox", "main", "route_mode") or "2"
    local new_mode = req.settings.route_mode
    for k, v in pairs(req.settings) do
        if allowed[k] then uci:set("singbox", "main", k, tostring(v)) end
    end
    uci:save("singbox")

    -- cron line of the rule-database update ("disable" = no line); only when the request carries a schedule:
    -- settings that apply on their own (log level, node selection, Watchdog) leave cron alone
    if req.settings.cron_schedule then
        local cron = uci:get("singbox", "main", "cron_schedule") or "0 4 * * 1"
        local safe_cron = cron:gsub("[^%d%*/,%- ]", "")
        os.execute("mkdir -p /etc/crontabs && touch /etc/crontabs/root")
        -- (grep exits 1 when nothing is left, so the steps are chained with ";" and not "&&")
        local cmd = "grep -v 'update-rules.sh' /etc/crontabs/root > /etc/crontabs/root.tmp;"
        if cron ~= "disable" and safe_cron ~= "" then
            cmd = cmd .. " echo '" .. safe_cron .. " /etc/sing-box/update-rules.sh >/dev/null 2>&1' >> /etc/crontabs/root.tmp;"
        end
        os.execute(cmd .. " mv /etc/crontabs/root.tmp /etc/crontabs/root")
        os.execute("/etc/init.d/cron restart 2>/dev/null")
    end

    if new_mode and tostring(new_mode) ~= old_mode then
        -- same state file as the update_rules method, so the panel's database pill shows the update
        local rf = io.open(RULES_STATE, "w")
        if rf then rf:write("state=running\nts=", os.time(), "\n"); rf:close() end
        os.execute("(/etc/sing-box/update-rules.sh) </dev/null >/dev/null 2>&1 &")
    end
    respond({ status = "ok" })

elseif action == "set_sub_cron" then
    local sched = tostring(req.schedule or "disable"):gsub("^%s+", ""):gsub("%s+$", "")
    local ok, err = validate.cron(sched)
    if not ok then respond({ error = "Cron: " .. err }) end
    os.execute("mkdir -p /etc/crontabs && touch /etc/crontabs/root")
    local kept = {}
    local cf = io.open("/etc/crontabs/root", "r")
    if cf then
        for line in cf:lines() do
            if not line:find("singbox-sub-updater", 1, true) then table.insert(kept, line) end
        end
        cf:close()
    end
    if sched ~= "disable" then
        -- the updater reloads sing-box itself when the nodes changed (and the service is enabled)
        table.insert(kept, sched .. " /usr/sbin/singbox-sub-updater >/dev/null 2>&1")
    end
    local wf = io.open("/etc/crontabs/root.tmp", "w")
    if not wf then respond({ error = "Не удалось записать crontab" }) end
    wf:write(table.concat(kept, "\n"), #kept > 0 and "\n" or "")
    wf:close()
    os.execute("mv /etc/crontabs/root.tmp /etc/crontabs/root && /etc/init.d/cron restart >/dev/null 2>&1")
    respond({ status = "ok" })

elseif action == "add_host" then
    local h = req.host
    if type(h) ~= "table" or type(h.domain) ~= "string" or type(h.ip) ~= "string" or h.domain == "" or h.ip == "" then
        respond({ error = "Укажите домен и IP" })
    end
    if h.domain:find("[,%s]") or h.domain:find("^geosite:") then respond({ error = "Домен: нужен один домен без пробелов" }) end
    do
        local ok, err = validate.domain_list(h.domain)
        if not ok then respond({ error = "Домен: " .. err }) end
    end
    if h.ip:find("[/,%s]") then respond({ error = "IP: нужен один адрес без маски" }) end
    do
        local ok, err = validate.ip_cidr_list(h.ip)
        if not ok then respond({ error = "IP: " .. err }) end
    end
    local sname = uci:add("singbox", "hosts_entry")
    uci:set("singbox", sname, "domain", host_safe(h.domain))
    uci:set("singbox", sname, "ip", host_safe(h.ip))
    uci:save("singbox")
    respond({ status = "ok", section = sname })

elseif action == "import_hosts" then
    -- hosts-file syntax: "<IP> <name> [<name>...]", "#" starts a comment. Valid pairs are added, duplicates
    -- and invalid lines are skipped and reported (a stock hosts file has "localhost" lines that are not
    -- valid names here, so one bad line must not fail the whole file).
    local text = req.text
    if type(text) ~= "string" or text:match("^%s*$") then respond({ error = "Файл пустой" }) end
    if #text > 262144 then respond({ error = "Файл больше 256 КБ" }) end
    text = text:gsub("^\239\187\191", "")
    local have = {}
    local count = 0
    uci:foreach("singbox", "hosts_entry", function(h)
        have[(h.domain or "") .. "|" .. (h.ip or "")] = true
        count = count + 1
    end)
    local added, dup, bad, errs, lineno = 0, 0, 0, {}, 0
    local function reject(msg)
        bad = bad + 1
        if #errs < 5 then errs[#errs + 1] = "строка " .. lineno .. ": " .. msg end
    end
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        lineno = lineno + 1
        line = line:gsub("\r", ""):gsub("#.*$", "")
        local toks = {}
        for t in line:gmatch("%S+") do toks[#toks + 1] = t end
        if #toks > 0 then
            local ip = toks[1]
            local ip_ok, ip_err = true, nil
            if #toks < 2 then
                ip_ok, ip_err = false, "нет имени после адреса"
            elseif ip:find("[/,]") then
                ip_ok, ip_err = false, "адрес без маски: " .. ip
            else
                ip_ok, ip_err = validate.ip_cidr_list(ip)
            end
            if not ip_ok then
                reject(ip_err or "некорректный адрес")
            else
                for i = 2, #toks do
                    local d = toks[i]
                    local d_ok, d_err = true, nil
                    if d:find("^geosite:") then d_ok, d_err = false, "geosite: здесь не поддерживается"
                    else d_ok, d_err = validate.domain_list(d) end
                    if not d_ok then
                        reject(d_err)
                    elseif have[d .. "|" .. ip] then
                        dup = dup + 1
                    elseif count >= 2000 then
                        respond({ error = "Слишком много записей (максимум 2000)" })
                    else
                        local sname = uci:add("singbox", "hosts_entry")
                        uci:set("singbox", sname, "domain", host_safe(d))
                        uci:set("singbox", sname, "ip", host_safe(ip))
                        have[d .. "|" .. ip] = true
                        count = count + 1
                        added = added + 1
                    end
                end
            end
        end
    end
    if added == 0 and bad > 0 and dup == 0 then
        respond({ error = "Нет подходящих записей. " .. table.concat(errs, "; ") })
    end
    uci:save("singbox")
    respond({ status = "ok", added = added, duplicates = dup, invalid = bad, errors = errs })

elseif action == "del_host" then
    if not req.section then respond({ error = "Missing section" }) end
    if uci:get("singbox", req.section) ~= "hosts_entry" then respond({ error = "Invalid section type" }) end
    uci:delete("singbox", req.section)
    uci:save("singbox")
    respond({ status = "ok" })

elseif action == "get_active_node" then
    -- One /proxies call: the "proxy" selector, the general pool's urltest (proxy-auto) and the "dedicated"
    -- urltest, with the test history of each node.
    local all = clash_get("/proxies")
    local px  = type(all) == "table" and all.proxies
    local proxy = type(px) == "table" and px.proxy
    if type(proxy) ~= "table" or not proxy.now then respond({ error = "Clash API недоступен" }) end
    local function group(name)
        local g = px[name]
        return (type(g) == "table" and type(g.all) == "table") and g or nil
    end
    -- `auto` = the node is probed by urltest, so "no passing test" means something. An entry the Clash API
    -- does not list (or lists without a history, e.g. a WireGuard/AmneziaWG endpoint) is "unknown", never
    -- "failing": no amber pill for a node we cannot judge.
    local function delay_of(tag, out)
        local info = px[tag]
        if type(info) ~= "table" or info.history == nil then return false end
        local h = last_history(info)
        if h then out.delay = tonumber(h.delay); out.time = h.time end
        return true
    end
    local auto_g = group("proxy-auto")
    local now = proxy.now
    if now == "proxy-auto" and auto_g and auto_g.now then now = auto_g.now end
    local out = { node = now, auto = auto_g ~= nil, now = os.time() }
    if out.auto and now ~= "direct" and not delay_of(now, out) then out.auto = false end
    -- the dedicated group (always urltest): the node it currently prefers and that node's last passing test
    local ded_g = group("dedicated")
    if ded_g then
        local dn = ded_g.now or ded_g.all[1]
        if dn then
            out.ded = { node = dn }
            delay_of(dn, out.ded)
        end
    end
    respond(out)

elseif action == "get_node_health" then
    -- One /proxies call; keys are the original node tags (the compiler's "node_N_"/"sub_N_" prefix cut off).
    -- Both urltest groups are read: proxy-auto (general pool) and dedicated (the dedicated nodes).
    local all = clash_get("/proxies")
    local px  = type(all) == "table" and all.proxies
    local function members(name)
        local g = type(px) == "table" and px[name]
        return (type(g) == "table" and type(g.all) == "table") and g.all or nil
    end
    local auto_m, ded_m = members("proxy-auto"), members("dedicated")
    if not auto_m and not ded_m then respond({ auto = false, nodes = {} }) end
    local nodes, ded = {}, {}
    local function collect(list, is_ded)
        for _, tag in ipairs(list or {}) do
            local key = tostring(tag):gsub("^node_%d+_", "")
            key = key:gsub("^sub_%d+_", "")
            local p = px[tag]
            if type(p) == "table" and p.history ~= nil then   -- not listed / no history field: unknown, left out
                local h = last_history(p)
                nodes[key] = h and { delay = tonumber(h.delay), time = h.time } or { fail = true }
                if is_ded then ded[key] = true end
            end
        end
    end
    collect(auto_m, false)
    collect(ded_m, true)
    local out = { auto = auto_m ~= nil, nodes = nodes, now = os.time() }
    if next(ded) then out.dedicated = ded end
    respond(out)

elseif action == "get_stats" then
    local function slurp(path) return C.read_file(path) or "" end
    local mi = slurp("/proc/meminfo")
    local avail = tonumber(mi:match("MemAvailable:%s*(%d+)"))
    if not avail then   -- kernels without MemAvailable
        local free = tonumber(mi:match("MemFree:%s*(%d+)"))
        if free then
            avail = free + (tonumber(mi:match("Buffers:%s*(%d+)")) or 0) + (tonumber(mi:match("\nCached:%s*(%d+)")) or 0)
        end
    end
    local rss
    local pf = io.popen("pidof sing-box 2>/dev/null")
    if pf then
        local pid = (pf:read("*l") or ""):match("^(%d+)")
        pf:close()
        if pid then rss = tonumber(slurp("/proc/" .. pid .. "/status"):match("VmRSS:%s*(%d+)")) end
    end
    respond({
        mem_total_kb = tonumber(mi:match("MemTotal:%s*(%d+)")), mem_avail_kb = avail,
        sb_rss_kb = rss, wd = read_kv("/var/run/singbox_watchdog.state"), now = os.time()
    })

elseif action == "update_rules" then
    -- manual update of the rule databases (the same script cron runs); it reloads sing-box
    -- itself when it is running. Progress: status.db_updating / status.db_result.
    if C.pid_file_alive(RULES_LOCK) then respond({ status = "running" }) end
    local f = io.open(RULES_STATE, "w")
    if f then f:write("state=running\nts=", os.time(), "\n"); f:close() end
    os.execute("(/etc/sing-box/update-rules.sh) </dev/null >/dev/null 2>&1 &")
    respond({ status = "ok" })

elseif action == "check_connectivity" then
    -- Through the ACTIVE node: source ports 57330-57334 are routed to "proxy" by the compiler.
    -- A plain request from the router would go direct in mode 3 and say nothing about the node.
    local p = io.popen("curl -s -o /dev/null -w '%{http_code}' --local-port 57330-57334 "
        .. "--connect-timeout 5 --max-time 8 http://cp.cloudflare.com/generate_204 2>/dev/null")
    local code = p and (p:read("*l") or "") or ""
    if p then p:close() end
    respond({ reachable = (code == "204"), http_code = (code ~= "" and code ~= "000") and code or "нет ответа",
              target = "cp.cloudflare.com" })

elseif action == "node_probe_start" then
    if not core_running() then respond({ error = "Прокси не запущен" }) end
    if not C.file_exists("/usr/sbin/singbox-node-probe") then respond({ error = "singbox-node-probe не установлен — запустите install.sh" }) end
    local st = read_probe_state()
    if st and st.state == "running" and C.pid_file_alive(PROBE_LOCK) then respond({ status = "ok", already = true }) end
    -- "running" is written here so the panel never reads the previous scan's "done" while the
    -- script is still starting; the previous per-node results stay until the scan replaces them
    st = st or {}
    st.state, st.done, st.total, st.msg, st.ts = "running", 0, 0, "", os.time()
    local f = io.open(PROBE_STATE, "w")
    if f then f:write(json.stringify(st)); f:close() end
    os.execute("(/usr/sbin/singbox-node-probe run) </dev/null >/dev/null 2>&1 &")
    respond({ status = "ok" })

elseif action == "node_probe_status" then
    local st = read_probe_state()
    if not st then respond({ state = "idle" }) end
    -- a scan whose process is gone (killed, router under memory pressure) must not look "running" forever
    if st.state == "running" and not C.pid_file_alive(PROBE_LOCK) and os.time() - (tonumber(st.ts) or 0) > 20 then
        st.state, st.msg = "error", "Проверка прервана"
    end
    st.now = os.time()
    respond(st)

elseif action == "core_update_check" then
    local p = io.popen("/usr/sbin/singbox-core-update check " .. (req.variant == "full" and "full" or "lean") .. " 2>/dev/null")
    local out = p and p:read("*a") or ""
    if p then p:close() end
    local d = json.parse(out)
    if type(d) ~= "table" then respond({ error = "Не удалось получить версию (GitHub недоступен?)" }) end
    respond(d)

elseif action == "core_update_start" then
    if not C.file_exists("/usr/sbin/singbox-core-update") then respond({ error = "singbox-core-update не установлен — запустите install.sh" }) end
    -- "running" is written here so the panel never reads the previous run's result while the
    -- script is still starting; the script then takes its own lock and keeps the file current
    local f = io.open("/var/run/singbox-core-update.status", "w")
    if f then f:write("state=running\nstep=Запуск\nmsg=\n"); f:close() end
    os.execute("(/usr/sbin/singbox-core-update run " .. (req.variant == "full" and "full" or "lean") .. ") </dev/null >/dev/null 2>&1 &")
    respond({ status = "ok" })

elseif action == "core_update_status" then
    respond(read_kv("/var/run/singbox-core-update.status") or { state = "idle" })

elseif action == "get_running_config" then
    local data = C.read_file("/var/run/sing-box_running.json")
    if not data then respond({ error = "Config not found — apply first" }) end
    respond({ config = data })

elseif action == "get_log" then
    -- singbox-logtail keeps /var/run/sing-box_log.txt as a ring buffer of sing-box's own output; until it
    -- has seen a line (service just started) fall back to logread, which still carries the ANSI codes
    local lines = C.read_file("/var/run/sing-box_log.txt") or ""
    if lines == "" then
        local pf = io.popen("logread -e sing-box 2>/dev/null | tail -50")
        if pf then lines = C.strip_ansi(pf:read("*a") or ""); pf:close() end
    end
    respond({ log = lines })

elseif action == "update_sub" then
    local safe_sec = safe_name(req.section)
    local sec = (safe_sec ~= "") and (" " .. safe_sec) or ""
    os.remove("/var/run/singbox-sub.result")  -- so the UI never shows the outcome of a previous run
    os.execute("/usr/sbin/singbox-sub-updater" .. sec .. " </dev/null >/dev/null 2>&1 &")
    respond({ status = "processing" })

elseif action == "toggle_sub_node" then
    -- Subscription nodes have no UCI section (they are re-created from the cache on every update), so "off"
    -- is remembered as "<subscription>|<tag>" in the main.sub_disabled list; the compiler skips them.
    local sec, tag = sub_node_ref(req)
    if not validate.FLAG[tostring(req.enabled)] then respond({ error = "enabled: ожидается 0 или 1" }) end
    local set, key = sub_off_set(), sec .. "|" .. tag
    set[key] = (tostring(req.enabled) == "0") or nil
    sub_list_save("sub_disabled", set)
    uci:save("singbox")
    respond({ status = "ok" })

elseif action == "toggle_all_sub_nodes" then
    -- "Enable / disable all" for the nodes of every subscription in one call (the plain nodes are edited one by one)
    if not validate.FLAG[tostring(req.enabled)] then respond({ error = "enabled: ожидается 0 или 1" }) end
    local set = sub_off_set()
    if tostring(req.enabled) == "1" then
        set = {}
    else
        uci:foreach("singbox", "subscription", function(s)
            for _, n in ipairs(sub_cache_nodes(s[".name"])) do
                if type(n) == "table" and n.tag then set[s[".name"] .. "|" .. n.tag] = true end
            end
        end)
    end
    sub_list_save("sub_disabled", set)
    uci:save("singbox")
    respond({ status = "ok" })

elseif action == "toggle_sub_dedicated" then
    -- Same pattern as toggle_sub_node: the flag is the entry "<subscription>|<tag>" in main.sub_dedicated.
    local sec, tag = sub_node_ref(req)
    if not validate.FLAG[tostring(req.dedicated)] then respond({ error = "dedicated: ожидается 0 или 1" }) end
    local key = sec .. "|" .. tag
    local set = sub_ded_set()
    -- obsolete entries: marks of subscriptions that no longer exist are dropped on every write
    for k in pairs(set) do
        local ksec = k:match("^([^|]*)|")
        if not ksec or uci:get("singbox", ksec) ~= "subscription" then set[k] = nil end
    end
    set[key] = nil
    if tostring(req.dedicated) == "1" then
        local off = sub_off_set()
        if not off[key] and general_pool_size(nil, key) < 1 then
            respond({ error = LAST_POOL_NODE_MSG })
        end
        set[key] = true
    end
    sub_list_save("sub_dedicated", set)
    uci:save("singbox")
    respond({ status = "ok" })

elseif action == "apply" then
    uci:commit("singbox")
    local enabled = uci:get("singbox", "main", "enabled") or "0"
    if enabled ~= "1" then
        -- disabled: the changes are only saved. A service that is not running is left alone (no stop /
        -- cleanup churn on every edit); a running one is stopped (this is the "off" of the header dot)
        if core_running() then os.execute("/etc/init.d/sing-box stop") end
        respond({ status = "ok" })
    else
        local res = os.execute("/etc/init.d/sing-box reload")
        -- Flush DNS cache: without this, domain_suffix rules won't apply to
        -- already-cached resolutions (the packet would go out on the old IP,
        -- bypassing the rule)
        os.execute("/etc/init.d/dnsmasq restart >/dev/null 2>&1")
        if C.exec_ok(res) then respond({ status = "ok" }) else respond({ error = "Reload failed" }) end
    end

else
    respond({ error = "Unknown action: " .. tostring(action) })
end