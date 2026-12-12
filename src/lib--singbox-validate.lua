-- src/lib--singbox-validate.lua  →  /usr/lib/singbox/validate.lua
-- Validation shared by rpcd (before anything is written) and the compiler (defense in depth: the panel
-- is not the only possible writer of UCI). Every validator returns true, or false + a message.
local M = {}

local VALID_DNS_SCHEMES = { udp=true, tcp=true, tls=true, https=true }

local function is_ipv4(s)
    local a,b,c,d = s:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then return false end
    for _, o in ipairs({a,b,c,d}) do
        local n = tonumber(o)
        if not n or n > 255 then return false end
    end
    return true
end

local function is_ipv6(s)
    return s:find(":") ~= nil and s:match("^[%x:]+$") ~= nil
end

local function is_hostname(s)
    if not s:match("^[%w%-%.]+$") or not s:match("%.%a%a+$") then return false end
    for label in s:gmatch("[^%.]+") do
        if #label == 0 or #label > 63 or label:match("^%-") or label:match("%-$") then return false end
    end
    return true
end

-- scheme://host[:port][/path], or a bare host/IP → { scheme, host, port, path }.
-- port is already coerced to a number. On error: nil, message.
function M.parse_dns_addr(addr)
    if not addr or addr == "" then return nil, "не указан адрес сервера" end
    local scheme, rest = addr:match("^(%a[%a%d]*)://(.+)$")
    if not scheme then scheme = "udp"; rest = addr end
    if not VALID_DNS_SCHEMES[scheme:lower()] then
        return nil, 'неизвестная схема "' .. scheme .. '" (udp/tcp/tls/https)'
    end
    local hostport, path = rest:match("^([^/]*)(/.*)$")
    if not hostport then hostport = rest end
    local host, port
    local v6, v6rest = hostport:match("^%[([^%]]+)%](.*)$")
    if v6 then
        host = v6; port = v6rest:match("^:(%d+)$")
        if not is_ipv6(host) then return nil, '"' .. host .. '" не похож на IPv6' end
    elseif select(2, hostport:gsub(":", "")) == 1 then
        host, port = hostport:match("^([^:]+):(%d+)$")
        if not host then return nil, "порт после \":\" должен быть числом" end
    elseif select(2, hostport:gsub(":", "")) > 1 then
        return nil, "IPv6 без скобок — оберните в [ ]"
    else
        host = hostport
    end
    if not host or host == "" then return nil, "не указан адрес сервера" end
    if not (is_ipv4(host) or is_hostname(host) or is_ipv6(host)) then
        return nil, '"' .. host .. '" не похоже на IP или домен'
    end
    if port then
        local p = tonumber(port)
        if not p or p < 1 or p > 65535 then return nil, "порт " .. port .. " вне диапазона 1-65535" end
        port = p
    end
    return { scheme = scheme:lower(), host = host, port = port, path = path }
end

function M.dns_addr(addr)
    if not addr or addr == "" then return true end
    local parsed, err = M.parse_dns_addr(addr)
    if not parsed then return false, err end
    return true
end

-- Domain list, including geosite:<category>
function M.domain_list(v)
    if not v or v == "" then return true end
    for item in v:gmatch("[^,%s]+") do
        if item:match("^geosite:") then
            if not item:match("^geosite:[%w%-%_%.]+$") then
                return false, 'некорректное имя категории в "' .. item .. '"'
            end
        elseif not is_hostname(item) then
            return false, '"' .. item .. '" не похоже на домен (и не geosite:<категория>)'
        end
    end
    return true
end

-- IP/CIDR list
function M.ip_cidr_list(v)
    if not v or v == "" then return true end
    for item in v:gmatch("[^,%s]+") do
        local addr, prefix = item:match("^([^/]+)/?(%d*)$")
        if not addr then return false, '"' .. item .. '" не похоже на IP/CIDR' end
        local is4 = is_ipv4(addr)
        if not is4 and not is_ipv6(addr) then return false, '"' .. addr .. '" не похоже на IP' end
        if prefix ~= "" then
            local p, max = tonumber(prefix), (is4 and 32 or 128)
            if not p or p > max then return false, '"' .. item .. '" — маска вне диапазона 0-' .. max end
        end
    end
    return true
end

-- Strict IPv6 check for the route-rule source field: hex groups of 1-4 digits, at most one "::",
-- 8 groups when there is no "::". (is_ipv6 above is deliberately loose and stays as it is.)
local function is_ipv6_strict(s)
    if not s:match("^[%x:]+$") or not s:find(":", 1, true) then return false end
    if s:find(":::", 1, true) then return false end
    local _, dc = s:gsub("::", "")
    if dc > 1 then return false end
    local groups = 0
    for g in s:gmatch("[^:]+") do
        if #g > 4 then return false end
        groups = groups + 1
    end
    if dc == 1 then return groups <= 7 end
    if s:sub(1, 1) == ":" or s:sub(-1) == ":" then return false end
    return groups == 8
end

-- "80" or "1000-2000" after the colon of a source entry. Returns port, port_to (nil for a single port),
-- or nil + message.
local function parse_port_spec(spec, entry)
    local a, b = spec:match("^(%d+)%-(%d+)$")
    if not a then a = spec:match("^(%d+)$") end
    if not a then
        return nil, '"' .. entry .. '": порт должен быть числом или диапазоном (80 или 1000-2000)'
    end
    local pa, pb = tonumber(a), b and tonumber(b)
    if pa < 1 or pa > 65535 or (pb and (pb < 1 or pb > 65535)) then
        return nil, '"' .. entry .. '": порт вне диапазона 1-65535'
    end
    if pb and pa > pb then return nil, '"' .. entry .. '": начало диапазона портов больше конца' end
    return pa, pb
end

-- One source entry (no spaces, no commas). Forms:
--   IP | IP/mask | IPv6 | IPv6/mask      address only (IPv6 without brackets never carries a port)
--   IP:port | IP:from-to                 IPv4 with a source port / port range
--   [IPv6]:port | [IPv6]:from-to         IPv6 with a port: brackets are mandatory
--   :port | :from-to                     any address
-- Returns { addr = "<ip>[/mask]" or nil, port = n or nil, port_to = n or nil }, or nil + message.
local function parse_source_entry(tok)
    if tok:sub(1, 1) == "[" then
        local v6, rest = tok:match("^%[([^%]]*)%](.*)$")
        if not v6 then return nil, '"' .. tok .. '": нет закрывающей скобки ]' end
        if not is_ipv6_strict(v6) then return nil, '"' .. tok .. '": в скобках должен быть IPv6-адрес' end
        if rest == "" then
            return nil, '"' .. tok .. '": после [IPv6] нужен порт ([адрес]:порт); адрес без порта пишется без скобок'
        end
        local spec = rest:match("^:(.*)$")
        if not spec then return nil, '"' .. tok .. '": после ] ожидается :порт' end
        local pa, pb = parse_port_spec(spec, tok)
        if not pa then return nil, pb end
        return { addr = v6, port = pa, port_to = pb }
    end
    local _, ncolon = tok:gsub(":", "")
    if ncolon <= 1 then
        local host, spec = tok:match("^([^:]*):(.*)$")
        if not host then host = tok end
        if host == "" then                       -- ":port" - any address
            local pa, pb = parse_port_spec(spec or "", tok)
            if not pa then return nil, pb end
            return { port = pa, port_to = pb }
        end
        local ip, mask = host:match("^([^/]*)/(.*)$")
        if not ip then ip = host end
        if not is_ipv4(ip) then return nil, '"' .. tok .. '": не похоже на IPv4-адрес' end
        if mask then
            if not mask:match("^%d+$") or tonumber(mask) > 32 then
                return nil, '"' .. tok .. '": маска вне диапазона 0-32'
            end
            if spec then return nil, '"' .. tok .. '": маска и порт в одной записи не поддерживаются' end
        end
        if spec then
            local pa, pb = parse_port_spec(spec, tok)
            if not pa then return nil, pb end
            return { addr = ip, port = pa, port_to = pb }
        end
        return { addr = host }
    end
    -- two or more colons without brackets: an IPv6 address (optionally /mask), never a port
    local ip, mask = tok:match("^([^/]*)/(.*)$")
    if not ip then ip = tok end
    if not is_ipv6_strict(ip) then
        return nil, '"' .. tok .. '": не похоже на IPv6-адрес (IPv6 с портом пишется в скобках: [адрес]:порт)'
    end
    if mask and (not mask:match("^%d+$") or tonumber(mask) > 128) then
        return nil, '"' .. tok .. '": маска вне диапазона 0-128'
    end
    return { addr = tok }
end

-- Route-rule source field: entries separated by commas and/or spaces. An empty field is fine (= any
-- source); an empty entry between commas ("a,,b", a trailing comma) is not. Returns the list of parsed
-- entries (see parse_source_entry) or nil + message. The compiler uses this too.
function M.parse_source_list(v)
    local s = tostring(v or ""):match("^%s*(.-)%s*$")
    if s == "" then return {} end
    local out = {}
    for chunk in (s .. ","):gmatch("([^,]*),") do
        chunk = chunk:match("^%s*(.-)%s*$")
        if chunk == "" then return nil, "пустая запись в списке (лишняя запятая)" end
        for tok in chunk:gmatch("%S+") do
            local e, err = parse_source_entry(tok)
            if not e then return nil, err end
            out[#out + 1] = e
        end
    end
    return out
end

function M.source_list(v)
    local list, err = M.parse_source_list(v)
    if not list then return false, err end
    return true
end

-- Single TCP/UDP port: "443". On error: false, message.
function M.port(v)
    local s = tostring(v or "")
    if not s:match("^%d+$") then return false, '"' .. s .. '" не похоже на порт' end
    local p = tonumber(s)
    if p < 1 or p > 65535 then return false, "порт " .. s .. " вне диапазона 1-65535" end
    return true
end

-- A DNS group is ONE string, addresses separated by commas
-- ("https://1.1.1.1/dns-query, https://8.8.8.8/dns-query"); spaces around a comma
-- are ignored. At most 3 servers. A space INSIDE an address is an error (the value
-- is refused instead of being silently split). Returns the list, or nil + error.
function M.dns_list(v)
    local list = {}
    for item in (tostring(v or "") .. ","):gmatch("([^,]*),") do
        item = item:match("^%s*(.-)%s*$")
        if item ~= "" then
            if item:find("%s") then return nil, item .. ": адреса разделяются запятой, пробел внутри адреса недопустим" end
            list[#list + 1] = item
        end
    end
    if #list == 0 then return nil, "не указан адрес сервера" end
    if #list > 3 then return nil, "не больше 3 серверов в группе" end
    for _, a in ipairs(list) do
        local parsed, err = M.parse_dns_addr(a)
        if not parsed then return nil, a .. ": " .. err end
    end
    return list
end

function M.dns_addr_list(v)
    local list, err = M.dns_list(v)
    if not list then return false, err end
    return true
end

-- VLESS post-quantum "encryption": mlkem768x25519plus.<native|xorpub|random>.<0rtt|1rtt>[.<padding>].<key>...
-- "" and "none" mean "off".
function M.vless_encryption(v)
    if v == nil or v == "" or v == "none" then return true end
    v = tostring(v)
    if #v > 4096 then return false, "слишком длинное значение" end
    if not v:match("^mlkem768x25519plus%.[%w%._%-]+$") then
        return false, "ожидается mlkem768x25519plus.<вид>.<0rtt|1rtt>.<ключ>"
    end
    return true
end

-- Hysteria2 port list / port hopping: "443", "20000-50000", "443,5000-6000".
-- "from:to" (sing-box notation) is accepted as well as "from-to".
function M.port_list(v)
    if v == nil or v == "" then return true end
    local n = 0
    for item in tostring(v):gmatch("[^,%s]+") do
        n = n + 1
        local a, b = item:match("^(%d+)[%-:](%d+)$")
        if not a then a = item:match("^(%d+)$") end
        if not a then
            return false, '"' .. item .. '" не похоже на порт или диапазон (пример: 443,20000-50000)'
        end
        a = tonumber(a); b = b and tonumber(b) or a
        if a < 1 or a > 65535 or b < 1 or b > 65535 then
            return false, 'порт в "' .. item .. '" вне диапазона 1-65535'
        end
        if a > b then return false, 'в диапазоне "' .. item .. '" начало больше конца' end
    end
    if n == 0 then return false, "пустой список портов" end
    return true
end

-- Hysteria2 obfuscation type: "" (off), "salamander" or "gecko".
function M.hy2_obfs(v)
    if v == nil or v == "" or v == "salamander" or v == "gecko" then return true end
    return false, 'неизвестный тип обфускации "' .. tostring(v) .. '" (salamander/gecko)'
end

-- Gecko min/max on-wire packet size (either may be empty = core default).
function M.gecko_sizes(minv, maxv)
    local function one(v, name)
        if v == nil or v == "" then return true end
        local s = tostring(v)
        local n = s:match("^%d+$") and tonumber(s)
        if not n or n < 1 or n > 65535 then
            return false, name .. ": ожидается целое число 1-65535"
        end
        return true
    end
    local ok, err = one(minv, "мин. размер пакета")
    if not ok then return false, err end
    ok, err = one(maxv, "макс. размер пакета")
    if not ok then return false, err end
    if minv and minv ~= "" and maxv and maxv ~= "" and tonumber(minv) > tonumber(maxv) then
        return false, "мин. размер пакета больше максимального"
    end
    return true
end

-- Node server address (NOT a DNS address): IPv4, IPv6 (bare or in [ ]) or a hostname.
-- ASCII only, punycode (xn--…) is fine; no scheme, no port.
function M.node_host(v)
    local s = tostring(v or "")
    if s == "" then return false, "не указан адрес сервера" end
    if s:find("://", 1, true) then return false, 'адрес сервера указывается без схемы ("' .. s .. '")' end
    local inner = s:match("^%[([^%]]+)%]$")
    if inner or s:find(":", 1, true) then
        if is_ipv6(inner or s) then return true end
        if s:match("^[^:/%[%]]+:%d+$") then return false, "порт указывается в отдельном поле, а не в адресе" end
        return false, '"' .. s .. '" не похоже на IPv6-адрес'
    end
    if s:match("^[%d%.]+$") then
        if is_ipv4(s) then return true end
        return false, '"' .. s .. '" не похоже на IPv4-адрес'
    end
    local host = s:gsub("%.$", "")
    if host == "" or #host > 253 then return false, '"' .. s .. '" не похоже на домен' end
    for label in (host .. "."):gmatch("([^%.]*)%.") do
        if #label == 0 or #label > 63 or not label:match("^[%w_%-]+$") or label:match("^%-") or label:match("%-$") then
            local hint = s:find("[\128-\255]") and " (для IDN используйте punycode, xn--…)" or ""
            return false, '"' .. s .. '" не похоже на IP или домен' .. hint
        end
    end
    return true
end

-- WireGuard/AmneziaWG key: base64 of 32 bytes = 43 chars + "=".
function M.wg_key(v)
    local s = tostring(v or "")
    if #s == 44 and s:match("^[A-Za-z0-9+/]+=$") then return true end
    return false, "ключ должен быть в base64, 44 символа (оканчивается на =)"
end

-- MASQUE (Cloudflare WARP) key: base64 of a DER structure, as usque / the WARP registration writes it
-- (private_key = SEC1 EC key, ~164 chars; endpoint public key = PKIX P-256, ~124 chars). Only the
-- shape is checked here; the core parses the DER itself and `sing-box check` has the last word.
function M.masque_key(v)
    local s = tostring(v or "")
    if #s >= 60 and #s <= 400 and s:match("^[A-Za-z0-9+/]+=?=?$") then return true end
    return false, "ключ должен быть в base64 (DER), без заголовков PEM"
end

-- Non-negative integer in [min, max]; empty = not set.
function M.uint(v, min, max)
    if v == nil or v == "" then return true end
    local s = tostring(v)
    local n = s:match("^%d+$") and tonumber(s)
    if not n or n < (min or 0) or n > (max or 4294967295) then
        return false, "ожидается целое число " .. (min or 0) .. "-" .. (max or 4294967295)
    end
    return true
end

-- AmneziaWG 2.0 magic header / AmneziaWG 3.x timing, padding and keepalive:
-- number or "from-to" range; empty = not set. max defaults to uint32 (the
-- keepalive interval is uint16, its caller passes 65535).
function M.awg_h(v, max)
    max = max or 4294967295
    if v == nil or v == "" then return true end
    local s = tostring(v)
    local a, b = s:match("^(%d+)%-(%d+)$")
    if not a then a = s:match("^(%d+)$") end
    if not a then return false, 'ожидается число или диапазон "от-до"' end
    a = tonumber(a); b = b and tonumber(b) or a
    if a > max or b > max then return false, "значение больше " .. string.format("%.0f", max) end
    if a > b then return false, "начало диапазона больше конца" end
    return true
end

-- AmneziaWG 3.x header_protection_key: a 32-byte base64 key like any WireGuard one,
-- but the core reads an all-zero key as "off" and refuses it; empty = not set.
function M.awg_hpk(v)
    if v == nil or v == "" then return true end
    local ok, err = M.wg_key(v)
    if not ok then return false, err end
    if tostring(v) == string.rep("A", 43) .. "=" then
        return false, "нулевой ключ означает «выключено» — оставьте поле пустым"
    end
    return true
end

function M.cron(v)
    if not v or v == "disable" then return true end
    local fields = {}
    for f in v:gmatch("%S+") do table.insert(fields, f) end
    if #fields ~= 5 then return false, "нужно 5 полей: минута час день месяц день_недели" end
    for _, f in ipairs(fields) do
        if not f:match("^[%d%*,%-/]+$") then return false, 'поле "' .. f .. '" содержит недопустимые символы' end
    end
    return true
end

-- ── free-text node and subscription fields ──────────────────────────────────
-- Text without control characters, 1..max characters (min 0 when `optional`)
local function plain_text(v, max, what, optional)
    local s = tostring(v or "")
    if s == "" then
        if optional then return true end
        return false, "не указано: " .. what
    end
    if #s > max then return false, what .. ": не длиннее " .. max .. " символов" end
    if s:find("[%c]") then return false, what .. ": недопустимые управляющие символы" end
    return true
end

-- Node tag / subscription label
function M.label(v, what) return plain_text(v, 128, what or "имя") end

-- Secret-like value (password, obfs password): any printable text, no whitespace edges
function M.secret(v, what, optional) return plain_text(v, 256, what, optional) end

-- Subscription URL: http(s) only (it is handed to curl), no whitespace / quotes / control characters
function M.url(v)
    local s = tostring(v or "")
    if s == "" then return false, "не указан URL" end
    if #s > 2048 then return false, "URL длиннее 2048 символов" end
    if s:find("[%c%s'\"\\<>`]") then return false, "URL содержит пробелы, кавычки или недопустимые символы" end
    local host = s:match("^[Hh][Tt][Tt][Pp][Ss]?://([^/?#]+)")
    if not host then return false, "URL должен начинаться с http:// или https://" end
    host = host:gsub("^[^@]*@", "")
    if host == "" then return false, "в URL не указан хост" end
    return true
end

-- VLESS user id: a UUID, or (Xray-style custom id) any short token without spaces / quotes
function M.vless_id(v)
    local s = tostring(v or "")
    if s == "" then return false, "не указан UUID" end
    if #s > 64 or not s:match("^[%w%-_%.~]+$") then return false, "UUID: допустимы буквы, цифры и - _ . ~ (до 64 символов)" end
    return true
end

-- Host name or IP that is optional (SNI, transport Host header)
function M.host_opt(v, what)
    if v == nil or v == "" then return true end
    local ok, err = M.node_host(v)
    if not ok then return false, what .. ": " .. err end
    return true
end

-- Reality public key (x25519, base64url, usually 43 characters)
function M.reality_key(v)
    local s = tostring(v or "")
    if #s < 40 or #s > 64 or not s:match("^[%w%-_%+/]+=?=?$") then
        return false, "ожидается публичный ключ reality (base64url, ~43 символа)"
    end
    return true
end

-- Reality short id: hex, even number of digits, up to 16; empty is fine
function M.short_id(v)
    if v == nil or v == "" then return true end
    local s = tostring(v)
    if #s > 16 or #s % 2 == 1 or not s:match("^%x+$") then
        return false, "short id: до 16 шестнадцатеричных символов, чётное число"
    end
    return true
end

-- Transport path / gRPC service name: no whitespace or control characters
function M.path(v)
    if v == nil or v == "" then return true end
    local s = tostring(v)
    if #s > 512 or s:find("[%c%s]") then return false, "путь: до 512 символов, без пробелов" end
    return true
end

-- Value from a fixed set; nil / "" = not set
function M.one_of(v, set, what)
    if v == nil or v == "" then return true end
    if not set[tostring(v)] then
        local names = {}
        for k in pairs(set) do names[#names + 1] = k end
        table.sort(names)
        return false, what .. ": допустимо " .. table.concat(names, ", ")
    end
    return true
end

M.FLAG = { ["0"] = true, ["1"] = true }

-- sing-box log levels (main.log_level): one list for rpcd and the compiler
M.LOG_LEVELS = { trace = true, debug = true, info = true, warn = true, error = true, fatal = true, panic = true }

-- AmneziaWG CPS packet signature (i1..i5): tags like <b 0xAB12><r 16><c><t>, printable ASCII only
function M.cps(v)
    if v == nil or v == "" then return true end
    local s = tostring(v)
    if #s > 2048 or not s:match("^[%w <>%.%-_=:/%+,]+$") then
        return false, "ожидается CPS-строка вида <b 0x…><r 16> (до 2048 символов)"
    end
    return true
end

-- NaiveProxy extra headers, stored the way the share link carries them: the percent-encoded form of
-- "Name: value" lines joined with CRLF. → { [name] = value } (nil when there are none), or nil, message.
-- The same function reads the value for the compiler and judges it for rpcd, so they cannot disagree.
local HEADER_NAME = "^[%w!#$%%&'*+%-.^_`|~]+$"
function M.parse_extra_headers(v)
    local s = tostring(v or "")
    if s == "" then return nil end
    if #s > 2048 then return nil, "extra-headers: не длиннее 2048 символов" end
    if s:find("[^%w%%%-%._~!*'()+:,;=/@$&?]") then return nil, "extra-headers: ожидается строка в percent-кодировке" end
    for pos in s:gmatch("()%%") do
        if not s:sub(pos + 1, pos + 2):match("^%x%x$") then
            return nil, "extra-headers: некорректная percent-последовательность"
        end
    end
    local dec = s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    local out, n = {}, 0
    for line in (dec:gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
        if line ~= "" then
            if line:find("[%c]") then return nil, "extra-headers: управляющие символы в заголовке" end
            local name, value = line:match("^([^:]+):%s*(.*)$")
            if not name or not name:match(HEADER_NAME) then
                return nil, "extra-headers: ожидается «Имя: значение», строка «" .. line:sub(1, 40) .. "»"
            end
            if not out[name] then n = n + 1 end
            if n > 16 then return nil, "extra-headers: не больше 16 заголовков" end
            out[name] = value
        end
    end
    if n == 0 then return nil end
    return out
end

function M.extra_headers(v)
    local _, err = M.parse_extra_headers(v)
    if err then return false, err end
    return true
end

-- Upper bound for a free-form list field (domains, IPs, sources)
function M.max_len(v, n, what)
    if #tostring(v or "") > n then return false, what .. ": не длиннее " .. n .. " символов" end
    return true
end

return M
