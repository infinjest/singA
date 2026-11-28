-- src/lib--singbox-common.lua  →  /usr/lib/singbox/common.lua
-- Helpers shared by rpcd, the watchdog and the node probe: shell, Clash API, pid files, key=value files.
local M = {}

local CLASH_SEC_FILE = "/var/run/singbox_clash.sec"
local CLASH_URL      = "http://127.0.0.1:9090"

-- os.execute returns a number on Lua 5.1 and a boolean (true, "exit", 0) on 5.2+
function M.exec_ok(r) return r == 0 or r == true end

-- Whole file as a string, nil when it cannot be opened
function M.read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local d = f:read("*a") or ""
    f:close()
    return d
end

function M.file_exists(path)
    local f = io.open(path, "r")
    if f then f:close() return true end
    return false
end

-- Subscription node list of a subscription section, as the updater leaves it: the tmpfs copy of the last
-- run first, then the flash cache. Returns the file content and its path, nil when there is none.
M.SUB_CACHE_DIR = "/etc/sing-box/sub_cache"
function M.sub_cache(sec)
    for _, path in ipairs({ "/var/run/singbox_sub_" .. sec .. ".json", M.SUB_CACHE_DIR .. "/" .. sec .. ".json" }) do
        local d = M.read_file(path)
        if d then return d, path end
    end
    return nil
end

function M.shq(s) return "'" .. (tostring(s):gsub("'", "'\\''")) .. "'" end

function M.sh_out(cmd)
    local p = io.popen(cmd)
    if not p then return "" end
    local o = p:read("*a") or ""
    p:close()
    return o
end

function M.log(tag, msg)
    os.execute("logger -t " .. tag .. " " .. M.shq(msg))
end

function M.uci_main(key)
    return require("uci").cursor():get("singbox", "main", key)
end

-- Members of a UCI list kept in `main` as a set: { [entry] = true } (a lone string option works too)
function M.uci_set_of(cursor, opt)
    local set = {}
    local raw = cursor:get("singbox", "main", opt)
    if type(raw) == "table" then
        for _, v in ipairs(raw) do set[v] = true end
    elseif type(raw) == "string" and raw ~= "" then
        set[raw] = true
    end
    return set
end

-- ── Clash API (127.0.0.1:9090) ──────────────────────────────────────────────
function M.clash_secret()
    local s = M.uci_main("clash_secret")
    if s and s ~= "" then return s end
    local v = M.read_file(CLASH_SEC_FILE)
    return v and (v:gsub("%s+", "")) or ""
end

function M.clash_get(path)
    local body = M.sh_out("curl -s --max-time 4 -H " .. M.shq("Authorization: Bearer " .. M.clash_secret())
        .. " " .. M.shq(CLASH_URL .. path) .. " 2>/dev/null")
    if body == "" then return nil end
    local json = require "luci.jsonc"
    local ok, data = pcall(json.parse, body)
    return ok and data or nil
end

-- Moves a selector (PUT /proxies/<group>) to `tag`; true on HTTP 204
function M.clash_select(group, tag)
    local json = require "luci.jsonc"
    local code = M.sh_out("curl -s -o /dev/null -w '%{http_code}' --max-time 4 -X PUT -H "
        .. M.shq("Authorization: Bearer " .. M.clash_secret()) .. " -d " .. M.shq(json.stringify({ name = tag }))
        .. " " .. CLASH_URL .. "/proxies/" .. group .. " 2>/dev/null")
    return code == "204"
end

-- Newest successful urltest result of a proxy entry ({delay=ms, time=iso}) or nil. The core drops the
-- history of a node whose test failed, so "no entry" means "no passing test".
function M.last_history(p)
    local h = type(p) == "table" and p.history
    if type(h) == "table" and #h > 0 then
        local e = h[#h]
        if type(e) == "table" and tonumber(e.delay) and tonumber(e.delay) > 0 then return e end
    end
    return nil
end

-- ── processes and state files ───────────────────────────────────────────────
-- pid stored in a lock file; true when that process is alive
function M.pid_file_alive(path)
    local lf = io.open(path, "r")
    if not lf then return false end
    local pid = lf:read("*n"); lf:close()
    if not pid then return false end
    return M.exec_ok(os.execute("kill -0 " .. math.floor(pid) .. " >/dev/null 2>&1"))
end

-- pid of THIS process: /proc/self/stat opened by us is our own (a child shell would report its own)
function M.own_pid()
    local f = io.open("/proc/self/stat", "r")
    if not f then return nil end
    local l = f:read("*l") or ""; f:close()
    return l:match("^(%d+)")
end

-- "key=value" lines → table (keys may contain "_"); nil when the file does not exist
function M.read_kv(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local t = {}
    for line in f:lines() do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then t[k] = v end
    end
    f:close()
    return t
end

-- Removes the ANSI escape sequences sing-box writes even when stdout is not a TTY (colour, cursor
-- show/hide, erase-line) and the carriage returns left behind by redraws. Matches the general CSI
-- grammar (ESC '[' + parameter bytes + a final letter), not just the colour "...m" form.
function M.strip_ansi(s)
    s = s:gsub("\27%[[%d;:<=>?]*%a", "")
    return (s:gsub("\r", ""))
end

return M
