-- resolve_docroot.lua
-- Script Lua simple para determinar docroot dinámico

require "apache2"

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

-- ENABLED_PROFILES is the COMPOSE_PROFILES line from .env, handed over by
-- docker-compose.yml. Versions are installed one profile at a time, so a version
-- that is not listed there has no container to proxy to.
--
-- No php entry at all means we cannot tell -- someone running compose by hand --
-- and then it is better to proxy and fail as before than to refuse everything.
local function installed_versions()
    local enabled = os.getenv("ENABLED_PROFILES") or ""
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

-- A tunnel's public hostname (trycloudflare.com, or a Cloudflare custom
-- domain) is not ours to name, so it is about to become part of a filesystem
-- path -- checked before it ever does. Also true of any ordinary dev_domain
-- host, but that path never reaches this check since it always matches first.
local function safe_host(host)
    return host:match("^[%w%.%-]+$") ~= nil and not host:find("%.%.")
end

-- The local name behind a tunnel request, or nil when this is not one. Only a
-- host with a .tunnel/ alias qualifies -- the same check silly_mapper uses to
-- serve it -- and only an SNI under DEV_DOMAIN is believed, so the most a
-- crafted handshake could do is name a different local site to rewrite from.
local function tunnel_origin(r, host, dev_domain)
    if host:match("%." .. dev_domain:gsub("%.", "%%.") .. "$") or not safe_host(host) then
        return nil
    end
    if not is_dir("/home/php-devforge/public_html/.tunnel/" .. host) then return nil end
    local ok, sni = pcall(function() return r:ssl_var_lookup("SSL_TLS_SNI") end)
    if not ok or not sni or sni == "" or not safe_host(sni) then return nil end
    if not sni:match("%." .. dev_domain:gsub("%.", "%%.") .. "$") then return nil end
    return sni:lower()
end

-- Answered from the translate-name hook, not from set_php_handler: a "/" reaches
-- PHP through mod_dir's DirectoryIndex, whose internal redirect throws away a body
-- written that late -- the request ends as an empty 200 on a directory. Translate
-- name runs before mod_dir, so this covers "/" and /index.php alike.
--
-- Without it the request proxies to a host that does not resolve and Apache
-- answers a bare 503, which says nothing about the one thing that is wrong.
local function not_installed_page(r, ver, list)
    local default = os.getenv("PHP_VERSION") or ""
    local have = {}
    for _, v in ipairs(list) do
        have[#have + 1] = pretty(v) .. (v == default and " (default)" or "")
    end

    r.status = 503
    r.content_type = "text/html; charset=utf-8"
    r:puts([[<!doctype html>
<title>PHP ]] .. pretty(ver) .. [[ is not installed</title>
<style>
body{font:16px/1.6 system-ui,sans-serif;max-width:44rem;margin:4rem auto;padding:0 1.5rem}
code{background:#f4f4f5;padding:.15em .4em;border-radius:.25em}
p{color:#3f3f46}
</style>
<h1>PHP ]] .. pretty(ver) .. [[ is not installed</h1>
<p><code>]] .. (r.hostname or "") .. [[</code> asks for PHP ]] .. pretty(ver) .. [[,
but this environment serves ]] .. table.concat(have, ", ") .. [[.</p>
<p>Add it:</p>
<pre><code>forge php on ]] .. pretty(ver) .. [[</code></pre>
<p><code>forge php list</code> shows every version this project can install.</p>
]])
    r:info("PHP " .. pretty(ver) .. " requested but not installed: " .. (r.hostname or ""))
    return apache2.DONE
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

function silly_mapper(r)
    local dev_domain = os.getenv("DEV_DOMAIN") 
    local host = r.hostname
    local docroot = "/home/php-devforge/public_html"
    
    
    -- Si DEV_DOMAIN no está configurada, salir
    if not dev_domain then
        r:err("ERROR: DEV_DOMAIN environment variable not set")
        return apache2.DECLINED
    end

    -- An app registered with `forge app` wins over a folder of the same name.
    -- Handed to mod_proxy here, in translate-name, so mod_dir, .htaccess and
    -- the PHP handler never see it. mod_proxy_http adds r.args itself.
    local target = app_target(host, dev_domain)
    if target then
        local upgrade = (r.headers_in["Upgrade"] or ""):lower()
        local scheme = (upgrade == "websocket") and "ws" or "http"
        r.headers_in["X-Forwarded-Proto"] = r.is_https and "https" or "http"
        r.filename = "proxy:" .. scheme .. "://" .. target .. r.uri
        r.handler = "proxy-server"
        r.proxyreq = apache2.PROXYREQ_REVERSE
        return apache2.OK
    end

    -- The whole host is unusable when its PHP version is not installed, static
    -- files included, so this is decided once here rather than per file type.
    local installed = installed_versions()
    if installed then
        local ver = host:match("%-%-p([0-9][0-9])%." .. dev_domain:gsub("%.", "%%.") .. "$")
                    or os.getenv("PHP_VERSION")
        if ver and ver:match("^[0-9][0-9]$") and not has(installed, ver) then
            return not_installed_page(r, ver, installed)
        end
    end
    
    local path_only = nil
    
    -- Primero intentar capturar con sufijo PHP (-p[numero])
    path_only = host:match("^(.*)%-%-p[0-9][0-9]%." .. dev_domain:gsub("%.", "%%.") .. "$")
    
    if not path_only then
        -- Si no tiene sufijo PHP, capturar el subdominio completo
        path_only = host:match("^(.*)%." .. dev_domain:gsub("%.", "%%.") .. "$")
    end

    -- A tunnel's public hostname is not under dev_domain, so path_only stayed
    -- nil. `forge tunnel` drops a symlink named after that hostname under
    -- .tunnel/ (a sibling of sites/, not nested in it -- unpublished projects
    -- can be tunnelled too) while the tunnel is up; if one matches, serve it
    -- directly instead of rewriting Host -- rewriting made the app build
    -- links to the dev-domain name instead of the address the phone actually
    -- visited.
    if not path_only and safe_host(host) then
        local alias = docroot .. "/.tunnel/" .. host
        if is_dir(alias) then
            -- `forge tunnel add --protect` drops <host>.auth next to the alias.
            -- devlocal-common.conf turns this into Basic auth. Only here, on
            -- the tunnel branch: the same site under DEV_DOMAIN stays open.
            local f = io.open(alias .. ".auth", "r")
            if f then
                f:close()
                r.subprocess_env["FORGE_TUNNEL_AUTH"] = "1"
            end
            r:set_document_root(alias)
            return apache2.DECLINED
        end
    end

    if path_only and path_only ~= "" then
        -- Manejar la lógica de reemplazo
        local final_path = path_only
                
        -- Determinar si usa -- o . como separador
        local path_parts = {}
        
        if string.find(final_path, "%-%-") then
            -- Split on "--" only. "[^%-%-]+" would split on every single hyphen,
            -- so a project named mi-app became sites/app/mi instead of sites/mi-app.
            -- \1 cannot appear in a hostname, so it is a safe temporary separator.
            local tmp = (final_path:gsub("%-%-", "\1"))
            for part in string.gmatch(tmp, "[^\1]+") do
                table.insert(path_parts, part)
            end
        else
            -- Usar separador . (punto)
            for part in string.gmatch(final_path, "[^%.]+") do
                table.insert(path_parts, part)
            end
        end
            
        -- Invertir el orden de las partes
        local reversed_parts = {}
        for i = #path_parts, 1, -1 do
            table.insert(reversed_parts, path_parts[i])
        end
        
        -- Construir el path final invertido
        final_path = table.concat(reversed_parts, "/")
                
        -- sites/ is a shortcut: anything linked in there gets a short host name.
        -- Tried first, with the full path from the root as the fallback, so both
        --   mi-app.dominio                  -> sites/mi-app
        --   public--mi-app--projects.dominio -> projects/mi-app/public
        -- keep working.
        local shortcut = docroot .. "/sites/" .. final_path
        if is_dir(shortcut) then
            docroot = shortcut
        else
            docroot = docroot .. "/" .. final_path
        end
    end
    
    -- Establecer el nuevo document root
    r:set_document_root(docroot)
    
    return apache2.DECLINED
end

-- Picks the PHP-FPM backend from the host: --pNN wins, else PHP_VERSION from .env.
-- Only two digits are captured, so the Host header cannot inject into the address.
function set_php_handler(r)
    if not r.filename or not r.filename:match("%.php$") then
        return apache2.DECLINED
    end

    -- mod_rewrite's per-directory hook is a fixup too, and it runs first. A
    -- front controller's .htaccess (Laravel, Symfony, WordPress...) rewrites to
    -- index.php from there, which leaves r.filename as "redirect:/index.php" --
    -- a marker, not a path. mod_proxy concatenates the handler with it, so the
    -- backend became "fcgi://phpNNdev:9000redirect:/index.php" and every URL
    -- except "/" died on a DNS lookup. The internal redirect that follows runs
    -- this hook again with the real file name, so declining here costs nothing.
    if r.filename:sub(1, 1) ~= "/" then
        return apache2.DECLINED
    end

    local dev_domain = os.getenv("DEV_DOMAIN")
    if not dev_domain then return apache2.DECLINED end

    local host = r.hostname
    local ver = host:match("%-%-p([0-9][0-9])%." .. dev_domain:gsub("%.", "%%.") .. "$")

    -- A tunnel's own hostname carries no --pNN suffix -- it is not ours to
    -- name -- so a version pinned with `forge tunnel ... --php` lives in a
    -- file dropped next to its .tunnel/ alias instead, keyed the same way.
    if not ver and safe_host(host) then
        local f = io.open("/home/php-devforge/public_html/.tunnel/" .. host .. ".php", "r")
        if f then
            ver = f:read("*l")
            f:close()
        end
    end

    -- Tells PHP this request came through a tunnel, and under which local
    -- name the app knows itself -- so tunnel-prepend.php can rewrite the
    -- stored base URL some apps (WordPress) put in every link and redirect.
    -- The local name is the SNI cloudflared presents: forge sets it to
    -- <name>.<DEV_DOMAIN> on every tunnel (originServerName), so nothing new
    -- is stored and tunnels made before this keep working. Set here, in the
    -- fixup, rather than in translate-name: an internal redirect (mod_dir,
    -- a front controller's .htaccess) renames earlier env vars to REDIRECT_*.
    local origin = tunnel_origin(r, host, dev_domain)
    if origin then
        r.subprocess_env["FORGE_TUNNEL_ORIGIN"] = origin
    end

    ver = ver or os.getenv("PHP_VERSION")

    -- No version means no handler, so Apache would serve the .php as text.
    if not ver or not ver:match("^[0-9][0-9]$") then
        r:err("PHP_VERSION missing or invalid; refusing to serve " .. r.filename)
        return 500
    end

    r.handler = "proxy:fcgi://php" .. ver .. "dev:9000"
    return apache2.DECLINED
end
