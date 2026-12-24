-- forge_route.lua against a throwaway tree, with no web server: run with both
-- lua5.4 (what mod_lua embeds) and luajit (what OpenResty does), since the
-- module has to stay in the subset the two share.
--
--   lua5.4 .github/scripts/route-test.lua
--   luajit .github/scripts/route-test.lua

local here = arg[0]:match("^(.*)/[^/]*$") or "."
package.path = here .. "/../../docker-library/lua/?.lua;" .. package.path
local route = require "forge_route"

local root = os.tmpname()
os.remove(root)
-- os.execute answers true in 5.4 and 0 in 5.1.
local function sh(cmd) local ok = os.execute(cmd); assert(ok == true or ok == 0, cmd) end
local function write(path, text)
    local f = assert(io.open(path, "w")); f:write(text); f:close()
end

sh("mkdir -p " .. root .. "/www/sites " .. root .. "/www/projects/shop/public "
   .. root .. "/www/.tunnel " .. root .. "/proxy")
sh("ln -s ../projects/shop/public " .. root .. "/www/sites/shop")
sh("ln -s ../projects/shop/public " .. root .. "/www/.tunnel/shop.example.com")
write(root .. "/www/.tunnel/shop.example.com.auth", "")
write(root .. "/www/.tunnel/shop.example.com.php", "83\n")
sh("ln -s ../projects/shop/public " .. root .. "/www/.tunnel/bad-pin.example.com")
write(root .. "/www/.tunnel/bad-pin.example.com.php", "8.3; rm\n")
write(root .. "/proxy/api", "godev:8090\n")
write(root .. "/proxy/evil", "127.0.0.1:22\n")
write(root .. "/proxy/low", "godev:80\n")

route.BASE = root .. "/www"
route.PROXY_DIR = root .. "/proxy"
local W = route.BASE

local fails, n = 0, 0
local function eq(got, want, what)
    n = n + 1
    if got ~= want then
        fails = fails + 1
        print(("FAIL  %s: got %s, want %s"):format(what, tostring(got), tostring(want)))
    end
end

local D = "phpforge.dev"
local function r(host, sni) return route.route({ host = host, dev_domain = D, sni = sni }) end

-- folders
eq(r("shop." .. D).docroot, W .. "/sites/shop", "sites/ shortcut")
eq(r("public--shop--projects." .. D).docroot, W .. "/projects/shop/public", "full path, reversed")
eq(r("public.shop.projects." .. D).docroot, W .. "/projects/shop/public", "dots split when there is no --")
eq(r("my-app--sites." .. D).docroot, W .. "/sites/my-app", "a single hyphen is not a separator")
eq(r("shop--p85." .. D).docroot, W .. "/sites/shop", "--pNN is not part of the path")
eq(r("shop--p85." .. D).php, "85", "--pNN is the version")
eq(r("shop." .. D).php, nil, "no --pNN, no version")
eq(r("shop." .. D).kind, "site", "a folder is a site")
eq(r("shop.phpforgeXdev").kind, "none", "the domain's dots are literal")
eq(r("other.test").kind, "none", "not ours")
eq(route.route({ host = "shop." .. D }).kind, "none", "no DEV_DOMAIN, nothing decided")

-- a domain with a dash: once a pattern, "-" meant "zero or more"
local DD = "my-dev.test"
eq(route.route({ host = "shop." .. DD, dev_domain = DD }).docroot, W .. "/sites/shop", "dashed domain")
eq(route.route({ host = "shop.mydev.test", dev_domain = DD }).kind, "none", "dashed domain is literal")
eq(route.route({ host = "api." .. DD, dev_domain = DD }).kind, "app", "app under a dashed domain")

-- apps
local a = r("api." .. D)
eq(a.kind, "app", "an app wins"); eq(a.target, "godev:8090", "its target")
eq(r("API." .. D).target, "godev:8090", "host case does not matter")
eq(r("evil." .. D).kind, "site", "a proxy file that is not service:port is ignored")
eq(r("low." .. D).kind, "site", "a port under 1024 is ignored")
eq(r("a--b." .. D).kind, "site", "-- is never an app name")
eq(route.app_name_ok("x"), true, "one letter is a name")
eq(route.app_name_ok("-x"), false, "no leading dash")
eq(route.app_name_ok(("a"):rep(64)), false, "63 at most")

-- tunnels
local t = r("shop.example.com", "shop." .. D)
eq(t.kind, "tunnel", "a tunnel alias")
eq(t.docroot, W .. "/.tunnel/shop.example.com", "served from the alias")
eq(t.protected, true, "--protect")
eq(t.php, "83", "--php pin")
eq(t.origin, "shop." .. D, "origin from the SNI")
eq(r("shop.example.com", "evil.com").origin, nil, "an SNI outside DEV_DOMAIN is not believed")
eq(r("shop.example.com", "a..b." .. D).origin, nil, "nor a malformed one")
eq(r("bad-pin.example.com").php, nil, "a pin that is not two digits is ignored")
eq(r("bad-pin.example.com").protected, false, "no .auth, not protected")
eq(r("nope.example.com").kind, "none", "no alias, nothing")
eq(r("../../etc.example.com").kind, "none", "a host that is not a name never becomes a path")
eq(r("a..b.example.com").kind, "none", "nor one with ..")

-- versions
eq((route.missing_version("83", "php84,mail") or {})[1], "84", "83 missing: lists what is installed")
eq(route.missing_version("84", "php84,mail"), nil, "installed")
eq(route.missing_version("83", "mail"), nil, "no php profile: cannot tell, so serve")
eq(route.missing_version("8x", "php84"), nil, "not a version: not this check's business")
local html = route.not_installed_html("x." .. D, "83", { "84", "85" }, "85")
eq(html:find("PHP 8.3 is not installed", 1, true) ~= nil, true, "page names the version")
eq(html:find("8.4, 8.5 (default)", 1, true) ~= nil, true, "page lists what is installed")
eq(route.escape("a.b-c"), "a%.b%-c", "escape")

os.execute("rm -rf " .. root)
print(("%d checks, %d failed (%s)"):format(n, fails, _VERSION .. (jit and (" / " .. jit.version) or "")))
os.exit(fails == 0 and 0 or 1)
