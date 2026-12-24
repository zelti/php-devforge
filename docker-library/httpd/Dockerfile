FROM debian:bookworm
LABEL maintainer="Yostin Vargas"

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=America/Santiago

# Optimizar APT y paquetes base
RUN echo "APT::Install-Recommends false;" >> /etc/apt/apt.conf.d/00recommends \
    && echo "APT::Install-Suggests false;" >> /etc/apt/apt.conf.d/00recommends \
    && echo "APT::AutoRemove::RecommendsImportant false;" >> /etc/apt/apt.conf.d/00recommends \
    && echo "APT::AutoRemove::SuggestsImportant false;" >> /etc/apt/apt.conf.d/00recommends \
    && apt-get -qq update \
    && apt-get -yqq upgrade \
    && apt-get -yqq --no-install-recommends install \
    curl vim nano-tiny apt-transport-https ca-certificates jq openssl cron \
    apache2 apache2-utils lua5.4  \
    && apt-get clean -y \
    && apt-get -qqy autoremove \
    && rm -rf /var/lib/apt/lists/*

# Copiar configuraciones y scripts

RUN mkdir -p /etc/apache2/lua \
    && mkdir -p /etc/apache2/ssl \
    && mkdir -p /etc/apache2/snippets

COPY config_files/resolve_docroot.lua /etc/apache2/lua/resolve_docroot.lua
# Shared with nginx: docker-library/lua, handed in as the "lua" build context
# (docker-compose.yml's additional_contexts, publish.yml's build-contexts).
# hadolint ignore=DL3022
COPY --from=lua forge_route.lua /etc/apache2/lua/forge_route.lua
#Shared vhost body
COPY config_files/devlocal-common.conf /etc/apache2/snippets/devlocal-common.conf
#Sites
COPY config_files/devlocal.conf /etc/apache2/sites-available/devlocal.conf
COPY config_files/devlocal_https.conf /etc/apache2/sites-available/devlocal_https.conf
COPY config_files/010-mail.conf /etc/apache2/sites-available/010-mail.conf
#config
COPY config_files/php-fpm.conf /etc/apache2/conf-available/php-fpm.conf

RUN a2enmod http2 rewrite headers ssl actions proxy_fcgi alias proxy_http proxy_wstunnel lua \
    && a2enconf php-fpm \
    && a2ensite devlocal \
    && a2ensite devlocal_https \
    && a2ensite 010-mail 


# Crear usuario de desarrollo php-devforge
RUN useradd -m -d /home/php-devforge -s /bin/bash php-devforge \
    && sed -i -e "s/umask 022/umask 002/g" /home/php-devforge/.bashrc

# Ajustar permisos de Apache para php-devforge
RUN chown -R php-devforge:www-data /var/www/ /home/php-devforge \
    && chmod -R 775 /var/www/ /home/php-devforge


RUN chown root:www-data /etc/apache2/sites-available/*.conf \
    && chmod 664 /etc/apache2/sites-available/*.conf

WORKDIR /home/php-devforge

EXPOSE 80 443

COPY config_files/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["apache2ctl", "-D", "FOREGROUND"]
