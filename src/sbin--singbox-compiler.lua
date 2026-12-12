#!/usr/bin/lua
local uci  = require "uci".cursor()
local json = require "luci.jsonc"
package.path = package.path .. ";/usr/lib/singbox/?.lua"
local validate = require "validate"
local C        = require "common"

local RUN_CONFIG    = "/var/run/sing-box_running.json"
local TMP_CONFIG    = "/var/run/sing-box_tmp_" .. (C.own_pid() or tostring(os.time())) .. ".json"

-- Warnings go to syslog; the text is reduced to a safe charset (it ends up inside a shell command)
local function log_warn(msg)
    msg = tostring(msg):gsub("[^%w _%.:,%-]", "?")
    os.execute("logger -t singbox-compiler \"WARN: " .. msg .. "\"")
end

-- A list used in two places of the config needs its own copy: luci.jsonc writes null for a table it has
-- already serialised
local function copy_list(t)
    local c = {}
    for i, v in ipairs(t) do c[i] = v end
    return c
end

local function local_rule_set(tag, path)
    return { tag = tag, type = "local", format = "binary", path = path }
end

local clash_secret = uci:get("singbox", "main", "clash_secret")
if not clash_secret or clash_secret == "" then
    clash_secret = C.clash_secret()
end
if clash_secret == "" then
    local f = io.popen("head -c 18 /dev/urandom | base64 | tr -d '/+=\\n' | head -c 24")
    clash_secret = f and f:read("*a"):gsub("%s+", "") or ""
    if f then f:close() end
    if clash_secret == "" then clash_secret = "sb-" .. tostring(os.time()) end
    uci:set("singbox", "main", "clash_secret", clash_secret)
    uci:commit("singbox")
    local sf = io.open("/var/run/singbox_clash.sec", "w")
    if sf then sf:write(clash_secret); sf:close() end
end

local sb = {
    log      = { level = "info" },   -- main.log_level overrides it just below
    inbounds = { {
        type = "tproxy", tag = "tproxy-in", listen = "::",
        listen_port = 7893,
    } },
    outbounds = {
        { type = "direct", tag = "direct", routing_mark = 255 }
    },
    endpoints = {},
    route = {
        rules = {},
        rule_set = {},
        final = "direct",
        auto_detect_interface = true
    },
    dns = {
        servers = {},
        rules = {},
        final = "dns-local",
        -- A-records only: IPv6 from the LAN is rejected by the init script, so an AAAA answer would
        -- only give clients an address they cannot use
        strategy = "ipv4_only"
    },
    experimental = { clash_api = { external_controller = "0.0.0.0:9090", secret = clash_secret } }
}

-- Optional lx features (DNS group, urltest mode, VLESS encryption). Each one registers an
-- undo step: if `sing-box check` refuses the config (an older core), the compiler drops
-- them all and checks once more instead of leaving the previous config in place.
local optional_undo = {}

do
    local lvl = uci:get("singbox", "main", "log_level")
    if lvl and validate.LOG_LEVELS[lvl] then sb.log.level = lvl end
end

local enabled = uci:get("singbox", "main", "enabled") or "0"
if enabled ~= "1" then os.exit(0) end

local route_mode = uci:get("singbox", "main", "route_mode") or "2"
local rule_set_seen = {}
-- Defaults: a group of three resolvers (comma separated, see validate.dns_list).
local DEFAULT_UPSTREAM_DNS = "https://1.1.1.1/dns-query, https://8.8.8.8/dns-query, https://94.140.15.15/dns-query"
local DEFAULT_LOCAL_DNS    = "tcp://1.1.1.1, tcp://8.8.8.8, tcp://94.140.14.14"
local custom_dns = uci:get("singbox", "main", "custom_dns") or DEFAULT_UPSTREAM_DNS
local local_dns  = uci:get("singbox", "main", "local_dns")  or DEFAULT_LOCAL_DNS
-- "direct" by default (the default DoH servers are mainstream anycast addresses); "proxy" for providers
-- that block them
local dns_remote_detour = uci:get("singbox", "main", "dns_remote_detour") or "direct"
if dns_remote_detour ~= "proxy" then dns_remote_detour = "direct" end
if custom_dns == "" then custom_dns = DEFAULT_UPSTREAM_DNS end
if local_dns  == "" then local_dns  = DEFAULT_LOCAL_DNS end

-- Modes 1 and 2: final=proxy; mode 3: final=direct
if route_mode == "1" or route_mode == "2" then
    sb.route.final = "proxy"
    sb.dns.final   = "dns-remote"
else
    sb.route.final = "direct"
    sb.dns.final   = "dns-local"
end
sb.route.default_domain_resolver = "dns-local"

-- Known public resolvers: bare IP → the SNI/Host their TLS certificate is issued for (tls://77.88.8.8
-- would otherwise fail certificate validation)
local KNOWN_DNS_SNI = {
    ["77.88.8.8"]    = "common.dot.dns.yandex.net",
    ["94.140.14.14"] = "dns.adguard-dns.com",
    ["94.140.15.15"] = "dns.adguard-dns.com",
    ["1.1.1.1"]      = "cloudflare-dns.com",
    ["8.8.8.8"]      = "dns.google",
}

-- DNS server address → sing-box 1.12+ format, parsed by validate.parse_dns_addr (the parser rpcd uses).
-- A value that is malformed anyway (UCI edited by hand) does not fail the whole config: it is used as a
-- plain UDP host and sing-box reports it at startup.
-- "https://1.1.1.1/dns-query" → { type="https", server="1.1.1.1", path="/dns-query" }
-- "tls://host.example:8853"   → { type="tls", server="host.example", server_port=8853 }
local function build_dns_server(tag, addr, detour, resolver_tag)
    local parsed, err = validate.parse_dns_addr(addr)
    if not parsed then
        log_warn("DNS server address invalid, using as-is: " .. tostring(addr) .. " (" .. tostring(err) .. ")")
        parsed = { scheme = "udp", host = addr }
    end

    local obj = { type = parsed.scheme, tag = tag, server = parsed.host, detour = detour }
    if parsed.port then obj.server_port = parsed.port end
    if parsed.path and parsed.scheme == "https" then obj.path = parsed.path end
    if resolver_tag then obj.domain_resolver = resolver_tag end

    local sni = KNOWN_DNS_SNI[parsed.host]
    if sni and (parsed.scheme == "tls" or parsed.scheme == "https") then
        obj.tls = { enabled = true, server_name = sni }
        if parsed.scheme == "https" then obj.headers = { Host = sni } end
    end

    return obj
end

-- One address → a plain server under `tag`. Several (comma separated, up to 3) → members
-- "<tag>-1..n" plus an lx `group` server under `tag` (mode "stable": stays on a working
-- member, re-elects when it fails), so one dead resolver no longer kills resolution.
local function add_dns(tag, addrs, detour, resolver_tag)
    local list = validate.dns_list(addrs) or { addrs }
    if #list == 1 then
        table.insert(sb.dns.servers, build_dns_server(tag, list[1], detour, resolver_tag))
        return
    end
    local objs, names = {}, {}
    for i, a in ipairs(list) do
        objs[i]  = build_dns_server(tag .. "-" .. i, a, detour, resolver_tag)
        names[i] = tag .. "-" .. i
        table.insert(sb.dns.servers, objs[i])
    end
    local group = { type = "group", tag = tag, servers = names, mode = "stable" }
    table.insert(sb.dns.servers, group)
    table.insert(optional_undo, function()
        -- back to the first address only, under the original tag
        local kept = {}
        for _, srv in ipairs(sb.dns.servers) do
            local drop = (srv == group)
            for i = 2, #objs do if srv == objs[i] then drop = true end end
            if not drop then kept[#kept + 1] = srv end
        end
        objs[1].tag = tag
        sb.dns.servers = kept
    end)
end

add_dns("dns-remote", custom_dns, dns_remote_detour, (dns_remote_detour == "proxy") and "dns-local" or nil)
add_dns("dns-local",  local_dns,  "direct", nil)

-- DNS through the tunnel costs an extra RTT: serve a stale cache entry at once and refresh in the
-- background (not worth the stale-answer risk with a direct upstream)
if dns_remote_detour == "proxy" then
    sb.dns.optimistic = true
    sb.dns.independent_cache = true -- cache races with optimistic if this is off
end

-- Core version checks: an unknown version is not treated as a problem, `sing-box check` below has the last word.
local core_ver_line
local function core_version_line()
    if core_ver_line == nil then
        core_ver_line = ""
        local p = io.popen("/usr/bin/sing-box version 2>/dev/null | head -n1")
        if p then
            core_ver_line = p:read("*l") or ""
            p:close()
        end
    end
    return core_ver_line
end

-- NaiveProxy needs the core built with with_naive_outbound (the full core; the lean one has no cronet).
-- The build tags are on the "Tags:" line of `sing-box version`; a core that prints none is trusted
-- (`sing-box check` below has the last word), a core that prints tags without it is not.
local core_has_naive
local function naive_supported()
    if core_has_naive == nil then
        core_has_naive = true
        local p = io.popen("/usr/bin/sing-box version 2>/dev/null")
        if p then
            local out = p:read("*a") or ""
            p:close()
            local tags = out:match("[Tt]ags:%s*([^\r\n]*)")
            if tags and not (","..tags..","):find(",with_naive_outbound,", 1, true) then core_has_naive = false end
        end
    end
    return core_has_naive
end

local core_has_gecko
local function gecko_supported()
    if core_has_gecko == nil then
        core_has_gecko = true
        local maj, min = core_version_line():match("(%d+)%.(%d+)%.%d+")
        if maj and (tonumber(maj) < 1 or (tonumber(maj) == 1 and tonumber(min) < 14)) then
            core_has_gecko = false
        end
    end
    return core_has_gecko
end

-- Gecko obfuscation (Hysteria2) needs sing-box 1.14.0+. AmneziaWG 3.x and the MASQUE outbound (in its
-- current vhttp / tls shape) need sing-box-lx 1.14.0-lx.32+: an older core makes `sing-box check` reject
-- the unknown fields, so they are dropped (MASQUE: the node is skipped) with a warning.
-- Version strings look like "sing-box version 1.14.0-lx.35"; an unknown or non-lx version is not treated
-- as a problem (true), `sing-box check` below has the last word.
local function lx_core_at_least(a0, b0, c0, lx0)
    local a, b, c, lx = core_version_line():match("(%d+)%.(%d+)%.(%d+)%-lx%.(%d+)")
    if not a then return true end
    a, b, c, lx = tonumber(a), tonumber(b), tonumber(c), tonumber(lx)
    -- lexicographic: (major, minor, patch, lx build) >= (a0, b0, c0, lx0)
    if a ~= a0 then return a > a0 end
    if b ~= b0 then return b > b0 end
    if c ~= c0 then return c > c0 end
    return lx >= lx0
end

local core_has_awg3
local function awg3_supported()
    if core_has_awg3 == nil then core_has_awg3 = lx_core_at_least(1, 14, 0, 32) end
    return core_has_awg3
end

local core_has_masque
local function masque_supported()
    if core_has_masque == nil then core_has_masque = lx_core_at_least(1, 14, 0, 32) end
    return core_has_masque
end

-- "[2001:db8::1]" → "2001:db8::1": rpcd accepts both forms, sing-box wants the bare address
local function bare_host(h)
    return (tostring(h or ""):gsub("^%[(.*)%]$", "%1"))
end

local function build_outbound(s, tag)
    local o = {
        type         = s.type,
        tag          = tag,
        server       = bare_host(s.server),
        server_port  = tonumber(s.server_port) or 443,
        routing_mark = 255,
        tcp_fast_open = false,
        multiplex = { enabled = false }
    }

    if s.type == "vless" then
        o.uuid = s.uuid
        -- UDP relay is off in VLESS without a packet encoding; xudp needs server support (practically
        -- every modern Xray/sing-box node has it), "packetaddr" is the fallback for those that do not
        o.packet_encoding = "xudp"
        -- sing-box accepts only "" or "xtls-rprx-vision"; Xray panels also hand out "...-udp443"
        local flow = (s.flow or ""):gsub("%-udp443$", "")
        if flow == "xtls-rprx-vision" then o.flow = flow end
        -- Post-quantum layer inside VLESS (Xray "encryption"): a server that requires it
        -- accepts the transport and then silently drops a plain VLESS client.
        if s.encryption and s.encryption ~= "" and s.encryption ~= "none"
           and validate.vless_encryption(s.encryption) then
            o.encryption = s.encryption
            table.insert(optional_undo, function() o.encryption = nil end)
        end
        if s.security == "reality" then
            o.tls = {
                enabled     = true,
                server_name = s.sni,
                reality     = { enabled = true, public_key = s.pbk, short_id = s.sid },
                utls        = { enabled = true, fingerprint = "chrome" }
            }
        elseif s.security == "tls" then
            o.tls = { enabled = true, server_name = s.sni }
        end

        -- type=tcp / raw in a share link is plain TCP: no transport block (sing-box has no "tcp" transport)
        local transport = s.transport
        if transport == "tcp" or transport == "raw" then transport = "none" end

        if transport and transport ~= "" and transport ~= "none" then
            o.transport = { type = transport }
            if s.path and s.path ~= "" then o.transport.path = s.path end
            if transport == "ws" then
                local h = (s.thost and s.thost ~= "" and s.thost) or s.sni
                if h and h ~= "" then o.transport.headers = { Host = h } end
            elseif transport == "http" then
                local h = (s.thost and s.thost ~= "" and s.thost) or s.sni
                if h and h ~= "" then o.transport.host = { h } end
            elseif transport == "xhttp" then
                local h = (s.thost and s.thost ~= "" and s.thost) or s.sni
                if h and h ~= "" then o.transport.host = h end
                if s.mode and s.mode ~= "" then o.transport.mode = s.mode end
                o.transport.x_padding_bytes = "100-1000"
            elseif transport == "grpc" then
                if s.path and s.path ~= "" then
                    o.transport.service_name = s.path
                    o.transport.path = nil
                end
            end
        end
    end
    if s.type == "naive" then
        -- NaiveProxy (HTTP/2 or, with quic, HTTP/3 CONNECT). sing-box rejects unknown fields: no "multiplex".
        -- "tls" is required; naive has no insecure / uTLS / reality knobs, only the server name.
        -- Only TCP is carried (no udp_over_tcp: ordinary naive servers do not speak it).
        o.multiplex = nil
        if s.username and s.username ~= "" then o.username = s.username end
        if s.password and s.password ~= "" then o.password = s.password end
        if s.quic == "1" then o.quic = true end
        if s.extra_headers and s.extra_headers ~= "" then
            local hdrs, herr = validate.parse_extra_headers(s.extra_headers)
            if hdrs then o.extra_headers = hdrs
            else log_warn("invalid naive extra-headers ignored: " .. tostring(herr)) end
        end
        local sni = (s.sni and s.sni ~= "") and s.sni or bare_host(s.server)
        o.tls = { enabled = true, server_name = sni }
    end
    if s.type == "hysteria2" then
        -- sing-box rejects unknown fields: "multiplex" is not valid for hysteria2
        o.multiplex = nil
        o.password  = s.password
        if (s.obfs == "salamander" or s.obfs == "gecko") and s.obfs_password and s.obfs_password ~= "" then
            o.obfs = { type = s.obfs, password = s.obfs_password }
            if s.obfs == "gecko" then
                if not gecko_supported() then
                    log_warn("node uses gecko obfs, it needs sing-box 1.14.0 or newer")
                end
                -- optional on-wire packet size window (core defaults: 512..1200)
                if validate.gecko_sizes(s.obfs_min_packet_size, s.obfs_max_packet_size) then
                    local mn, mx = tonumber(s.obfs_min_packet_size), tonumber(s.obfs_max_packet_size)
                    if mn then o.obfs.min_packet_size = mn end
                    if mx then o.obfs.max_packet_size = mx end
                else
                    log_warn("invalid gecko packet size window ignored, core defaults are used")
                end
            end
        end
        o.tls = {
            enabled     = true,
            server_name = (s.sni and s.sni ~= "") and s.sni or bare_host(s.server),
            insecure    = (s.insecure == "1"),
            alpn        = { "h3" }
        }
        -- port hopping (mport=20000-50000 in the share link): sing-box wants "from:to"
        -- (defense-in-depth: the frontend/rpcd validate too, but UCI can be edited by hand,
        -- and one bad value would make `sing-box check` reject the whole config)
        if s.server_ports and s.server_ports ~= "" then
            if validate.port_list(s.server_ports) then
                o.server_ports = {}
                for r in s.server_ports:gmatch("[^,%s]+") do
                    -- sing-box wants "from:to"; a single port becomes "p:p"
                    if r:find("[%-:]") then
                        table.insert(o.server_ports, (r:gsub("%-", ":")))
                    else
                        table.insert(o.server_ports, r .. ":" .. r)
                    end
                end
                o.server_port = nil
            else
                log_warn("invalid port hopping list ignored, the single port is used")
            end
        end
    end
    if s.type == "masque" then
        -- Cloudflare WARP over MASQUE (CONNECT-IP, RFC 9484), sing-box-lx `masque` outbound. Only the
        -- `cloudflare` profile is supported (it authenticates by pinning the endpoint key). Key material
        -- comes from the WARP registration: peer_public_key is the endpoint's PKIX key, private_key our SEC1 key.
        o.multiplex = nil      -- not a valid field of this outbound
        o.profile     = "cloudflare"
        o.private_key = s.private_key
        o.public_key  = s.peer_public_key
        -- local_address: tunnel-internal addresses (not the exit IP), one IPv4 and/or one IPv6
        local raw = type(s.local_address) == "table" and table.concat(s.local_address, ",") or (s.local_address or "")
        for addr in raw:gmatch("[^,%s]+") do
            if addr:find(":") then
                if not o.ipv6 then o.ipv6 = addr end
            elseif not o.ip then
                o.ip = addr
            end
        end
        -- HTTP version carrying CONNECT-IP: h3 (QUIC) or h2 (TCP:443, for networks that filter UDP:443);
        -- "auto" is the core default (h3 first, h2 when the QUIC handshake does not complete in 3 s)
        if s.vhttp == "h3" or s.vhttp == "h2" then o.vhttp = s.vhttp end
        -- fronting SNI: the endpoint is authenticated by its pinned key, so any neutral host works
        if s.sni and s.sni ~= "" then o.tls = { server_name = s.sni } end
        if tonumber(s.mtu) then o.mtu = tonumber(s.mtu) end
    end
    return o
end
local function build_endpoint(s, tag)
    local e = {
        routing_mark = 255,
        type = "wireguard",
        tag = tag,
        system = false,
        private_key = s.private_key or s.uuid,
        peers = {
            {
                address = bare_host(s.server),
                port = tonumber(s.server_port) or 51820,
                public_key = s.peer_public_key,
                allowed_ips = { "0.0.0.0/0", "::/0" }
            }
        }
    }
    -- local_address: a list or a comma/space separated string; a bare address gets a host mask
    e.address = {}
    local raw = type(s.local_address) == "table" and table.concat(s.local_address, ",") or (s.local_address or "")
    for addr in raw:gmatch("[^,%s]+") do
        if not addr:find("/") then addr = addr .. (addr:find(":") and "/128" or "/32") end
        table.insert(e.address, addr)
    end
    -- WARP configs ship MTU=1280; sing-box's default (1408) can stall on them
    if tonumber(s.mtu) then e.mtu = tonumber(s.mtu) end
    if s.type == "amneziawg" then
        local function pick(v) return tonumber(v) or 0 end
        local function pick_str(v)
            if type(v) == "string" and v ~= "" then return v end
            return nil
        end
        -- No `detour = "direct"` here: sing-box cannot resolve it for a wireguard/amneziawg *endpoint*
        -- ("outbound detour not found: direct") and the node fails to start. The endpoint carries
        -- routing_mark instead.
        e.jc   = pick(s.jc)
        e.jmin = pick(s.jmin)
        e.jmax = pick(s.jmax)
        e.s1   = pick(s.s1)
        e.s2   = pick(s.s2)
        e.s3   = pick(s.s3)
        e.s4   = pick(s.s4)
        e.h1   = pick_str(s.h1)
        e.h2   = pick_str(s.h2)
        e.h3   = pick_str(s.h3)
        e.h4   = pick_str(s.h4)
        e.i1   = pick_str(s.i1)
        e.i2   = pick_str(s.i2)
        e.i3   = pick_str(s.i3)
        e.i4   = pick_str(s.i4)
        e.i5   = pick_str(s.i5)
        if s.pre_shared_key and s.pre_shared_key ~= "" then
            e.peers[1].pre_shared_key = s.pre_shared_key
        end

        -- AmneziaWG 3.0/3.1. Everything sits on the endpoint root next to jc/s1/h1,
        -- except the keepalive, which belongs to the peer. UCI/subscription values are
        -- strings: "120" is passed as the number 120, "100-120" stays a range string.
        local AWG3_KEYS = { "header_protection_key", "content_padding_addition", "random_trailers",
                            "disable_cookies", "rekey_after_time", "rekey_timeout", "reject_after_time",
                            "keepalive_timeout", "max_handshake_attempts", "persistent_keepalive" }
        local wants_awg3 = false
        for _, k in ipairs(AWG3_KEYS) do
            if pick_str(s[k]) then wants_awg3 = true end
        end
        if wants_awg3 and not awg3_supported() then
            log_warn("node uses AmneziaWG 3.x fields, they need sing-box-lx 1.14.0-lx.32 or newer; fields ignored")
        elseif wants_awg3 then
            local function range_val(key, v, max)
                v = pick_str(v)
                if not v then return nil end
                if not validate.awg_h(v, max) then
                    log_warn("invalid AmneziaWG 3.x value ignored: " .. key)
                    return nil
                end
                if v:match("^%d+$") then return tonumber(v) end
                return v
            end
            local function flag(v)
                v = tostring(v or ""):lower()
                return v == "1" or v == "on" or v == "true" or v == "yes"
            end

            -- header protection derives its cipher nonce from the junk padding, so the
            -- core demands s1..s4 >= 12; defense-in-depth like the hy2 port list above
            local hpk = pick_str(s.header_protection_key)
            if hpk then
                local hok = validate.awg_hpk(hpk)
                for _, v in ipairs({ e.s1, e.s2, e.s3, e.s4 }) do
                    if v < 12 then hok = false end
                end
                if hok then
                    e.header_protection_key = hpk
                else
                    log_warn("invalid header_protection_key or s1-s4 below 12, key ignored")
                end
            end
            e.content_padding_addition = range_val("content_padding_addition", s.content_padding_addition)
            e.rekey_after_time         = range_val("rekey_after_time", s.rekey_after_time)
            e.rekey_timeout            = range_val("rekey_timeout", s.rekey_timeout)
            e.reject_after_time        = range_val("reject_after_time", s.reject_after_time)
            e.keepalive_timeout        = range_val("keepalive_timeout", s.keepalive_timeout)
            e.max_handshake_attempts   = range_val("max_handshake_attempts", s.max_handshake_attempts)
            if flag(s.random_trailers) then e.random_trailers = true end
            if flag(s.disable_cookies) then e.disable_cookies = true end
            e.peers[1].persistent_keepalive_interval = range_val("persistent_keepalive", s.persistent_keepalive, 65535)
        end
    end
    return e
end

-- Node pools. proxy_tags = the general pool (proxy, proxy-auto, Watchdog); dedicated_tags = nodes
-- flagged "dedicated": excluded from the general pool, they carry only the rules whose outbound is
-- "dedicated" and form their own urltest group. all_tags = every node in creation order (probe).
-- Outbounds are generated for both pools in one pass, so node numbering (node_N_/sub_N_) does not
-- depend on the flag, and with no dedicated nodes the config is the same as before the feature.
local proxy_tags, dedicated_tags, all_tags = {}, {}, {}
local node_count = 0

-- One node (a UCI section or a subscription entry): WireGuard-family nodes are endpoints, the rest are
-- outbounds. `prefix` is "node_" / "sub_"; the counter is shared, so numbering does not depend on the source.
local function add_node(prefix, s, is_dedicated)
    if s.type == "masque" and not masque_supported() then
        log_warn("MASQUE node skipped, it needs sing-box-lx 1.14.0-lx.32 or newer: " .. tostring(s.tag))
        return
    end
    node_count = node_count + 1
    local t = prefix .. node_count .. "_" .. s.tag
    -- a naive node on a core without NaiveProxy would fail `sing-box check` for the whole config:
    -- leave it out (the number is spent, so the numbering of the others does not shift)
    if s.type == "naive" and not naive_supported() then
        log_warn("naive node skipped, this core has no NaiveProxy, install the full core: " .. tostring(s.tag))
        return
    end
    if s.type == "amneziawg" or s.type == "wireguard" then
        table.insert(sb.endpoints, build_endpoint(s, t))
    else
        table.insert(sb.outbounds, build_outbound(s, t))
    end
    table.insert(all_tags, t)
    table.insert(is_dedicated and dedicated_tags or proxy_tags, t)
end

uci:foreach("singbox", "node", function(s)
    if not (s.tag and s.type and s.server) then return end
    if s.enabled == "0" then return end
    add_node("node_", s, s.dedicated == "1")
end)

-- Subscription nodes switched off in the UI: "<subscription>|<tag>" entries of the list main.sub_disabled;
-- flagged "dedicated": the same format in main.sub_dedicated
local sub_off = C.uci_set_of(uci, "sub_disabled")
local sub_ded = C.uci_set_of(uci, "sub_dedicated")

uci:foreach("singbox", "subscription", function(sub)
    local sec = sub[".name"]
    local content = C.sub_cache(sec)
    if not content then return end

    local nodes = json.parse(content)
    if type(nodes) ~= "table" then return end

    for _, s in ipairs(nodes) do
        if s.tag and s.type and s.server and not sub_off[sec .. "|" .. s.tag] then
            add_node("sub_", s, sub_ded[sec .. "|" .. s.tag] == true)
        end
    end
end)
-- exit 2 = nothing to run (no enabled node): the init script stops a running core on it, any other failure leaves it as is
if #all_tags == 0 then os.exit(2) end

-- Every node flagged dedicated and the general pool is empty: proxy / proxy-auto / Watchdog would
-- have nothing to work with (and the final route points at proxy). Ignore the flag, keep running.
if #proxy_tags == 0 then
    log_warn("all nodes are marked dedicated, the flag is ignored and every node stays in the general pool")
    for _, t in ipairs(dedicated_tags) do table.insert(proxy_tags, t) end
    dedicated_tags = {}
end

-- Node probe (panel: the "Seen as" column). A loopback-only SOCKS inbound is routed to its own
-- selector "probe" that lists every node. singbox-node-probe moves that selector through the Clash
-- API (PUT /proxies/probe) and fetches the geo service through the inbound, so one node
-- at a time can be tested without touching the "proxy" selector that carries the LAN traffic.
-- Reached only from the router itself (127.0.0.1), never from the LAN.
local PROBE_PORT = 57340
do
    local nodes = copy_list(all_tags)
    table.insert(sb.inbounds, { type = "socks", tag = "probe-in", listen = "127.0.0.1", listen_port = PROBE_PORT })
    table.insert(sb.outbounds, { type = "selector", tag = "probe", outbounds = nodes, default = nodes[1] })
end

-- Node selection: "least_test" (default, the fastest node), "failover" (hold the working node,
-- probe only it) or "round_robin" (rotate over a small pool). The lx modes ignore `tolerance`.
local node_mode = uci:get("singbox", "main", "node_mode") or "least_test"
if node_mode ~= "failover" and node_mode ~= "round_robin" then node_mode = "least_test" end
local watchdog_on = (uci:get("singbox", "main", "watchdog") ~= "0")   -- on by default

-- urltest group over `members`, tuned by node_mode. https: a TLS handshake is several packets; a plain-HTTP
-- 204 passes even on paths that shape or cut real traffic
local function urltest_group(tag, members)
    local g = {
        type = "urltest", tag = tag, outbounds = copy_list(members),
        url = "https://cp.cloudflare.com/generate_204", interval = "1m", interrupt_exist_connections = false
    }
    if node_mode == "least_test" then
        g.tolerance = 50
    else
        g.mode = node_mode
        table.insert(optional_undo, function() g.mode = nil; g.tolerance = 50 end)
    end
    return g
end

-- The general pool is always behind a urltest group, even with a single node: urltest is what gives a node its
-- ping / health history (table, header pill). With the watchdog on, the selector also lists every node so the
-- watchdog can pin one (Clash API PUT /proxies/proxy); otherwise it offers only the auto group.
do
    local sel = { "proxy-auto" }
    if watchdog_on then
        for _, t in ipairs(proxy_tags) do table.insert(sel, t) end
    end
    table.insert(sel, "direct")
    table.insert(sb.outbounds, 1, {
        type = "selector", tag = "proxy", outbounds = sel, default = "proxy-auto"
    })
    table.insert(sb.outbounds, 2, urltest_group("proxy-auto", proxy_tags))
end

-- Group of the dedicated nodes: always urltest, even for a single node (urltest is what gives the
-- node its ping / health history), with the same parameters as proxy-auto. Only rules with the
-- "dedicated" outbound lead here; it is not a member of proxy and is not touched by the Watchdog.
if #dedicated_tags > 0 then
    table.insert(sb.outbounds, urltest_group("dedicated", dedicated_tags))
end

local rt_custom = {}
local bt_undo_registered = false
local rt_geo    = {}

local dns_custom = {}
local dns_geo    = {}

-- Priority 1: user routing matrix — all route modes (in 1 and 2 these are the exceptions to "everything via proxy")
uci:foreach("singbox", "custom_rule", function(r)
    local rule_item = {}
    local dns_item  = {}
    local has_cond  = false

    -- Source: plain entries (IP, IP/mask) stay in one rule as source_ip_cidr; every entry with a port
    -- becomes a rule of its own (different ports cannot be OR-ed inside one rule).
    local src_plain, src_ported = {}, {}
    if r.source and r.source ~= "" then
        local list = validate.parse_source_list(r.source)
        if not list then
            log_warn("custom_rule source invalid, skipping: " .. r.source)
            return
        end
        for _, e in ipairs(list) do
            if e.port then table.insert(src_ported, e) else table.insert(src_plain, e.addr) end
        end
    end
    if r.ip and r.ip ~= "" and not validate.ip_cidr_list(r.ip) then
        log_warn("custom_rule ip invalid, skipping: " .. r.ip)
        return
    end
    if #src_plain > 0 then
        rule_item.source_ip_cidr = copy_list(src_plain)
        has_cond = true
    end
    if #src_ported > 0 then has_cond = true end
    if r.domain and r.domain ~= "" then
        rule_item.domain_suffix = {}; dns_item.domain_suffix = {}
        local rs_tags = {}
        for d in r.domain:gmatch("[^, ]+") do
            local cat = d:match("^geosite:([%w%-%_%.]+)$")
            if cat then
                local rtag  = "geosite-x-" .. cat
                local rpath = "/etc/sing-box/rule-sets/geosite-" .. cat .. ".srs"
                if C.file_exists(rpath) then
                    if not rule_set_seen[rtag] then
                        rule_set_seen[rtag] = true
                        table.insert(sb.route.rule_set, local_rule_set(rtag, rpath))
                    end
                    table.insert(rs_tags, rtag)
                else
                    log_warn("geosite category " .. cat .. " file missing, skipping rule")
                end
            else
                table.insert(rule_item.domain_suffix, d)
                table.insert(dns_item.domain_suffix, d)
            end
        end
        if #rs_tags > 0 then
            rule_item.rule_set = rs_tags
            dns_item.rule_set = copy_list(rs_tags)      -- own copy for the DNS rule
        end
        if #rule_item.domain_suffix == 0 then rule_item.domain_suffix = nil end
        if #dns_item.domain_suffix  == 0 then dns_item.domain_suffix  = nil end
        if rule_item.domain_suffix or rule_item.rule_set then has_cond = true end
    end
    if r.ip and r.ip ~= "" then
        rule_item.ip_cidr = {}
        for i in r.ip:gmatch("[^, ]+") do table.insert(rule_item.ip_cidr, i) end
        has_cond = true
    end
    if r.protocol == "bittorrent" then
        -- route rules only (never a DNS rule); needs sniff, which is always on
        rule_item.protocol = "bittorrent"
        has_cond = true
        if not bt_undo_registered then
            bt_undo_registered = true
            table.insert(optional_undo, function()
                local kept, dropped = {}, 0
                for _, rr in ipairs(sb.route.rules) do
                    if rr.protocol == "bittorrent" then dropped = dropped + 1 else table.insert(kept, rr) end
                end
                sb.route.rules = kept
                log_warn("core refused the BitTorrent condition, rules skipped: " .. dropped)
            end)
        end
    end
    if has_cond then
        local is_reject = (r.outbound == "reject")
        if is_reject then
            -- REJECT: the connection is refused (RST / ICMP unreachable) instead of being sent to an outbound
            rule_item.action, rule_item.method = "reject", "default"
        else
            rule_item.outbound = r.outbound or "direct"
        end
        -- "dedicated" with no dedicated nodes: no such outbound exists, a rule pointing at it would
        -- make the config invalid. Skip the rule (and its DNS entry) and say so.
        if not is_reject and rule_item.outbound == "dedicated" and #dedicated_tags == 0 then
            log_warn("custom_rule with outbound dedicated skipped: no dedicated nodes")
            return
        end
        if #src_ported == 0 or #src_plain > 0 then table.insert(rt_custom, rule_item) end
        -- one extra rule per source entry with a port; arrays are copied (a table shared by two rules
        -- would be serialised as null the second time)
        for _, e in ipairs(src_ported) do
            local c = {}
            for k, v in pairs(rule_item) do
                if k ~= "source_ip_cidr" then
                    c[k] = (type(v) == "table") and copy_list(v) or v
                end
            end
            if e.addr then c.source_ip_cidr = { e.addr } end
            if e.port_to then c.source_port_range = { e.port .. ":" .. e.port_to } else c.source_port = { e.port } end
            table.insert(rt_custom, c)
        end
        if is_reject then
            -- Ads: the name is refused at the DNS level too, so the client does not even get an address.
            -- Only for a rule that is purely about domains: with a source / IP / protocol condition the
            -- DNS rule (which sees neither) would block those names for every client.
            local pure_domain = (#src_plain == 0 and #src_ported == 0 and not rule_item.ip_cidr and not rule_item.protocol)
            if pure_domain and (dns_item.domain_suffix or dns_item.rule_set) then
                dns_item.action, dns_item.method = "reject", "default"
                table.insert(dns_custom, dns_item)
            end
        elseif dns_item.domain_suffix or dns_item.rule_set then
            -- dedicated nodes are tunnel nodes like the general pool: their names resolve via dns-remote
            dns_item.server = (rule_item.outbound == "proxy" or rule_item.outbound == "dedicated") and "dns-remote" or "dns-local"
            table.insert(dns_custom, dns_item)
        end
    end
end)

-- Priority 2: geo-blocked lists (depends on route_mode)
if route_mode == "2" then
    -- Mode 2: everything via proxy except RU → two base datasets, both → direct:
    --   geosite-ru.srs (domains; also picks the local DNS) and geoip-ru.srs (addresses of the RU zone)
    -- Each dataset is used when its file exists; a missing one is skipped with a warning.
    local ru_path    = "/etc/sing-box/geosite-ru.srs"
    local geoip_path = "/etc/sing-box/geoip-ru.srs"
    if C.file_exists(ru_path) then
        table.insert(sb.route.rule_set, local_rule_set("geosite-ru", ru_path))
        table.insert(rt_geo,  { rule_set = { "geosite-ru" }, outbound = "direct" })
        table.insert(dns_geo, { rule_set = { "geosite-ru" }, server   = "dns-local" })
    else
        log_warn("geosite-ru.srs missing, mode 2 domain rules skipped")
    end
    if C.file_exists(geoip_path) then
        table.insert(sb.route.rule_set, local_rule_set("geoip-ru", geoip_path))
        table.insert(rt_geo, { rule_set = { "geoip-ru" }, outbound = "direct" })
    else
        log_warn("geoip-ru.srs missing, mode 2 address rules skipped (run update-rules.sh)")
    end
elseif route_mode == "3" then
    -- Mode 3: bypass RKN blocking → ru-blocked + geoip-ru-blocked → proxy
    local ru_path    = "/etc/sing-box/ru-blocked.srs"
    local geoip_path = "/etc/sing-box/geoip-ru-blocked.srs"
    if C.file_exists(ru_path) and C.file_exists(geoip_path) then
        table.insert(sb.route.rule_set, local_rule_set("geosite-blocked", ru_path))
        table.insert(sb.route.rule_set, local_rule_set("geoip-blocked", geoip_path))
        table.insert(rt_geo, { rule_set = { "geosite-blocked" }, outbound = "proxy" })
        table.insert(rt_geo, {
            type = "logical", mode = "and",
            rules = {
                { protocol = { "tls", "http" }, invert = true },
                { rule_set = { "geoip-blocked" } }
            },
            outbound = "proxy"
        })
        table.insert(dns_geo, { rule_set = { "geosite-blocked" }, server = "dns-remote" })
    else
        log_warn("SRS files missing, mode 3 geo rules skipped")
    end
end
-- Mode 1: no geo-rules needed

if #sb.route.rule_set == 0 then sb.route.rule_set = nil end

-- the probe inbound goes first: nothing below (QUIC reject, user rules, geo lists) may redirect it
sb.route.rules = { { inbound = "probe-in", outbound = "probe" }, { action = "sniff" } }
-- QUIC (UDP/443) is always rejected, not dropped: clients fall back to TCP at once instead of stalling
table.insert(sb.route.rules, { protocol = "quic", action = "reject", method = "default" })
table.insert(sb.route.rules, { protocol = "dns", action = "hijack-dns" })
-- retries of update-rules.sh / the watchdog / rpcd go out from ports 57330-57334 and must use the node
-- whatever the mode (in mode 3 the final route is direct)
table.insert(sb.route.rules, { source_port_range = { "57330:57334" }, outbound = "proxy" })
for _, r in ipairs(rt_custom) do table.insert(sb.route.rules, r) end
for _, r in ipairs(rt_geo)    do table.insert(sb.route.rules, r) end

sb.dns.rules = {}
for _, r in ipairs(dns_custom) do table.insert(sb.dns.rules, r) end
for _, r in ipairs(dns_geo)    do table.insert(sb.dns.rules, r) end

-- hosts-like static records (all route modes): exact domain -> fixed IP(s), answered locally
do
    local hosts_map, hosts_domains = {}, {}
    uci:foreach("singbox", "hosts_entry", function(h)
        if not (h.domain and h.domain ~= "" and h.ip and h.ip ~= "") then return end
        if not hosts_map[h.domain] then
            hosts_map[h.domain] = {}
            table.insert(hosts_domains, h.domain)
        end
        table.insert(hosts_map[h.domain], h.ip)
    end)
    if #hosts_domains > 0 then
        table.insert(sb.dns.servers, { type = "hosts", tag = "dns-hosts", predefined = hosts_map })
        table.insert(sb.dns.rules, 1, { domain = hosts_domains, server = "dns-hosts" })
    end
end

local function write_tmp()
    local json_output = json.stringify(sb)
    if not json.parse(json_output) then
        io.stderr:write("singbox-compiler: generated JSON is invalid, aborting\n")
        os.exit(1)
    end
    local f = io.open(TMP_CONFIG, "w")
    if not f then return false end
    f:write(json_output); f:close()
    return true
end

-- Pre-flight: never replace a working config with one the core refuses to
-- load. procd restarts sing-box on any change of RUN_CONFIG, so a bad file
-- means a dead core while the nft/tproxy rules still point at it.
local function core_accepts()
    local bin = io.open("/usr/bin/sing-box", "r")
    if not bin then return true end
    bin:close()
    local rc = os.execute("ENABLE_DEPRECATED_LEGACY_DNS_SERVERS=true ENABLE_DEPRECATED_OUTBOUND_DNS_RULE_ITEM=true " ..
        "ENABLE_DEPRECATED_MISSING_DOMAIN_RESOLVER=true /usr/bin/sing-box check -c " .. TMP_CONFIG ..
        " >/var/run/singbox_check.log 2>&1")
    return C.exec_ok(rc)
end

if write_tmp() then
    local ok = core_accepts()
    if not ok and #optional_undo > 0 then
        log_warn("core refused the config, retrying without optional features (DNS group, selection mode, VLESS encryption, BitTorrent condition): is the core too old?")
        for _, undo in ipairs(optional_undo) do undo() end
        if write_tmp() then ok = core_accepts() end
    end
    if not ok then
        os.execute("logger -t singbox-compiler \"ERROR: sing-box rejected the generated config, keeping the previous one: $(head -n1 /var/run/singbox_check.log | sed 's/.\\[[0-9;]*m//g' | cut -c1-200)\"")
        os.remove(TMP_CONFIG)
        os.exit(1)
    end
    os.execute("mv " .. TMP_CONFIG .. " " .. RUN_CONFIG)
end
