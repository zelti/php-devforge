-- forge_route: how a host name becomes something to serve.
--
-- One module for both web servers. Apache (mod_lua, Lua 5.4) and nginx
-- (OpenResty, LuaJIT, Lua 5.1) each keep a small adapter that reads the request
-- through its own API, asks this module, and applies the answer: a folder, an
-- app to proxy to, or a page saying a PHP version is not installed. The rules
-- used to be written twice, and the two copies had drifted -- nginx never split
-- on "." -- which is what this is for.
--
-- Pure Lua in the subset both runtimes share, no server API and no os.getenv
-- (OpenResty hides the environment unless nginx.conf declares each variable):
-- everything arrives as an argument. That is also what lets
-- .github/scripts/route-test.lua run it with plain lua and luajit.
--
-- No per-request state at module level: both servers keep a module loaded
-- across requests.

local M = {}

-- Overridden by the tests; the servers use these.
M.BASE = "/home/php-devforge/public_html"
M.PROXY_DIR = "/etc/forge-proxy"

-- True for a directory or a symlink to one. Opening a directory succeeds but
-- reading it does not, which is enough to tell them apart without extra libraries.
function M.is_dir(path)
    local f = io.open(path, "r")
    if not f then return false end
    local ok = f:read(1)
    f:close()
    return ok == nil
end

local function first_line(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local line = f:read("*l")
    f:close()
    return line
end

local function exists(path)
    local f = io.open(path, "r")
    if not f then return false end
    f:close()
    return true
end

-- 83 -> 8.3
function M.pretty(v)
    return v:sub(1, 1) .. "." .. v:sub(2)
end

-- Every magic character, so DEV_DOMAIN is matched as written: escaping only the
-- dots let "my-dev.test" turn into a pattern where "-" means "zero or more".
function M.escape(s)
    return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

-- A host that is about to become part of a filesystem path: a tunnel's public
-- name is not ours to choose, so it is checked before it ever does.
function M.safe_host(host)
    return host ~= nil and host:match("^[%w%.%-]+$") ~= nil and not host:find("%.%.")
end

local function version_ok(v)
    return v ~= nil and v:match("^[0-9][0-9]$") ~= nil
end

-- ENABLED_PROFILES is the COMPOSE_PROFILES line from .env, handed over by
-- docker-compose.yml. Versions are installed one profile at a time, so a version
-- that is not listed there has no container to proxy to.
--
-- No php entry at all means we cannot tell -- someone running compose by hand --
-- and then it is better to proxy and fail as before than to refuse everything.
function M.installed_versions(enabled)
    enabled = enabled or ""
    if not enabled:find("php%d%d") then return nil end
    local list = {}
    for v in enabled:gmatch("php(%d%d)") do list[#list + 1] = v end
    table.sort(list)
    return list
end

function M.has(list, ver)
    for _, v in ipairs(list) do if v == ver then return true end end
    return false
end

-- Whether a version can be served: nil when it can (or when we cannot tell),
-- else the installed list, for the page that says so.
function M.missing_version(ver, enabled)
    local installed = M.installed_versions(enabled)
    if installed and version_ok(ver) and not M.has(installed, ver) then
        return installed
    end
    return nil
end

-- `forge app`: a program that serves HTTP itself (Go, Vite, a Node server),
-- running in one of our containers. forge writes PROXY_DIR/<name> with
-- "<service>:<port>", and <name>.<dev domain> is sent there instead of to a
-- folder. Both the name and the file's content are checked before use: the
-- name becomes a path, the content becomes the address we connect to.
function M.app_name_ok(name)
    return (name:match("^[a-z0-9][a-z0-9%-]*[a-z0-9]$") or name:match("^[a-z0-9]$")) ~= nil
           and not name:find("%-%-") and #name <= 63
end

function M.app_target(host, dev_domain)
    if not host or not dev_domain or dev_domain == "" then return nil end
    local name = host:lower():match("^([^%.]+)%." .. M.escape(dev_domain:lower()) .. "$")
    if not name or not M.app_name_ok(name) then return nil end
    local line = first_line(M.PROXY_DIR .. "/" .. name) or ""
    local svc, port = line:match("^([a-z0-9]+dev):([0-9]+)$")
    port = tonumber(port)
    if not svc or not port or port < 1024 or port > 65535 then return nil end
    return svc .. ":" .. port
end

-- A host under dev_domain, taken apart: the path part (still reversed, still
-- joined) and the --pNN version, if it has one. nil when it is not ours.
function M.split_host(host, dev_domain)
    if not host or not dev_domain or dev_domain == "" then return nil end
    local domain = M.escape(dev_domain)
    local path, ver = host:match("^(.*)%-%-p([0-9][0-9])%." .. domain .. "$")
    if path then return path, ver end
    return host:match("^(.*)%." .. domain .. "$"), nil
end

-- The folder a path part names. Read right to left: the host is the path
-- reversed. Segments are split on "--", or on "." when there is no "--".
--
-- On "--" only, never on a single hyphen: a project named mi-app became
-- sites/app/mi the day a pattern did that. \1 cannot appear in a host name, so
-- it is a safe temporary separator.
--
-- sites/ is a shortcut: anything linked in there gets a short host name. Tried
-- first, with the full path from the root as the fallback, so both
--   mi-app.dominio                   -> sites/mi-app
--   public--mi-app--projects.dominio -> projects/mi-app/public
-- keep working.
function M.docroot(path)
    if not path or path == "" then return M.BASE end
    local parts = {}
    local marked
    if path:find("%-%-") then
        marked = (path:gsub("%-%-", "\1"))
    else
        marked = (path:gsub("%.", "\1"))
    end
    for part in marked:gmatch("[^\1]+") do parts[#parts + 1] = part end
    local reversed = {}
    for i = #parts, 1, -1 do reversed[#reversed + 1] = parts[i] end
    local rel = table.concat(reversed, "/")
    local shortcut = M.BASE .. "/sites/" .. rel
    if M.is_dir(shortcut) then return shortcut end
    return M.BASE .. "/" .. rel
end

-- A tunnel's public hostname is not under dev_domain. `forge tunnel` drops a
-- symlink named after it under .tunnel/ (a sibling of sites/, not nested in it:
-- unpublished projects can be tunnelled too) while the tunnel is up. Served
-- directly rather than by rewriting Host -- rewriting made the app build links
-- to the dev-domain name instead of the address the phone actually visited.
--
-- Returns nil, or a table:
--   docroot    the alias
--   protected  `forge tunnel add --protect` dropped <host>.auth next to it
--   php        a version pinned with `forge tunnel ... --php`, in <host>.php:
--              a tunnel's own hostname has no room for --pNN
function M.tunnel(host, dev_domain)
    if not M.safe_host(host) then return nil end
    if dev_domain and dev_domain ~= "" and host:match("%." .. M.escape(dev_domain) .. "$") then
        return nil
    end
    local alias = M.BASE .. "/.tunnel/" .. host
    if not M.is_dir(alias) then return nil end
    local php = first_line(alias .. ".php")
    return {
        docroot = alias,
        protected = exists(alias .. ".auth"),
        php = version_ok(php) and php or nil,
    }
end

-- The local name behind a tunnel request, for tunnel-prepend.php to rewrite the
-- stored base URL some apps (WordPress) put in every link. It is the SNI
-- cloudflared presents: forge sets it to <name>.<DEV_DOMAIN> on every tunnel
-- (originServerName). Only an SNI under DEV_DOMAIN is believed, so the most a
-- crafted handshake could do is name a different local site to rewrite from.
function M.tunnel_origin(sni, dev_domain)
    if not sni or sni == "" or not M.safe_host(sni) then return nil end
    if not dev_domain or dev_domain == "" then return nil end
    if not sni:match("%." .. M.escape(dev_domain) .. "$") then return nil end
    return sni:lower()
end

-- Everything a request needs decided, in one answer. The adapters apply it.
--
--   { kind = "app",    target = "godev:8090" }
--   { kind = "tunnel", docroot, protected, php, origin }
--   { kind = "site",   docroot, php }           php from --pNN, or nil
--   { kind = "none",   docroot = BASE }         nothing of ours
--
-- req: host, dev_domain, sni (only read for tunnels).
function M.route(req)
    local host, dev_domain = req.host, req.dev_domain
    if not host or not dev_domain or dev_domain == "" then
        return { kind = "none", docroot = M.BASE }
    end

    -- An app registered with `forge app` wins over a folder of the same name.
    local target = M.app_target(host, dev_domain)
    if target then return { kind = "app", target = target } end

    local path, ver = M.split_host(host, dev_domain)
    if path and path ~= "" then
        return { kind = "site", docroot = M.docroot(path), php = ver }
    end

    local t = not path and M.tunnel(host, dev_domain)
    if t then
        t.kind = "tunnel"
        t.origin = M.tunnel_origin(req.sni, dev_domain)
        return t
    end

    return { kind = "none", docroot = M.BASE, php = ver }
end

-- The page for a host that asks for a version this environment does not run.
-- Without it the request proxies to a host that does not resolve and the
-- server answers a bare 503, which says nothing about the one thing that is
-- wrong.
function M.not_installed_html(host, ver, list, default)
    local have = {}
    for _, v in ipairs(list) do
        have[#have + 1] = M.pretty(v) .. (v == default and " (default)" or "")
    end
    local p = M.pretty(ver)
    return [[<!doctype html>
<title>PHP ]] .. p .. [[ is not installed</title>
<style>
body{font:16px/1.6 system-ui,sans-serif;max-width:44rem;margin:4rem auto;padding:0 1.5rem}
code{background:#f4f4f5;padding:.15em .4em;border-radius:.25em}
p{color:#3f3f46}
</style>
<h1>PHP ]] .. p .. [[ is not installed</h1>
<p><code>]] .. (host or "") .. [[</code> asks for PHP ]] .. p .. [[,
but this environment serves ]] .. table.concat(have, ", ") .. [[.</p>
<p>Add it:</p>
<pre><code>forge php on ]] .. p .. [[</code></pre>
<p><code>forge php list</code> shows every version this project can install.</p>
]]
end

return M
