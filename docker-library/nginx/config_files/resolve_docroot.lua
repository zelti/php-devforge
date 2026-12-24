-- Derives the document root and the PHP-FPM backend from the host name.
--
-- Mirrors docker-library/httpd/config_files/resolve_docroot.lua. The logic is the
-- same; only the API differs, since this runs under OpenResty rather than mod_lua.
--
--   my-app--sites.phpforge.dev        -> public_html/sites/my-app     on the default
--   v2--api--sites.phpforge.dev       -> public_html/sites/api/v2
--   my-app--sites--p85.phpforge.dev   -> the same folder, on PHP 8.5
--
-- Segments are joined with "--" and read right to left, so the host reads like a
-- path in reverse.

local BASE = "/home/php-devforge/public_html"

-- nginx never reads .htaccess -- that is a design decision of nginx, not a
-- setting. But the one rule that matters for a framework is expressible here:
--
--     RewriteCond %{REQUEST_FILENAME} !-d     ->  try_files $uri $uri/ ...
--     RewriteCond %{REQUEST_FILENAME} !-f
--     RewriteRule ^ index.php [L]             ->  ... @front_controller
--
-- Those two conditions are literally what try_files means, so this translates
-- one rule instead of emulating mod_rewrite. Everything else in the file --
-- deny rules, auth, headers -- stays ignored, and always will.
--
-- Reading it per request rather than caching: the file is a few hundred bytes,
-- the page cache has it, and a dev environment where dropping a .htaccess in
-- takes effect immediately is worth more than the microseconds.
local function front_controller(docroot)
    local f = io.open(docroot .. "/.htaccess", "r")
    if not f then return "" end
    local body = f:read("*a") or ""
    f:close()

    for line in body:gmatch("[^\r\n]+") do
        if not line:match("^%s*#") then
            -- "RewriteRule ^ index.php [L]", "RewriteRule ^(.*)$ /index.php [L]".
            -- A target of "-" (Laravel sets headers that way) never matches.
            -- .php goes to the backend; anything else -- index.html for a built
            -- SPA -- is a file to serve. Both are front controllers; only one
            -- of them runs.
            local target = line:match("^%s*RewriteRule%s+%S+%s+/?([%w%._%-/]+%.%a+)")
            if target then return target end
        end
    end
    return ""
end

-- True for a directory or a symlink to one. Opening a directory succeeds but
-- reading it does not, which is enough to tell them apart without extra libraries.
local function is_dir(path)
    local f = io.open(path, "r")
    if not f then return false end
    local ok = f:read(1)
    f:close()
    return ok == nil
end


-- 83 -> 8.3
local function pretty(v)
    return v:sub(1, 1) .. "." .. v:sub(2)
end

-- Mirrors the Apache side: ENABLED_PROFILES is the COMPOSE_PROFILES line, so a
-- version missing from it has no container to reach. No php entry at all means
-- we cannot tell, and then serving as before beats refusing everything.
local function installed_versions()
    local enabled = ngx.var.enabled_profiles or ""
    if not enabled:find("php%d%d") then return nil end
    local list = {}
    for v in enabled:gmatch("php(%d%d)") do list[#list + 1] = v end
    table.sort(list)
    return list
end

local function has(list, ver)
    for _, v in ipairs(list) do if v == ver then return true end end
    return false
end

local function not_installed_page(ver, list, default)
    local have = {}
    for _, v in ipairs(list) do
        have[#have + 1] = pretty(v) .. (v == default and " (default)" or "")
    end

    ngx.status = 503
    ngx.header.content_type = "text/html; charset=utf-8"
    ngx.say([[<!doctype html>
<title>PHP ]] .. pretty(ver) .. [[ is not installed</title>
<style>
body{font:16px/1.6 system-ui,sans-serif;max-width:44rem;margin:4rem auto;padding:0 1.5rem}
code{background:#f4f4f5;padding:.15em .4em;border-radius:.25em}
p{color:#3f3f46}
</style>
<h1>PHP ]] .. pretty(ver) .. [[ is not installed</h1>
<p><code>]] .. (ngx.var.host or "") .. [[</code> asks for PHP ]] .. pretty(ver) .. [[,
but this environment serves ]] .. table.concat(have, ", ") .. [[.</p>
<p>Add it:</p>
<pre><code>forge php on ]] .. pretty(ver) .. [[</code></pre>
<p><code>forge php list</code> shows every version this project can install.</p>
]])
    return ngx.exit(ngx.HTTP_OK)
end


-- `forge app`: a program that serves HTTP itself (Go, Vite, a Node server),
-- running in one of our containers. forge writes /etc/forge-proxy/<name> with
-- "<service>:<port>", and <name>.<dev domain> is sent there instead of to a
-- folder. Both the name and the file's content are checked before use: the
-- name becomes a path, the content becomes the address we connect to.
local function app_name_ok(name)
    return (name:match("^[a-z0-9][a-z0-9%-]*[a-z0-9]$") or name:match("^[a-z0-9]$"))
           and not name:find("%-%-") and #name <= 63
end

local function app_target(host, dev_domain)
    if not host or not dev_domain then return nil end
    local name = host:lower():match("^([^%.]+)%." .. dev_domain:lower():gsub("([%.%-])", "%%%1") .. "$")
    if not name or not app_name_ok(name) then return nil end
    local f = io.open("/etc/forge-proxy/" .. name, "r")
    if not f then return nil end
    local line = f:read("*l") or ""
    f:close()
    local svc, port = line:match("^([a-z0-9]+dev):([0-9]+)$")
    port = tonumber(port)
    if not svc or not port or port < 1024 or port > 65535 then return nil end
    return svc .. ":" .. port
end

local host = ngx.var.host
local dev_domain = ngx.var.dev_domain
local default_version = ngx.var.php_version

ngx.var.docroot = BASE

if not host or not dev_domain or dev_domain == "" then
    return
end

-- Escape the dots, or "phpforge.dev" would match "phpforgeXdev" too.
local domain = dev_domain:gsub("%.", "%%.")

-- An app registered with `forge app` wins over a folder of the same name: hand
-- it to the @forge_app location, which proxies and skips the PHP and static
-- rules. That location has its own (empty) rewrite_by_lua, so this does not
-- run twice.
local app = app_target(host, dev_domain)
if app then
    ngx.var.forge_upstream = "http://" .. app
    return ngx.exec("@forge_app")
end

-- --pNN chooses the PHP version for this request. Exactly two digits, so a crafted
-- host cannot inject anything into the backend address.
local version
local path_only = host:match("^(.*)%-%-p([0-9][0-9])%." .. domain .. "$")
if path_only then
    _, version = host:match("^(.*)%-%-p([0-9][0-9])%." .. domain .. "$")
else
    path_only = host:match("^(.*)%." .. domain .. "$")
end

-- A tunnel's public hostname is not under dev_domain, so path_only stayed nil.
-- `forge tunnel` drops a symlink named after it under .tunnel/ (a sibling of
-- sites/, not nested in it) while the tunnel is up; if one matches, serve it
-- directly. Mirrors the Apache side down to the two guards: whoever is
-- calling supplies this host, and it is about to become part of a path.
local tunnel_docroot = nil
if not path_only and host:match("^[%w%.%-]+$") and not host:find("%.%.") then
    local alias = BASE .. "/.tunnel/" .. host
    if is_dir(alias) then
        tunnel_docroot = alias
        -- `forge tunnel add --protect`: the server config asks for Basic auth
        -- when this names a realm. Only on the tunnel branch.
        local m = io.open(alias .. ".auth", "r")
        if m then
            m:close()
            ngx.var.forge_auth = "forge"
        end
        -- The local name the app knows itself by, for tunnel-prepend.php to
        -- rewrite from. Same source and same guard as the Apache side: the SNI
        -- forge has cloudflared present (originServerName), believed only
        -- under dev_domain.
        local sni = ngx.var.ssl_server_name
        if sni and sni:match("^[%w%.%-]+$") and not sni:find("%.%.")
                and sni:match("%." .. domain .. "$") then
            ngx.var.tunnel_origin = sni:lower()
        end
        -- No --pNN is possible on a tunnel's own hostname, so a version
        -- pinned with `forge tunnel ... --php` lives in a same-named file
        -- next to the alias instead.
        local f = io.open(BASE .. "/.tunnel/" .. host .. ".php", "r")
        if f then
            local v = f:read("*l")
            f:close()
            if v and v:match("^[0-9][0-9]$") then version = v end
        end
    end
end

version = version or default_version
if version and version:match("^[0-9][0-9]$") then
    -- Only for .php: a static file needs no backend, and "/" reaches here again
    -- as /index.php through the index directive, which is where Apache checks too.
    local installed = installed_versions()
    if installed and ngx.var.uri:match("%.php$") and not has(installed, version) then
        return not_installed_page(version, installed, default_version)
    end
    ngx.var.php_backend = "php" .. version .. "dev"
end

-- The front-controller resolution below has to run for the tunnel branch too
-- -- unlike Apache's .htaccess, nginx never reads one on its own, so skipping
-- this here left every route but "/" 404 the day a tunnel host resolved a
-- docroot. Only the "nothing to serve" case still returns early.
if tunnel_docroot then
    ngx.var.docroot = tunnel_docroot
elseif not path_only or path_only == "" then
    return
else
    -- Split on "--" only. A plain "[^-]+" would split on every hyphen, so a project
    -- called my-app became sites/app/my instead of sites/my-app.
    -- \1 cannot appear in a host name, so it is a safe temporary separator.
    local parts = {}
    local marked = (path_only:gsub("%-%-", "\1"))
    for part in marked:gmatch("[^\1]+") do
        parts[#parts + 1] = part
    end

    -- Read right to left: the host is the path reversed.
    local reversed = {}
    for i = #parts, 1, -1 do
        reversed[#reversed + 1] = parts[i]
    end

    -- sites/ is a shortcut: anything linked in there gets a short host name. Tried
    -- first, with the full path from the root as the fallback, so both
    --   mi-app.dominio                   -> sites/mi-app
    --   public--mi-app--projects.dominio -> projects/mi-app/public
    -- keep working.
    local path = table.concat(reversed, "/")
    local shortcut = BASE .. "/sites/" .. path
    ngx.var.docroot = is_dir(shortcut) and shortcut or (BASE .. "/" .. path)
end

-- Off is a brake on the guessing, not a behaviour choice: with the rule read
-- from the project's own file, turning it off only breaks the app.
-- auto:   honour the rule the project declares in its own .htaccess
-- always: assume index.php is one, for a framework that ships no .htaccess --
--         Symfony without apache-pack, WordPress before permalinks are saved
-- off:    plain nginx, 404 for anything that is not a file
local function declare(target)
    if target == "" then return end
    if target:match("%.php$") then
        ngx.var.front_controller = target
    else
        ngx.var.front_file = "/" .. target
    end
end

if ngx.var.fc_mode == "always" then
    local declared = front_controller(ngx.var.docroot)
    if declared == "" and is_dir(ngx.var.docroot) then
        local f = io.open(ngx.var.docroot .. "/index.php", "r")
        if f then f:close(); declared = "index.php" end
    end
    declare(declared)
elseif ngx.var.fc_mode ~= "off" then
    declare(front_controller(ngx.var.docroot))
end
