# nginx configuration, via OpenResty.
#
# OpenResty, not plain nginx: the document root and the PHP backend are derived
# from the host name in Lua, which stock nginx cannot do. Swapping the base image
# for nginx:alpine will not work.
#
# ${DEV_DOMAIN} and ${PHP_VERSION} are substituted by envsubst at container start.

# forge_route.lua, required by resolve_docroot.lua. The ";;" keeps OpenResty's
# own modules on the path.
lua_package_path "/etc/nginx/lua/?.lua;;";

gzip on;
gzip_buffers 16 8k;
gzip_comp_level 5;
gzip_disable "msie6";
gzip_min_length 1000;
gzip_http_version 1.0;
gzip_proxied any;
gzip_types text/plain application/javascript application/x-javascript text/javascript text/xml text/css image/svg+xml;
gzip_vary on;

# The backend used to be picked by a map listing every version, which meant editing
# this file to add one. resolve_docroot.lua sets it from the host instead.

# For `forge app` (common_server_config): keep a websocket upgrade, and let
# ordinary requests keep their connection alive. Only valid at http level.
map $http_upgrade $forge_connection_upgrade {
    default upgrade;
    ''      '';
}

# Mail catcher UI. nginx prefers an exact server_name over a regex one regardless
# of order, so this wins over the wildcard below without needing a load-order trick
# the way Apache does.
server {
    listen 80;
    listen 443 ssl;
    http2 on;
    server_name mail.${DEV_DOMAIN};
    ssl_certificate     ${SSL_CERT};
    ssl_certificate_key ${SSL_KEY};
    location / {
        resolver 127.0.0.11 ipv6=off valid=10s;
        set $mail "mailpit:8025";
        proxy_pass http://$mail;
        proxy_set_header Host $host;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}

server {
    listen 80;
    server_name ~^(?<subdomains>.+)\.${DEV_DOMAIN}$;
    include /etc/nginx/snippets/common_server_config.conf;
}

server {
    listen 443 ssl;
    http2 on;
    server_name ~^(?<subdomains>.+)\.${DEV_DOMAIN}$;
    ssl_certificate     ${SSL_CERT};
    ssl_certificate_key ${SSL_KEY};
    include /etc/nginx/snippets/common_server_config.conf;
}

# Catch-all for a tunnel's own hostname (trycloudflare.com, or a Cloudflare
# custom domain) -- it matches neither block above, since it is not under
# DEV_DOMAIN. Without this, nginx's implicit default for an unmatched name is
# whichever server block is *first in the file*, which is Mailpit's -- the
# same failure shape task 55 found and fixed on the Apache side.
server {
    listen 80 default_server;
    include /etc/nginx/snippets/common_server_config.conf;
}

server {
    listen 443 ssl default_server;
    http2 on;
    ssl_certificate     ${SSL_CERT};
    ssl_certificate_key ${SSL_KEY};
    include /etc/nginx/snippets/common_server_config.conf;
}
