# shellcheck shell=bash
# The tunnel's records in Cloudflare DNS: forge tunnel dns, and cleanup.
# Sourced by bin/forge from the repo root. Definitions only; the helpers they
# call (info/warn/err, need_env, is_on...) are bin/forge's own.

# ── What is in Cloudflare's DNS for this tunnel ──
#
# cloudflared can create a record (`route dns`) but has no way to list or
# delete one, so forge asks the API itself, with each zone's login token.

# The tunnel's ID from the config forge wrote, which needs no container;
# asking cloudflared is the fallback.
tunnel_uuid_local() {
    local id=""
    [ -f "$TUNNEL_CONFIG" ] && id="$(sed -n 's|^credentials-file: .*/\([^/]*\)\.json$|\1|p' "$TUNNEL_CONFIG")"
    [ -n "$id" ] || id="$(tunnel_uuid)"
    printf '%s\n' "$id"
}

# <METHOD> <path> against the Cloudflare API with a cert's token. The token
# goes to curl on stdin, so it never shows up in `ps`.
cf_api() {
    local tok; tok="$(cert_field "$1" apiToken)"
    [ -n "$tok" ] || { echo '{"success":false,"errors":[{"message":"no API token in this login"}]}'; return 0; }
    printf 'Authorization: Bearer %s\n' "$tok" \
        | curl -sS --max-time 20 -X "$2" -H @- "https://api.cloudflare.com/client/v4$3" 2>&1 \
        || echo '{"success":false,"errors":[{"message":"could not reach api.cloudflare.com"}]}'
}
cf_get() { cf_api "$1" GET "$2"; }

# Cloudflare's error message in an answer, or empty when it says success.
cf_error() {
    grep -q '"success" *: *true' <<<"$1" && return 0
    if grep -q '"message"' <<<"$1"; then
        grep -oE '"message" *: *"[^"]*"' <<<"$1" | head -1 | sed -E 's/.*"([^"]*)"$/\1/'
    else
        echo "unexpected answer from Cloudflare"
    fi
}

# Every CNAME in a zone that points at some tunnel, as "host<TAB>target".
# Written by hand rather than through jq, which the host may not have: records
# are split on their "id" key, and each one has a single name and content.
# Fails with Cloudflare's message on stdout.
tunnel_dns_records() {
    local zone="$1" cert="${CLOUDFLARED_HOME}/cert-$1.pem" id page=1 body n
    id="$(cert_zone_id "$cert")"
    [ -n "$id" ] || { echo "no zone ID in cert-${zone}.pem"; return 1; }
    while :; do
        body="$(cf_get "$cert" "/zones/${id}/dns_records?type=CNAME&per_page=100&page=${page}")"
        [ -z "$(cf_error "$body")" ] || { cf_error "$body"; return 1; }
        n="$(sed 's/{"id"/\n{"id"/g' <<<"$body" | grep -c '^{"id"' || true)"
        # `|| true` on the greps: a zone with no records, or a host with none,
        # is an answer, and under pipefail an empty grep ended forge silently.
        sed 's/{"id"/\n{"id"/g' <<<"$body" | { grep '^{"id"' || true; } | while IFS= read -r rec; do
            local name content
            name="$(json_field name "$rec")"
            content="$(json_field content "$rec")"
            case "$content" in *.cfargotunnel.com) printf '%s\t%s\n' "$name" "$content" ;; esac
        done
        [ "$n" -ge 100 ] || break
        page=$((page + 1))
    done
}

# Each tunnel record of every logged-in zone, as
# "zone<TAB>host<TAB>state<TAB>site", state being in_use, orphan or
# other_tunnel -- or "zone<TAB>-<TAB>error<TAB>message" for a zone the API
# would not answer for.
tunnel_dns_scan() {
    local uuid zone out host target site
    uuid="$(tunnel_uuid_local)"
    while IFS= read -r zone; do
        [ -n "$zone" ] || continue
        if ! out="$(tunnel_dns_records "$zone")"; then
            printf '%s\t-\terror\t%s\n' "$zone" "$out"; continue
        fi
        while IFS=$'\t' read -r host target; do
            [ -n "$host" ] || continue
            if [ "$target" != "${uuid}.cfargotunnel.com" ]; then
                printf '%s\t%s\tother_tunnel\t\n' "$zone" "$host"; continue
            fi
            site="$(awk -F'\t' -v h="$host" '$2 == h { print $1; exit }' "$TUNNEL_SITES" 2>/dev/null)"
            if [ -n "$site" ]; then
                printf '%s\t%s\tin_use\t%s\n' "$zone" "$host" "$site"
            else
                printf '%s\t%s\torphan\t\n' "$zone" "$host"
            fi
        done <<<"$out"
    done <<EOF
$(tunnel_zones)
EOF
}

# Deletes <host>'s CNAME -- only if it points at this tunnel. Anything else
# there was put by someone else, for something else, and is left alone. Never
# fails the command it runs in: when it cannot delete, it says what to delete
# by hand, and the site is unpublished all the same.
tunnel_dns_delete() {
    local host="$1" zone cert id uuid body rec rec_id target
    uuid="$(tunnel_uuid_local)"
    zone="$(tunnel_zone_for "$host")"
    if [ -z "$zone" ]; then
        warn "${host} is not under any domain you logged in to, so its DNS record stays."
        tunnel_dns_delete_by_hand "$host" "$uuid" ""; return 0
    fi
    command -v curl >/dev/null || { warn "curl is needed to delete ${host}'s DNS record."; tunnel_dns_delete_by_hand "$host" "$uuid" "$zone"; return 0; }
    cert="${CLOUDFLARED_HOME}/cert-${zone}.pem"; id="$(cert_zone_id "$cert")"

    body="$(cf_get "$cert" "/zones/${id}/dns_records?type=CNAME&name=${host}")"
    if [ -n "$(cf_error "$body")" ]; then
        warn "Could not look up ${host}'s DNS record: $(cf_error "$body")"
        tunnel_dns_delete_by_hand "$host" "$uuid" "$zone"; return 0
    fi
    rec="$(sed 's/{"id"/\n{"id"/g' <<<"$body" | { grep '^{"id"' || true; } | head -1)"
    if [ -z "$rec" ]; then
        info "${host} has no DNS record to delete."; return 0
    fi
    rec_id="$(json_field id "$rec")"; target="$(json_field content "$rec")"
    if [ -z "$uuid" ] || [ "$target" != "${uuid}.cfargotunnel.com" ]; then
        warn "${host}'s DNS record points at ${target:-something else}, not this tunnel; left alone."
        return 0
    fi

    body="$(cf_api "$cert" DELETE "/zones/${id}/dns_records/${rec_id}")"
    if [ -n "$(cf_error "$body")" ]; then
        warn "Could not delete ${host}'s DNS record: $(cf_error "$body")"
        tunnel_dns_delete_by_hand "$host" "$uuid" "$zone"; return 0
    fi
    info "Deleted the DNS record for ${host}"
}

tunnel_dns_delete_by_hand() {
    local host="$1" uuid="$2" zone="$3" acct
    echo "  Delete it by hand:  CNAME  ${host}  ->  ${uuid:-<tunnel-id>}.cfargotunnel.com"
    if [ -n "$zone" ]; then
        acct="$(cert_field "${CLOUDFLARED_HOME}/cert-${zone}.pem" accountID)"
        [ -n "$acct" ] && echo "    https://dash.cloudflare.com/${acct}/${zone}/dns/records"
    fi
    return 0
}

# Deletes the orphans `forge tunnel dns` lists: records pointing at this
# tunnel that no site uses. Another tunnel's records are never candidates.
# Asks first; --yes skips the question, --dry-run only lists. Without a
# terminal to ask on and without --yes it refuses, so a script or an agent
# cannot delete by accident.
tunnel_dns_prune() {
    local yes=0 dry=0 scan orphans n zone host state site answer
    while [ $# -gt 0 ]; do
        case "$1" in
            --yes|-y)  yes=1 ;;
            --dry-run) dry=1 ;;
            *) err "usage: forge tunnel dns prune [--dry-run] [--yes]"; exit 1 ;;
        esac
        shift
    done
    need_login
    command -v curl >/dev/null || { err "curl is needed to ask Cloudflare."; exit 1; }
    if [ ! -s "$TUNNEL_SITES" ]; then
        err "Nothing is mapped in ${TUNNEL_SITES}, so every record of this tunnel would count as an orphan."
        echo "  Not pruning from an empty mapping. Run it from the checkout that publishes your sites." >&2
        exit 1
    fi
    scan="$(tunnel_dns_scan)"
    while IFS=$'\t' read -r zone host state site; do
        [ "$state" = error ] && warn "${zone}: could not list it: ${site}"
    done <<<"$scan"
    orphans="$(awk -F'\t' '$3 == "orphan" { print $2 }' <<<"$scan")"
    n="$(grep -c . <<<"$orphans" || true)"
    if [ "$n" = 0 ]; then info "No orphans."; return 0; fi

    echo "Orphaned DNS records (point at this tunnel, nothing uses them):"
    sed 's/^/  /' <<<"$orphans"
    [ "$dry" = 1 ] && return 0
    if [ "$yes" = 0 ]; then
        if [ ! -t 0 ]; then
            err "Not deleting without a confirmation. Run it in a terminal, or add --yes."
            exit 1
        fi
        read -r -p "Delete these ${n} record(s)? [y/N] " answer
        case "$answer" in y|Y|yes|s|S|si|sí) ;; *) echo "Nothing deleted."; return 0 ;; esac
    fi
    # tunnel_dns_delete looks each one up again and deletes only if it still
    # points at this tunnel -- whatever changed since the listing wins.
    while IFS= read -r host; do
        [ -n "$host" ] || continue
        if awk -F'\t' -v h="$host" '$2 == h { f = 1 } END { exit !f }' "$TUNNEL_SITES"; then
            echo "  ${host} was published meanwhile; left alone."; continue
        fi
        tunnel_dns_delete "$host"
    done <<<"$orphans"
}

tunnel_dns() {
    local json=0 scan zone host state site last="" orphans=0 first=1
    [ "${1:-}" = prune ] && { shift; tunnel_dns_prune "$@"; return; }
    [ "${1:-}" = --json ] && json=1
    need_login
    if [ -z "$(tunnel_zones)" ]; then
        err "No domain has a login of its own, so there is nothing to look in."
        echo "  Run:  forge tunnel login <yourdomain.com>" >&2
        exit 1
    fi
    command -v curl >/dev/null || { err "curl is needed to ask Cloudflare."; exit 1; }
    # Without the mapping every record of this tunnel would read as an orphan
    # -- true only if nothing was ever added, and a missing file is more often
    # the wrong checkout. Said out loud, since `prune` will act on this list.
    [ -s "$TUNNEL_SITES" ] || warn "Nothing is mapped in ${TUNNEL_SITES}, so every record of this tunnel shows as an orphan." >&2
    scan="$(tunnel_dns_scan)"

    if [ "$json" = 1 ]; then
        printf '{"records":['
        while IFS=$'\t' read -r zone host state site; do
            [ -n "$zone" ] && [ "$state" != error ] || continue
            [ "$first" = 1 ] || printf ','; first=0
            printf '{"zone":%s,"host":%s,"state":%s,"site":%s}' "$(json_str "$zone")" "$(json_str "$host")" \
                "$(json_str "$state")" "$( [ -n "$site" ] && json_str "$site" || printf null)"
        done <<<"$scan"
        printf '],"errors":['; first=1
        while IFS=$'\t' read -r zone host state site; do
            [ "$state" = error ] || continue
            [ "$first" = 1 ] || printf ','; first=0
            printf '{"zone":%s,"message":%s}' "$(json_str "$zone")" "$(json_str "$site")"
        done <<<"$scan"
        printf '],"orphans":%s}\n' "$(awk -F'\t' '$3 == "orphan"' <<<"$scan" | grep -c . || true)"
        return 0
    fi

    while IFS=$'\t' read -r zone host state site; do
        [ -n "$zone" ] || continue
        if [ "$zone" != "$last" ]; then
            [ -n "$last" ] && echo ""
            echo "$zone"; last="$zone"
        fi
        case "$state" in
            in_use)       printf '  %-38s in use        -> %s\n' "$host" "$site" ;;
            orphan)       printf '  %-38s orphan        (points at this tunnel, nothing uses it)\n' "$host"; orphans=$((orphans + 1)) ;;
            other_tunnel) printf '  %-38s other tunnel  (not this machine'"'"'s; left alone)\n' "$host" ;;
            error)        warn "  could not list it: ${site}" ;;
        esac
    done <<<"$scan"
    [ -n "$last" ] || { echo "  No tunnel records in any logged-in domain."; return 0; }
    echo ""
    if [ "$orphans" = 0 ]; then
        info "No orphans."
    else
        warn "${orphans} orphan(s): records that answer with a Cloudflare error page."
        echo "  Delete them:  forge tunnel dns prune"
    fi
}
