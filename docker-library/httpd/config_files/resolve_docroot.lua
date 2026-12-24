-- resolve_docroot.lua: the Apache side of forge_route.
--
-- What a host name means lives in forge_route.lua, shared with nginx. This file
-- only reads the request through mod_lua and applies the answer.

require "apache2"
local route = require "forge_route"

-- Answered from the translate-name hook, not from set_php_handler: a "/" reaches
-- PHP through mod_dir's DirectoryIndex, whose internal redirect throws away a body
-- written that late -- the request ends as an empty 200 on a directory. Translate
-- name runs before mod_dir, so this covers "/" and /index.php alike.
local function not_installed_page(r, ver, list, default)
    r.status = 503
    r.content_type = "text/html; charset=utf-8"
    r:puts(route.not_installed_html(r.hostname, ver, list, default))
    r:info("PHP " .. route.pretty(ver) .. " requested but not installed: " .. (r.hostname or ""))
    return apache2.DONE
end

function silly_mapper(r)
    local dev_domain = os.getenv("DEV_DOMAIN")
    if not dev_domain then
        r:err("ERROR: DEV_DOMAIN environment variable not set")
        return apache2.DECLINED
    end

    local ans = route.route({ host = r.hostname, dev_domain = dev_domain })

    -- Handed to mod_proxy here, in translate-name, so mod_dir, .htaccess and
    -- the PHP handler never see it. mod_proxy_http adds r.args itself.
    if ans.kind == "app" then
        local upgrade = (r.headers_in["Upgrade"] or ""):lower()
        local scheme = (upgrade == "websocket") and "ws" or "http"
        r.headers_in["X-Forwarded-Proto"] = r.is_https and "https" or "http"
        r.filename = "proxy:" .. scheme .. "://" .. ans.target .. r.uri
        r.handler = "proxy-server"
        r.proxyreq = apache2.PROXYREQ_REVERSE
        return apache2.OK
    end

    -- The whole host is unusable when its PHP version is not installed, static
    -- files included, so this is decided once here rather than per file type.
    local default = os.getenv("PHP_VERSION")
    local ver = ans.php or default
    local missing = route.missing_version(ver, os.getenv("ENABLED_PROFILES"))
    if missing then
        return not_installed_page(r, ver, missing, default or "")
    end

    -- devlocal-common.conf turns this into Basic auth. Only on the tunnel
    -- branch: the same site under DEV_DOMAIN stays open.
    if ans.kind == "tunnel" and ans.protected then
        r.subprocess_env["FORGE_TUNNEL_AUTH"] = "1"
    end

    r:set_document_root(ans.docroot)
    return apache2.DECLINED
end

-- Picks the PHP-FPM backend from the host: --pNN wins, then a tunnel's pinned
-- version, else PHP_VERSION from .env. Only two digits are ever accepted, so the
-- Host header cannot inject into the address.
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
    local _, ver = route.split_host(host, dev_domain)

    if not ver then
        local t = route.tunnel(host, dev_domain)
        if t then
            ver = t.php
            -- Tells PHP this request came through a tunnel, and under which
            -- local name the app knows itself. Set here, in the fixup, rather
            -- than in translate-name: an internal redirect (mod_dir, a front
            -- controller's .htaccess) renames earlier env vars to REDIRECT_*.
            local ok, sni = pcall(function() return r:ssl_var_lookup("SSL_TLS_SNI") end)
            local origin = ok and route.tunnel_origin(sni, dev_domain)
            if origin then
                r.subprocess_env["FORGE_TUNNEL_ORIGIN"] = origin
            end
        end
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
