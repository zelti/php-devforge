# shellcheck shell=bash
# A password in front of a tunnel site: forge tunnel auth, add --protect.
# Sourced by bin/forge from the repo root. Definitions only; the helpers they
# call (info/warn/err, need_env, is_on...) are bin/forge's own.

# ── Password-protected tunnels ──
#
# `forge tunnel add --protect` puts Basic auth in front of a site, on its
# tunnel hostname only: the web server asks for it when the host is a .tunnel/
# alias with a <host>.auth marker, so the same site under DEV_DOMAIN stays
# open for the browser on this machine. One user and password for every
# protected site, set once with `forge tunnel auth set`; whoever publishes
# (an agent, a script) only asks for --protect and never handles the password.

tunnel_auth_user() { [ -f "$TUNNEL_HTPASSWD" ] && cut -d: -f1 "$TUNNEL_HTPASSWD" | head -1; return 0; }

# Sites added with --protect, by hostname.
tunnel_protected() {
    local name hostname
    [ -f "$TUNNEL_SITES" ] || return 0
    while IFS=$'\t' read -r name hostname; do
        [ -n "${hostname:-}" ] && [ -f "$(tunnel_dir)/${hostname}.auth" ] && printf '%s\n' "$hostname"
    done < "$TUNNEL_SITES"
    return 0
}

tunnel_auth() {
    case "${1:-status}" in
        set)    shift; tunnel_auth_set "$@" ;;
        status) local u; u="$(tunnel_auth_user)"
                if [ -n "$u" ]; then echo "  user: ${u}"; else echo "  no password set   (forge tunnel auth set --basic <user>)"; fi
                local p; p="$(tunnel_protected)"
                if [ -n "$p" ]; then echo "  protected:"; sed 's/^/    https:\/\//' <<<"$p"; fi ;;
        off)    local p; p="$(tunnel_protected)"
                if [ -n "$p" ]; then
                    err "These sites ask for it, and would answer 500 without it:"
                    sed 's/^/    /' <<<"$p" >&2
                    echo "  Remove them, or add them again without --protect, first." >&2
                    exit 1
                fi
                rm -f "$TUNNEL_HTPASSWD"; info "Password removed" ;;
        *)      err "usage: forge tunnel auth set --basic <user> | status | off"; exit 1 ;;
    esac
}

# The password is read from the terminal (twice, not echoed) or, without one,
# from the first line of stdin -- never from an argument, where it would land
# in the shell history and in `ps`. Hashed with bcrypt by htpasswd, in the
# web image, which already has it; changing it applies to every protected
# site at once, with no restart.
tunnel_auth_set() {
    local user="" pw pw2 line
    while [ $# -gt 0 ]; do
        case "$1" in
            --basic) user="${2:-}"; shift 2 ;;
            *) err "usage: forge tunnel auth set --basic <user>"; exit 1 ;;
        esac
    done
    [ -n "$user" ] || { err "usage: forge tunnel auth set --basic <user>"; exit 1; }
    [[ "$user" =~ ^[A-Za-z0-9._-]+$ ]] || { err "The user may only have letters, digits, dot, dash and underscore."; exit 1; }
    if [ -t 0 ]; then
        read -r -s -p "Password for ${user}: " pw; echo
        read -r -s -p "Again: " pw2; echo
        [ "$pw" = "$pw2" ] || { err "They do not match."; exit 1; }
    else
        IFS= read -r pw || true
    fi
    [ "${#pw}" -ge 12 ] || { err "At least 12 characters: it is the only thing between the site and anyone with its address."; exit 1; }
    line="$(printf '%s\n' "$pw" | docker run --rm -i --entrypoint htpasswd "$WEB_IMAGE" -niB -C 10 "$user" 2>/dev/null | head -1)"
    case "$line" in "${user}:\$2"*) ;; *) err "Could not hash the password (docker run ${WEB_IMAGE} htpasswd)."; exit 1 ;; esac
    mkdir -p "$TUNNEL_DIR"
    printf '%s\n' "$line" > "$TUNNEL_HTPASSWD"
    # Read by the web server's own user inside the container; it is a hash.
    chmod 644 "$TUNNEL_HTPASSWD"
    info "Password set for ${user}"
    echo "  Publish behind it:  forge tunnel add <folder> <hostname> --protect"
}

tunnel_protect_ready() {
    [ -s "$TUNNEL_HTPASSWD" ] || {
        err "--protect needs a password first:  forge tunnel auth set --basic <user>"
        exit 1
    }
    command -v curl >/dev/null || { err "--protect checks itself with curl, which is not installed."; exit 1; }
    docker ps --format '{{.Names}}' | grep -qx "$(web_container)" || {
        err "The web server is not running, so --protect cannot be checked:  forge start"
        exit 1
    }
}

# Asks the local web server for <host> the way cloudflared will, and wants a
# 401 back. A web server started before the htpasswd mount existed answers
# 500: recreated once, then asked again.
tunnel_protect_verify() {
    local host="$1" web code i
    web="$(web_container)"
    if ! docker exec "$web" test -f /etc/forge-tunnel/htpasswd 2>/dev/null; then
        info "Recreating ${web} to give it the password file"
        docker compose up -d "$web" >/dev/null 2>&1
    fi
    for i in 1 2 3 4 5 6 7 8 9 10; do
        code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 \
            --resolve "${host}:443:127.0.0.1" "https://${host}/" 2>/dev/null || true)"
        case "$code" in 000|502|503) sleep 2 ;; *) break ;; esac
    done
    [ "$code" = 401 ] && return 0
    err "${host} answered ${code:-nothing} instead of asking for the password, so it is not published."
    echo "  The web server image is probably older than --protect. Refresh it:" >&2
    echo "    docker compose pull ${web} && forge start" >&2
    return 1
}
