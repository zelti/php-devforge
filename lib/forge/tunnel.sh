# shellcheck shell=bash
# Public tunnels: the quick one, and fixed hostnames on your own domains.
# Sourced by bin/forge from the repo root. Definitions only; the helpers they
# call (info/warn/err, need_env, is_on...) are bin/forge's own.

# ── Public tunnels ──────────────────────────────────────────────────────────
#
# Two shapes, and the difference is only whether you hand over credentials:
#
#   forge tunnel [folder]   nobody's account, random *.trycloudflare.com URL,
#                           foreground, gone when you close the window
#   forge tunnel add ...    your own Cloudflare domain, a hostname that stays,
#                           several sites at once, running in the background
#
# Both go to the web server's HTTPS port and not to port 80, and that is the
# whole trick. Reached over plain HTTP the app sees no TLS, so frameworks build
# http:// links while the browser is on https://: mixed content gets blocked, or
# the redirects loop. The usual cure is editing the app's proxy settings, which
# is work this has no business asking for. Over 443 PHP gets HTTPS=on for real
# and nothing in the app needs to change.
#
# The self-signed certificate is not in the way: cloudflared is told not to
# verify it, and no phone ever sees it, because the public TLS is Cloudflare's
# own. The HSTS that Chrome pins on every .dev name never comes up either, since
# the browser is visiting trycloudflare.com or your domain, not .phpforge.dev.
#
# --allowed-mail (quick mode only -- the named mode's equivalent is a full
# Cloudflare Access policy, a dashboard thing this does not manage) is a
# straight pass-through to cloudflared itself, added in 2026.9.3: a visitor
# types that email, gets a one-time PIN from Cloudflare, and the app never
# sees any of it. Nothing of ours to validate -- cloudflared rejects a bad
# address or pattern on its own.
TUNNEL_NAME="php-devforge"
TUNNEL_DIR="custom/cloudflared"
TUNNEL_CONFIG="$TUNNEL_DIR/config.yml"
TUNNEL_SITES="$TUNNEL_DIR/sites"
TUNNEL_IMAGE="cloudflare/cloudflared:latest"
# `forge tunnel auth set` writes it; mounted read-only into the web server at
# /etc/forge-tunnel/htpasswd. A bcrypt hash, never the password.
TUNNEL_HTPASSWD="$TUNNEL_DIR/htpasswd"
WEB_IMAGE="ghcr.io/zelti/php-devforge/apache:dev"
CLOUDFLARED_HOME="${HOME}/.cloudflared"

dev_domain() { sed -ne 's/^DEV_DOMAIN=//p' .env 2>/dev/null; }

# The network compose puts everything on. Named after the project, which is a
# fixed literal in .env rather than the directory name.
compose_network() {
    local p; p="$(sed -ne 's/^COMPOSE_PROJECT_NAME=//p' .env 2>/dev/null)"
    printf '%s_default\n' "${p:-php-devforge}"
}

# nginx replaces apachedev rather than adding to it -- profile_note() says so,
# and both want ports 80 and 443 -- so the tunnel has to follow whichever is on.
# Naming one of them outright is what broke the hand-written script this
# replaces the day someone switched.
web_container() { if is_on nginx; then echo nginxdev; else echo apachedev; fi; }

sites_dir() { printf '%s/sites\n' "$(projects_dir)"; }
published() { ls "$(sites_dir)" 2>/dev/null | tr '\n' ' '; }

# Sibling of sites/, not nested inside it: sites/ is what you publish by
# hand with `forge link`; .tunnel/ is what `forge tunnel` manages on its own,
# and the two should not have to know about each other.
tunnel_dir() { printf '%s/.tunnel\n' "$(projects_dir)"; }

# What to tunnel: an explicit path (exactly like `forge link <path>`), an
# existing sites/ shortcut (kept working as a convenience, never required),
# or -- with no argument -- the directory you are standing in. Unlike the
# need_site() this replaced, it never requires sites/: .tunnel/ points
# straight at the project, so nothing has to be published there first.
tunnel_target() {
    local arg="${1:-.}" root abs
    root="$(sed -ne 's/^PROJECTS_DIR=//p' .env)"

    abs="$(cd "$INVOCATION_DIR" && cd "$arg" 2>/dev/null && pwd)" || {
        if [ -n "${1:-}" ] && [ -e "$(sites_dir)/$1" ]; then
            abs="$(cd "$(sites_dir)/$1" 2>/dev/null && pwd)" || { err "Broken link: sites/$1"; exit 1; }
        else
            err "No such folder: $arg"
            [ -n "${1:-}" ] && echo "  Published:  $(published)" >&2
            exit 1
        fi
    }

    case "$abs/" in
        "$root"/*) ;;
        *) err "That folder is outside $root, so the containers cannot reach it."; exit 1 ;;
    esac

    printf '%s\n' "$abs"
}

# Same naming rule cmd_link uses: frameworks all point at .../public, so the
# folder name alone is useless -- fall back to the project directory above it.
# Cosmetic only here (shown in messages, and as the SNI cloudflared presents);
# nothing in the tunnel mechanism depends on it being unique.
tunnel_name() {
    local name; name="$(basename "$1")"
    case "$name" in
        public|web|htdocs|public_html|www) name="$(basename "$(dirname "$1")")" ;;
    esac
    printf '%s\n' "$name"
}

# --php's argument: a real version, and one actually installed -- otherwise
# the failure would show up later as a broken proxy behind the tunnel instead
# of a clear message now.
tunnel_require_installed() {
    local v; v="$(normalise "$1")"
    grep -qx "$v" <<<"$(installed_versions)" || {
        err "PHP $(pretty <<<"$v") is not installed."
        echo "  Install it:  forge php on $(pretty <<<"$v")" >&2
        exit 1
    }
    printf '%s\n' "$v"
}

# cloudflared against your account. ~/.cloudflared is where it keeps the login
# certificate and one credentials file per tunnel; mounting it read-write is the
# whole reason this wrapper is separate from the read-only one in compose.
tunnel_cf() {
    # mkdir'd here on purpose: a missing bind-mount source is created by the
    # Docker daemon, which runs as root, and cloudflared then cannot write its
    # own cert into a directory it does not own. Running the real command as
    # root sidesteps a mismatch inside the image itself: it declares user
    # 65532 at runtime, but ships /home/nonroot owned by uid 1000, so no
    # single --user satisfies both. HOME is set to match the mountpoint, since
    # that is where cloudflared looks for its cert unless told otherwise.
    mkdir -p "$CLOUDFLARED_HOME"
    local tty=(); [ -t 0 ] && [ -t 1 ] && tty=(-it)
    docker run --rm "${tty[@]+"${tty[@]}"}" \
        --user 0:0 \
        -e HOME=/home/nonroot \
        -v "${CLOUDFLARED_HOME}:/home/nonroot/.cloudflared" \
        "$TUNNEL_IMAGE" "$@"

    # Whatever it just wrote is root's. Handed back with a throwaway
    # container instead of `sudo` on the host -- and made group/other
    # readable too, since the background cloudflared service in
    # docker-compose.override.yml reads these same files as its image's own
    # default user (65532), not yours and not root.
    docker run --rm -v "${CLOUDFLARED_HOME}:/data" alpine \
        sh -c "chown -R $(id -u):$(id -g) /data && chmod -R u+rwX,go+rX /data"
}

need_login() {
    [ -f "${CLOUDFLARED_HOME}/cert.pem" ] && return 0
    err "Not logged in to Cloudflare."
    echo "  Run:  forge tunnel login <yourdomain.com>" >&2
    exit 1
}

# ── One login per Cloudflare zone ──
#
# The certificate `cloudflared tunnel login` writes is good for ONE zone, the
# one picked in the browser. Asked to route a hostname outside it, `route dns`
# does not fail: it appends the cert's zone and creates the wrong record --
# test.other.com became test.other.com.yourdomain.com, and forge printed OK.
#
# So each zone gets its own cert, cert-<zone>.pem, and `add` picks the one the
# hostname falls under. cert.pem stays where cloudflared expects it, as the
# first login's copy: tunnel create/list/token are account-wide and any zone's
# cert does for them, and a setup from before this keeps working untouched.

# A field of a cert. The PEM body is base64 JSON with zoneID, accountID and
# apiToken. The zone ID tells two certs for the same zone apart without asking
# Cloudflare. The token is the one `cloudflared tunnel login` was granted for
# that zone -- the same one `route dns` creates records with -- and forge uses
# it only to read and remove the records of this tunnel (`forge tunnel dns`).
# It is sent to api.cloudflare.com and nowhere else, never on a command line.
cert_field() {
    [ -f "$1" ] || return 0
    sed -n '/BEGIN ARGO TUNNEL TOKEN/,/END ARGO TUNNEL TOKEN/{/-----/d;p;}' "$1" \
        | tr -d '\n\r' | base64 -d 2>/dev/null \
        | grep -oE "\"$2\" *: *\"[^\"]*\"" | sed -E 's/.*"([^"]*)"$/\1/' || true
}
cert_zone_id() { cert_field "$1" zoneID; }

# Zones with a cert of their own, longest first so the most specific wins.
tunnel_zones() {
    local f z
    for f in "${CLOUDFLARED_HOME}"/cert-*.pem; do
        [ -f "$f" ] || continue
        z="$(basename "$f" .pem)"; printf '%s\n' "${z#cert-}"
    done | awk '{ print length, $0 }' | sort -rn | cut -d' ' -f2-
}

# The zone a hostname belongs to, among those logged in. Empty if none.
tunnel_zone_for() {
    local host="$1" z
    while IFS= read -r z; do
        [ -n "$z" ] || continue
        case "$host" in "$z"|*."$z") printf '%s\n' "$z"; return 0 ;; esac
    done <<EOF
$(tunnel_zones)
EOF
    return 0
}

# True when cert.pem is a copy of one of the named certs, i.e. its zone is
# known. Only a cert.pem from before per-zone logins is unknown -- and only
# then is it worth trying route dns with it and checking what came out.
default_cert_known() {
    local id f; id="$(cert_zone_id "${CLOUDFLARED_HOME}/cert.pem")"
    [ -n "$id" ] || return 1
    for f in "${CLOUDFLARED_HOME}"/cert-*.pem; do
        [ -f "$f" ] && [ "$(cert_zone_id "$f")" = "$id" ] && return 0
    done
    return 1
}

tunnel_login() {
    local zone="${1:-}" stash="${CLOUDFLARED_HOME}/cert.pem.forge-login" id f other
    zone="$(printf '%s' "$zone" | tr '[:upper:]' '[:lower:]')"

    if [ -z "$zone" ]; then
        if [ -f "${CLOUDFLARED_HOME}/cert.pem" ]; then
            err "Already logged in. Each Cloudflare domain needs its own login:"
            echo "  forge tunnel login <domain.com>" >&2
            exit 1
        fi
        warn "No domain given: forge cannot tell which hostnames this login is for."
        echo "  Better:  forge tunnel login <domain.com>"
        info "A browser window will ask you to pick the domain to authorise"
        tunnel_cf tunnel login
        return
    fi
    [[ "$zone" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || { err "Not a domain: $zone"; exit 1; }

    mkdir -p "$CLOUDFLARED_HOME"
    # cloudflared refuses to log in over an existing cert.pem, so the current
    # one steps aside while it runs and comes back whatever happens.
    [ -f "${CLOUDFLARED_HOME}/cert.pem" ] && mv "${CLOUDFLARED_HOME}/cert.pem" "$stash"
    restore_default_cert() {
        if [ -f "$stash" ]; then
            rm -f "${CLOUDFLARED_HOME}/cert.pem"
            mv "$stash" "${CLOUDFLARED_HOME}/cert.pem"
        fi
    }
    trap restore_default_cert EXIT

    info "A browser window will ask you to pick a domain: choose ${zone}"
    tunnel_cf tunnel login
    [ -f "${CLOUDFLARED_HOME}/cert.pem" ] || { err "The login did not finish."; exit 1; }

    # Picking a different domain in the browser than the one typed here is
    # the easy mistake. Two certs with the same zone ID give it away.
    id="$(cert_zone_id "${CLOUDFLARED_HOME}/cert.pem")"
    for f in "${CLOUDFLARED_HOME}"/cert-*.pem; do
        [ -f "$f" ] || continue
        other="$(basename "$f" .pem)"; other="${other#cert-}"
        [ "$other" = "$zone" ] && continue
        if [ -n "$id" ] && [ "$(cert_zone_id "$f")" = "$id" ]; then
            rm -f "${CLOUDFLARED_HOME}/cert.pem"
            err "That login was for ${other}, not ${zone}."
            echo "  Run it again and pick ${zone} in the browser." >&2
            exit 1
        fi
    done

    # Same zone as a cert.pem from before per-domain logins: either that one
    # was ${zone} all along, and now it has a name, or the browser pick was
    # wrong. Only the person can tell, so they are told.
    if [ -n "$id" ] && [ -f "$stash" ] && [ "$(cert_zone_id "$stash")" = "$id" ]; then
        warn "This is the same domain as your earlier login."
        echo "  Fine if that one was ${zone}. If you picked another domain in the"
        echo "  browser, run forge tunnel login ${zone} again and pick ${zone}."
    fi

    mv "${CLOUDFLARED_HOME}/cert.pem" "${CLOUDFLARED_HOME}/cert-${zone}.pem"
    # The first login also becomes the default cert.pem.
    [ -f "$stash" ] || cp "${CLOUDFLARED_HOME}/cert-${zone}.pem" "${CLOUDFLARED_HOME}/cert.pem"
    restore_default_cert
    trap - EXIT
    info "Logged in for ${zone}"
}

# Creates the CNAME for $1 and checks it came out with that exact name.
# cloudflared only says what it did in its log, so the log is what is read:
# "Added CNAME <name> ..." or "<name> is already configured to route ...".
# Returns 1, having explained, when the record is not there as asked.
tunnel_route_dns() {
    local host="$1" zone cert="" out got uuid
    uuid="$(tunnel_uuid)"
    zone="$(tunnel_zone_for "$host")"

    if [ -n "$zone" ]; then
        cert="/home/nonroot/.cloudflared/cert-${zone}.pem"
    elif default_cert_known; then
        # Every login is accounted for and none covers this host: route dns
        # would only build the wrong name, so it is not called at all.
        err "Not creating the DNS record for ${host}."
        tunnel_dns_by_hand "$host" "$uuid" ""
        return 1
    fi
    # Otherwise cert.pem is a login from before per-domain ones, its domain
    # unknown: tried as before, and the name that comes back is checked.

    info "Pointing ${host} at this machine"
    if ! out="$(tunnel_cf tunnel ${cert:+--origincert "$cert"} route dns "$TUNNEL_NAME" "$host" 2>&1)"; then
        printf '%s\n' "$out" >&2
        err "Cloudflare did not create the DNS record for ${host}."
        return 1
    fi

    got="$(printf '%s\n' "$out" | sed -nE 's/.*Added CNAME ([^ ]+) which will route.*/\1/p; s/.* ([^ ]+) is already configured to route.*/\1/p' | head -1)"
    if [ "$got" = "$host" ]; then
        info "DNS: ${host} -> tunnel"
        return 0
    fi
    printf '%s\n' "$out" >&2
    if [ -n "$got" ]; then
        err "Cloudflare created ${got}, not ${host}: the login used is for another domain."
        echo "  Delete ${got} in the Cloudflare dashboard; it points nowhere useful." >&2
    else
        err "Could not confirm the DNS record for ${host}."
    fi
    tunnel_dns_by_hand "$host" "$uuid" "$zone"
    return 1
}

tunnel_dns_by_hand() {
    local host="$1" uuid="$2" zone="$3"
    echo "" >&2
    if [ -n "$zone" ]; then
        echo "  The saved login for ${zone} looks wrong. Log in again, picking ${zone}:" >&2
        echo "    forge tunnel login ${zone}" >&2
    else
        echo "  ${host} is not under any domain you logged in to$( z="$(tunnel_zones | tr '\n' ' ')"; [ -n "$z" ] && printf ' (%s)' "${z% }")." >&2
        echo "  Log in to its domain, then add it again:" >&2
        echo "    forge tunnel login <its-domain>" >&2
    fi
    echo "  Or create the record by hand in Cloudflare:" >&2
    echo "    CNAME  ${host}  ->  ${uuid:-<tunnel-id>}.cfargotunnel.com   (proxied)" >&2
    echo "" >&2
}

# Columns are ID, NAME, CREATED, CONNECTIONS.
tunnel_uuid() {
    tunnel_cf tunnel list 2>/dev/null | awk -v n="$TUNNEL_NAME" '$2 == n { print $1; exit }'
}

# One tunnel serves every site; the ingress rules inside it are what route each
# hostname. A second tunnel would mean a second connection to Cloudflare for no
# gain.
#
# The tunnel living in your account is not enough: cloudflared also needs its
# credentials file in ~/.cloudflared, and that file is only written by
# `tunnel create`. A tunnel made on another machine, or before ~/.cloudflared
# was wiped and `forge tunnel login` run again, exists with no credentials
# here -- and the background service then restart-loops on "credentials file
# doesn't exist" while Cloudflare answers 1033. `tunnel token --cred-file`
# fetches them again for the existing tunnel, so nothing is deleted.
tunnel_ensure() {
    local uuid; uuid="$(tunnel_uuid)"
    if [ -z "$uuid" ]; then
        info "Creating the '${TUNNEL_NAME}' tunnel in your Cloudflare account"
        tunnel_cf tunnel create "$TUNNEL_NAME"
        return
    fi
    [ -f "${CLOUDFLARED_HOME}/${uuid}.json" ] && return 0
    info "The '${TUNNEL_NAME}' tunnel has no credentials on this machine; fetching them"
    tunnel_cf tunnel token --cred-file "/home/nonroot/.cloudflared/${uuid}.json" "$TUNNEL_NAME" >/dev/null
    [ -f "${CLOUDFLARED_HOME}/${uuid}.json" ] || {
        err "Could not fetch the credentials for '${TUNNEL_NAME}'."
        echo "  Tunnels created before cloudflared 2022.3.0 cannot be recovered this way:" >&2
        echo "  delete it in the Cloudflare dashboard, then run forge tunnel add again." >&2
        exit 1
    }
}

# Rewritten whole on every add and rm. Ingress is an ordered list whose last
# entry has to be the catch-all, so editing it in place in bash is a worse idea
# than generating it from the flat mapping in $TUNNEL_SITES.
tunnel_write_config() {
    local uuid web domain name hostname
    uuid="$(tunnel_uuid)"
    web="$(web_container)"
    domain="$(dev_domain)"

    mkdir -p "$TUNNEL_DIR"
    {
        echo "# Written by \`forge tunnel add|rm\`. Rewritten whole each time, so"
        echo "# hand edits here do not survive; change the mapping in ./sites."
        echo "tunnel: ${TUNNEL_NAME}"
        echo "credentials-file: /home/nonroot/.cloudflared/${uuid}.json"
        echo ""
        echo "ingress:"
        while IFS=$'\t' read -r name hostname; do
            [ -n "${name:-}" ] || continue
            echo "  - hostname: ${hostname}"
            # 443 and not 80, and noTLSVerify because of it: see the note above
            # cmd_tunnel. This is what spares every app its proxy settings.
            echo "    service: https://${web}:443"
            echo "    originRequest:"
            echo "      noTLSVerify: true"
            echo "      originServerName: ${name}.${domain}"
        done < "$TUNNEL_SITES"
        echo "  - service: http_status:404"
    } > "$TUNNEL_CONFIG"
}

# .tunnel/ holds one symlink per live public hostname, pointing straight at
# the project it publishes -- what resolve_docroot.lua reads instead of a
# rewritten Host header -- plus one same-named ".php" file next to it when a
# version was pinned with --php. Only entries NOT in $TUNNEL_SITES are swept:
# those are the persistent ones from `tunnel add`, and a quick tunnel's
# cleanup has no business touching them. Also run on start, to sweep whatever
# a window closed the hard way (crash, kill -9) left behind.
tunnel_clean() {
    local dir; dir="$(tunnel_dir)"
    [ -d "$dir" ] || return 0
    local keep=""
    [ -f "$TUNNEL_SITES" ] && keep="$(awk -F'\t' '{print $2}' "$TUNNEL_SITES")"
    local entry base
    for entry in "$dir"/*; do
        [ -e "$entry" ] || continue
        base="$(basename "$entry")"; base="${base%.php}"
        grep -qxF "$base" <<<"$keep" || rm -f "$entry"
    done
}

# Anonymous. Nothing is created, nothing is stored, and it dies with the window.
tunnel_quick() {
    local arg="" ver="" abs name root relpath sni web public_host="" m joined
    local -a allowed_mail=() mail_flags=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --php) ver="${2:-}"; shift 2 ;;
            --allowed-mail) allowed_mail+=("${2:-}"); shift 2 ;;
            *) arg="$1"; shift ;;
        esac
    done
    [ -n "$ver" ] && ver="$(tunnel_require_installed "$ver")"
    # Passed straight through to cloudflared, one --allowed-mail per address
    # or domain wildcard (*@example.com) -- it validates these itself, so
    # there is nothing of ours to check first.
    for m in "${allowed_mail[@]+"${allowed_mail[@]}"}"; do
        mail_flags+=(--allowed-mail "$m")
    done

    abs="$(tunnel_target "$arg")"
    name="$(tunnel_name "$abs")"
    root="$(sed -ne 's/^PROJECTS_DIR=//p' .env)"
    relpath="${abs#"$root"/}"
    sni="${name}.$(dev_domain)"
    web="$(web_container)"

    # The network is the wrong thing to check: it lives as long as any container
    # does, and mailpit and dnsmasq hold it open on their own. So the check the
    # old script made passed while there was nothing to tunnel to, and the
    # failure came later as a name-resolution error that named no cause.
    need_running "$web"

    mkdir -p "$(tunnel_dir)"
    tunnel_clean
    trap tunnel_clean EXIT INT TERM

    if [ "${#allowed_mail[@]}" -gt 0 ]; then
        # "${array[*]}" joins on only the FIRST character of IFS, so a
        # two-char IFS here would silently drop the space -- joined on ","
        # instead and widened by hand.
        joined="$(IFS=,; echo "${allowed_mail[*]}")"
        info "Only letting in: ${joined//,/, }"
        echo "  A visitor enters that email, then a one-time PIN Cloudflare sends it --"
        echo "  your app never sees the login. Needs cloudflared 2026.9.3 or newer."
    else
        warn "This puts ${name} on the public internet, with nothing guarding it."
    fi
    echo "  It lasts as long as this window. Ctrl+C closes it."
    echo ""
    info "Tunnelling https://${web}:443"
    echo "  The public URL appears below."
    echo ""

    # Piped through a reader instead of exec'd, so the trycloudflare.com URL can
    # be caught as it goes by and turned into the .tunnel/ symlink. No -it
    # here: cloudflared needs no terminal to run, and docker refuses to
    # allocate one once stdout is a pipe rather than a real tty. The loop runs
    # in a subshell (the pipe causes that), so a variable set inside it --
    # public_host -- would not survive out here; that is why cleanup is a trap
    # on the whole directory rather than on one remembered name.
    docker run --rm \
        --network "$(compose_network)" \
        "$TUNNEL_IMAGE" \
        tunnel --url "https://${web}:443" \
               --origin-server-name "$sni" \
               --no-tls-verify "${mail_flags[@]+"${mail_flags[@]}"}" 2>&1 | while IFS= read -r line; do
        echo "$line"
        if [ -z "$public_host" ]; then
            # grep exits 1 on every line that is not the one with the URL --
            # nearly all of them -- and script runs under `set -e`, so an
            # unguarded assignment here would kill the whole tunnel on the
            # first line that doesn't match.
            public_host="$(printf '%s\n' "$line" | grep -oE '[a-z0-9-]+\.trycloudflare\.com' || true)"
            if [ -n "$public_host" ]; then
                ln -sfn "../${relpath}" "$(tunnel_dir)/${public_host}"
                [ -n "$ver" ] && printf '%s\n' "$ver" > "$(tunnel_dir)/${public_host}.php"
            fi
        fi
    done
}

# The hostname `add` uses when none is typed, or a word about the one typed.
#   - Already mapped: keep that hostname -- running `add` again refreshes the
#     mapping (a --php pin, say), it does not move the site.
#   - Not mapped: borrow the domain part of what is mapped, but only when every
#     mapping shares it. With sites on two domains there is no right guess, and
#     a wrong one creates a DNS record under somebody else's domain.
#   - Typed, and different from the one mapped: say so, since the old one stops
#     answering.
# tunnel_pick_host <name> <current-host> <typed-host>
tunnel_pick_host() {
    local name="$1" old="$2" host="$3" suffixes n
    if [ -n "$host" ]; then
        [ -n "$old" ] && [ "$old" != "$host" ] && warn "${name} moves from ${old} to ${host}; ${old} stops answering." >&2
        printf '%s\n' "$host"; return 0
    fi
    if [ -n "$old" ]; then
        info "${name} is already at ${old}; keeping it. To move it:  forge tunnel add <folder> <new-hostname>" >&2
        printf '%s\n' "$old"; return 0
    fi
    suffixes="$(awk -F'\t' 'NF >= 2 { sub(/^[^.]*\./, "", $2); print $2 }' "$TUNNEL_SITES" 2>/dev/null | sort -u)"
    n="$(grep -c . <<<"$suffixes" || true)"
    if [ "$n" = 1 ]; then
        printf '%s\n' "${name}.${suffixes}"; return 0
    fi
    if [ "$n" = 0 ]; then
        err "No hostname given, and none to copy the shape from."
        echo "  The first one spells it out:  forge tunnel add <folder> ${name}.tunnel.yourdomain.com" >&2
    else
        err "No hostname given, and the sites mapped so far are on more than one domain."
        echo "  Spell it out, one of:" >&2
        sed "s/^/    forge tunnel add <folder> ${name}./" <<<"$suffixes" >&2
    fi
    return 1
}

tunnel_add() {
    need_login
    local arg="" host="" ver="" abs name root relpath old_host keep_dns=0 protect=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --php) ver="${2:-}"; shift 2 ;;
            --keep-dns) keep_dns=1; shift ;;
            --protect) protect=1; shift ;;
            *) if [ -z "$arg" ]; then arg="$1"; else host="$1"; fi; shift ;;
        esac
    done
    # A bare `add` used to mean "this folder, under whatever domain comes
    # first" -- and swapped a live hostname for one on another domain. Asking
    # for the folder costs a dot (`forge tunnel add .`); guessing cost an outage.
    [ -n "$arg" ] || {
        err "usage: forge tunnel add <folder> [hostname] [--php <v>] [--protect]"
        echo "  This folder:  forge tunnel add ." >&2
        exit 1
    }
    [ -n "$ver" ] && ver="$(tunnel_require_installed "$ver")"
    # Checked before anything is published: --protect with nothing to check
    # the password against must not end in an open site.
    [ "$protect" = 1 ] && tunnel_protect_ready

    abs="$(tunnel_target "$arg")"
    name="$(tunnel_name "$abs")"
    root="$(sed -ne 's/^PROJECTS_DIR=//p' .env)"
    relpath="${abs#"$root"/}"

    mkdir -p "$TUNNEL_DIR"
    [ -f "$TUNNEL_SITES" ] || : > "$TUNNEL_SITES"

    old_host="$(awk -F'\t' -v s="$name" '$1 == s { print $2; exit }' "$TUNNEL_SITES")"

    host="$(tunnel_pick_host "$name" "$old_host" "$host")" || exit 1

    tunnel_ensure

    # The mapping below is written either way: the tunnel side is right, and
    # once the record exists -- by hand, or after a login -- it just works.
    local dns_ok=1
    tunnel_route_dns "$host" || dns_ok=0

    mkdir -p "$(tunnel_dir)"
    if [ -n "$old_host" ] && [ "$old_host" != "$host" ]; then
        rm -f "$(tunnel_dir)/${old_host}" "$(tunnel_dir)/${old_host}.php" "$(tunnel_dir)/${old_host}.auth"
    fi
    # The marker goes down before the alias, so the web server never serves
    # this host without it. Without --protect it is removed: each `add` fixes
    # the whole state, the same rule as --php below.
    if [ "$protect" = 1 ]; then
        : > "$(tunnel_dir)/${host}.auth"
    elif [ -f "$(tunnel_dir)/${host}.auth" ]; then
        rm -f "$(tunnel_dir)/${host}.auth"
        warn "${host} was password-protected; this add leaves it open. Add --protect to keep it."
    fi
    ln -sfn "../${relpath}" "$(tunnel_dir)/${host}"
    # Proven, not assumed: an older web image ignores the marker and would
    # serve the site open. Checked locally before cloudflared is told about it.
    if [ "$protect" = 1 ] && ! tunnel_protect_verify "$host"; then
        rm -f "$(tunnel_dir)/${host}" "$(tunnel_dir)/${host}.auth"
        exit 1
    fi
    # Each `add` fixes the whole state as typed this time -- so a version
    # pinned before and not repeated now is dropped, not kept by accident.
    if [ -n "$ver" ]; then
        printf '%s\n' "$ver" > "$(tunnel_dir)/${host}.php"
    else
        rm -f "$(tunnel_dir)/${host}.php"
    fi

    # Replace any existing line for this name, then append.
    local tmp; tmp="$(mktemp)"
    grep -v "^${name}"$'\t' "$TUNNEL_SITES" > "$tmp" 2>/dev/null || true
    printf '%s\t%s\n' "$name" "$host" >> "$tmp"
    sort -o "$TUNNEL_SITES" "$tmp"; rm -f "$tmp"

    tunnel_write_config
    info "${host}  ->  ${name}"
    if is_on tunnel; then
        # `docker compose up -d` does not restart a container already running
        # just because a file it mounts changed -- compose has no way to see
        # that, so cloudflared would otherwise keep serving 404 for this
        # hostname with the old ingress table until something restarts it.
        info "Reloading the background tunnel"
        docker compose restart cloudflared >/dev/null
    else
        echo "  Start it:  forge tunnel on"
    fi
    # Moved: the old hostname's record would be left pointing at nothing.
    if [ -n "$old_host" ] && [ "$old_host" != "$host" ] && [ "$keep_dns" = 0 ] \
        && ! awk -F'\t' -v h="$old_host" '$2 == h { f = 1 } END { exit !f }' "$TUNNEL_SITES"; then
        tunnel_dns_delete "$old_host"
    fi
    if [ "$dns_ok" = 0 ]; then
        warn "${host} is mapped, but its DNS record is not in place yet (see above)."
        exit 1
    fi
}

tunnel_rm() {
    local name="" tmp hostname keep_dns=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --keep-dns) keep_dns=1 ;;
            *) [ -z "$name" ] && name="$1" ;;
        esac
        shift
    done
    [ -n "$name" ] || { err "usage: forge tunnel rm <name> [--keep-dns]"; exit 1; }
    [ -f "$TUNNEL_SITES" ] || { err "Nothing is mapped."; exit 1; }

    grep -q "^${name}"$'\t' "$TUNNEL_SITES" || { err "'$name' is not mapped."; exit 1; }
    hostname="$(awk -F'\t' -v s="$name" '$1 == s { print $2; exit }' "$TUNNEL_SITES")"

    tmp="$(mktemp)"
    grep -v "^${name}"$'\t' "$TUNNEL_SITES" > "$tmp" || true
    mv "$tmp" "$TUNNEL_SITES"

    rm -f "$(tunnel_dir)/${hostname}" "$(tunnel_dir)/${hostname}.php" "$(tunnel_dir)/${hostname}.auth"

    tunnel_write_config
    info "Removed $name"
    if is_on tunnel; then
        info "Reloading the background tunnel"
        docker compose restart cloudflared >/dev/null
    fi
    # A record left behind answers with a Cloudflare error page, and they piled
    # up unseen (`forge tunnel dns` lists them). Deleted only when it points at
    # this tunnel, and only once no other site is published under it.
    if [ "$keep_dns" = 1 ]; then
        echo "  Its DNS record (${hostname}) stays in Cloudflare."
    elif awk -F'\t' -v h="$hostname" '$2 == h { f = 1 } END { exit !f }' "$TUNNEL_SITES"; then
        echo "  ${hostname} is still published by another site; its DNS record stays."
    else
        tunnel_dns_delete "$hostname"
    fi
}

tunnel_status() {
    local name hostname ver
    if [ -f "$TUNNEL_SITES" ] && [ -s "$TUNNEL_SITES" ]; then
        while IFS=$'\t' read -r name hostname; do
            [ -n "${name:-}" ] || continue
            ver=""
            if [ -f "$(tunnel_dir)/${hostname}.php" ]; then
                ver=" (PHP $(pretty <<<"$(cat "$(tunnel_dir)/${hostname}.php")"))"
            fi
            [ -f "$(tunnel_dir)/${hostname}.auth" ] && ver="${ver} [password]"
            printf '  https://%-40s -> %s%s\n' "$hostname" "$name" "$ver"
        done < "$TUNNEL_SITES"
    else
        echo "  nothing mapped yet   (forge tunnel add <folder> <hostname>)"
    fi

    # Anything else in .tunnel/ is not one of the rows above, so it can only
    # be a `forge tunnel` running right now in some other window -- it was
    # never added, and tunnel_clean() sweeps it the moment that window closes.
    local dir keep="" entry host target shown=0
    dir="$(tunnel_dir)"
    [ -f "$TUNNEL_SITES" ] && keep="$(awk -F'\t' '{print $2}' "$TUNNEL_SITES")"
    if [ -d "$dir" ]; then
        for entry in "$dir"/*; do
            [ -L "$entry" ] || continue
            host="$(basename "$entry")"
            grep -qxF "$host" <<<"$keep" && continue
            if [ "$shown" -eq 0 ]; then echo ""; echo "  running now, not added:"; shown=1; fi
            target="$(readlink "$entry")"
            ver=""
            [ -f "${entry}.php" ] && ver=" (PHP $(pretty <<<"$(cat "${entry}.php")"))"
            printf '  https://%-40s -> %s%s\n' "$host" "${target#../}" "$ver"
        done
    fi

    echo ""
    if is_on tunnel; then echo "  tunnel: ON"; else echo "  tunnel: off"; fi
    if [ -f "${CLOUDFLARED_HOME}/cert.pem" ]; then
        local zones; zones="$(tunnel_zones | tr '\n' ' ')"
        if [ -n "$zones" ]; then
            echo "  logged in for: ${zones% }"
        else
            echo "  logged in (domain unknown: forge tunnel login <domain> to name it)"
        fi
    else
        echo "  not logged in        (forge tunnel login <domain>)"
    fi
}

cmd_tunnel() {
    need_env
    case "${1:-}" in
        login)  shift; tunnel_login "$@" ;;
        add)    shift; tunnel_add "$@" ;;
        rm)     shift; tunnel_rm "$@" ;;
        on)     [ -f "$TUNNEL_CONFIG" ] || {
                    err "Nothing is mapped yet."
                    echo "  forge tunnel login <domain> && forge tunnel add <folder> <hostname>" >&2
                    exit 1; }
                need_login
                # If it was already on, `compose_up` below is a no-op -- the
                # rewrite the web server may have changed since still needs a
                # restart to actually reach the running container.
                local was_on=0; is_on tunnel && was_on=1
                tunnel_ensure
                tunnel_write_config
                cmd_profile on tunnel
                [ "$was_on" = 1 ] && docker compose restart cloudflared >/dev/null
                tunnel_status ;;
        off)    cmd_profile off tunnel ;;
        status) if [ "${2:-}" = --json ]; then tunnel_status_json; else tunnel_status; fi ;;
        dns)    shift; tunnel_dns "$@" ;;
        auth)   shift; tunnel_auth "$@" ;;
        -h|--help)
                echo "  forge tunnel [folder] [--php <v>]      a throwaway public URL, no account needed"
                echo "                                         (no folder: uses where you are standing)"
                echo "  forge tunnel [folder] --allowed-mail <addr>"
                echo "                                         only that email (or *@domain) gets in,"
                echo "                                         repeat the flag for more than one"
                echo "  forge tunnel login <domain>            hand over your Cloudflare credentials,"
                echo "                                         once per domain you publish under"
                echo "  forge tunnel add <folder> [host] [--php <v>] [--keep-dns] [--protect]"
                echo "                                         publish at a hostname that stays; with no"
                echo "                                         host, keeps the one it has, or copies the"
                echo "                                         domain when all sites share one"
                echo "  forge tunnel auth set --basic <user>    the password --protect asks for (once)"
                echo "  forge tunnel auth status|off"
                echo "  forge tunnel rm <name> [--keep-dns]     stop publishing it, and delete its DNS"
                echo "                                         record if it points at this tunnel"
                echo "  forge tunnel dns [--json]               this tunnel's DNS records in Cloudflare:"
                echo "                                         in use, orphaned, or another tunnel's"
                echo "  forge tunnel dns prune [--dry-run] [--yes]"
                echo "                                         delete the orphans, after asking"
                echo "  forge tunnel on|off|status              the background tunnel" ;;
        *)      tunnel_quick "$@" ;;
    esac
}

tunnel_status_json() {
    local name hostname first=1 dir entry host keep=""
    printf '{"on":%s,"logged_in":%s,"domains":%s,"sites":[' \
        "$(json_bool is_on tunnel)" "$(json_bool test -f "${CLOUDFLARED_HOME}/cert.pem")" \
        "$(tunnel_zones | json_list)"
    if [ -f "$TUNNEL_SITES" ]; then
        while IFS=$'\t' read -r name hostname; do
            [ -n "${name:-}" ] || continue
            [ "$first" = 1 ] || printf ','; first=0
            printf '{"name":%s,"url":%s,"php":%s,"protected":%s}' "$(json_str "$name")" "$(json_str "https://$hostname")" \
                "$( [ -f "$(tunnel_dir)/${hostname}.php" ] && json_str "$(pretty <<<"$(cat "$(tunnel_dir)/${hostname}.php")")" || printf null)" \
                "$(json_bool test -f "$(tunnel_dir)/${hostname}.auth")"
        done < "$TUNNEL_SITES"
        keep="$(awk -F'\t' '{print $2}' "$TUNNEL_SITES")"
    fi
    printf '],"quick":['
    first=1; dir="$(tunnel_dir)"
    for entry in "$dir"/*; do
        [ -L "$entry" ] || continue
        host="$(basename "$entry")"
        grep -qxF "$host" <<<"$keep" && continue
        [ "$first" = 1 ] || printf ','; first=0
        printf '{"url":%s,"target":%s}' "$(json_str "https://$host")" "$(json_str "$(readlink "$entry" | sed 's|^\.\./||')")"
    done
    printf ']}\n'
}
