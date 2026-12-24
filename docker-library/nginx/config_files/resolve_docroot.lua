-- resolve_docroot.lua: the nginx side of forge_route.
--
-- What a host name means lives in forge_route.lua, shared with Apache. This
-- file only reads the request through OpenResty and applies the answer, plus
-- the one thing only nginx needs: the front controller, below.
--
--   my-app--sites.phpforge.dev        -> public_html/sites/my-app     on the default
--   v2--api--sites.phpforge.dev       -> public_html/sites/api/v2
--   my-app--sites--p85.phpforge.dev   -> the same folder, on PHP 8.5

local route = require "forge_route"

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

local host = ngx.var.host
local dev_domain = ngx.var.dev_domain
local default_version = ngx.var.php_version

ngx.var.docroot = route.BASE

local ans = route.route({ host = host, dev_domain = dev_domain, sni = ngx.var.ssl_server_name })

-- Hand an app to the @forge_app location, which proxies and skips the PHP and
-- static rules. That location has its own (empty) rewrite_by_lua, so this
-- does not run twice.
if ans.kind == "app" then
    ngx.var.forge_upstream = "http://" .. ans.target
    return ngx.exec("@forge_app")
end

if ans.kind == "tunnel" then
    -- `forge tunnel add --protect`: the server config asks for Basic auth
    -- when this names a realm. Only on the tunnel branch.
    if ans.protected then ngx.var.forge_auth = "forge" end
    if ans.origin then ngx.var.tunnel_origin = ans.origin end
end

local version = ans.php or default_version
if version and version:match("^[0-9][0-9]$") then
    -- Only for .php: a static file needs no backend, and "/" reaches here again
    -- as /index.php through the index directive, which is where Apache checks too.
    local missing = ngx.var.uri:match("%.php$")
        and route.missing_version(version, ngx.var.enabled_profiles)
    if missing then
        ngx.status = 503
        ngx.header.content_type = "text/html; charset=utf-8"
        ngx.say(route.not_installed_html(host, version, missing, default_version))
        return ngx.exit(ngx.HTTP_OK)
    end
    ngx.var.php_backend = "php" .. version .. "dev"
end

-- Nothing of ours to serve. Everything else -- the tunnel branch included --
-- goes on to the front controller: nginx never reads a .htaccess on its own,
-- so skipping it on a tunnel left every route but "/" 404 once.
if ans.kind == "none" then return end
ngx.var.docroot = ans.docroot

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
    if declared == "" and route.is_dir(ngx.var.docroot) then
        local f = io.open(ngx.var.docroot .. "/index.php", "r")
        if f then f:close(); declared = "index.php" end
    end
    declare(declared)
elseif ngx.var.fc_mode ~= "off" then
    declare(front_controller(ngx.var.docroot))
end
