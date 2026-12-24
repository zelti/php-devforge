# shellcheck shell=bash
# Optional services as compose profiles: forge profile, db, php.
# Sourced by bin/forge from the repo root. Definitions only; the helpers they
# call (info/warn/err, need_env, is_on...) are bin/forge's own.

# Optional services are compose profiles listed in COMPOSE_PROFILES, so `forge
# profile` just edits that line. Nothing here enumerates them: the list comes
# from the compose files, so adding postgres 19 means adding a service.
profile_list() {
    local out; out="$(all_profiles)" || {
        err "Could not read the compose profiles."
        echo "  Check it by hand:  docker compose config --profiles" >&2
        exit 1
    }
    printf '%s\n' "$out"
}

db_profiles() { profile_list | grep -E '^(pg[0-9]+|mariadb[0-9]+)$' || true; }

# The versions actually installed, as 83/84 -- php_versions() lists every one the
# compose files define, installed or not.
installed_versions() { enabled_profiles | sed -n 's/^php\([0-9][0-9]\)$/\1/p' | sort; }

is_on() { grep -qx "$1" <<<"$(enabled_profiles)"; }

# Two profiles are not plain add-ons, and saying so beats parsing YAML for it:
# nginx publishes the same 80/443 as apachedev (docker-compose.yml:69,109), and
# tools is a one-shot mkcert run with nothing left running afterwards.
profile_note() {
    case "$1" in
        nginx) echo "replaces apachedev" ;;
        tools) echo "used by forge certs" ;;
        go)    echo "forge go on <folder>" ;;
        "php$(current_version)") echo "default: answers host names with no --pNN" ;;
    esac
}

enabled_profiles() {
    sed -ne 's/^COMPOSE_PROFILES=//p' .env 2>/dev/null | tr ',' '\n' | grep -v '^$' || true
}

write_profiles() {
    local joined; joined="$(printf '%s\n' "$@" | grep -v '^$' | sort -u | paste -sd, - || true)"
    if grep -q '^COMPOSE_PROFILES=' .env; then
        sed -i "s|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=${joined}|" .env
    else
        printf '\nCOMPOSE_PROFILES=%s\n' "$joined" >> .env
    fi
    # The agents' summary names the databases that are on, so it follows.
    skill_refresh
}

cmd_profile() {
    need_env
    local action="${1:-list}" name="${2:-}"
    case "$action" in
        list)
            local filter="${2:-}" state note
            compose_cache        # one read; the subshells below inherit it
            profile_list | while read -r p; do
                [ -n "$p" ] || continue
                case "$p" in *"$filter"*) ;; *) continue ;; esac
                if [ "$p" = tools ]; then state="-"
                elif is_on "$p";  then state="ON"
                else                   state="off"; fi
                note="$(profile_note "$p")"
                printf '  %-11s %-4s %-42s %s\n' "$p" "$state" "$(profile_images "$p")" "$note"
            done
            ;;
        on|off)
            [ -n "$name" ] || { err "which one? try: forge profile list"; exit 1; }
            grep -qx "$name" <<<"$(profile_list)" || {
                err "Unknown profile: $name"
                echo "  available: $(profile_list | paste -sd' ' -)" >&2; exit 1; }

            if [ "$name" = go ] && [ "$action" = on ] && [ -z "$(go_dir)" ]; then
                err "Go needs to know where your Go projects are."
                echo "  Use:  forge go on <folder>" >&2; exit 1
            fi

            if [ "$name" = tools ] && [ "$action" = on ]; then
                err "'tools' runs mkcert once and exits; there is nothing to keep on."
                echo "  You want:  forge certs" >&2; exit 1
            fi

            local keep; keep="$(enabled_profiles | grep -vx "$name" || true)"
            if [ "$action" = on ]; then
                write_profiles $keep "$name"
                if [ "$name" = nginx ]; then
                    warn "apachedev goes down: nginx wants the same ports"
                fi
                compose_up
                info "$name on   ->  $(profile_services "$name" | commas)"
            else
                write_profiles $keep
                profile_services "$name" | while read -r svc; do
                    [ -n "$svc" ] && docker compose stop "$svc" >/dev/null 2>&1 || true
                done
                compose_up
                if [ "$name" = nginx ]; then info "apachedev is back"; fi
                info "$name off"
            fi
            ;;
        *) err "forge profile [list [filter]|on <name>|off <name>]"; exit 1 ;;
    esac
}

# Kept because they read well, and the installer and READMEs already name them.
cmd_db() {
    need_env
    local action="${1:-list}" name="${2:-}"
    case "$action" in
        list)
            db_profiles | while read -r p; do
                [ -n "$p" ] || continue
                if is_on "$p"; then echo "    $p  ON"; else echo "    $p  off"; fi
            done
            ;;
        on|off)
            [ -n "$name" ] || { err "which one? try: forge db list"; exit 1; }
            grep -qx "$name" <<<"$(db_profiles)" || {
                err "Unknown database: $name"
                echo "  available: $(db_profiles | paste -sd' ' -)" >&2; exit 1; }
            cmd_profile "$action" "$name"
            ;;
        *) err "forge db [list|on <name>|off <name>]"; exit 1 ;;
    esac
}

# Versions are profiles too, so this reads like `forge db`. The extra rule is the
# default: something has to answer a host name with no --pNN suffix.
cmd_php() {
    need_env
    local action="${1:-list}" name="${2:-}" v def
    def="$(current_version)"
    case "$action" in
        list)
            php_versions | while read -r p; do
                [ -n "$p" ] || continue
                local note=""
                is_preview "$p" && note="  preview: prerelease extensions"
                if   [ "$p" = "$def" ]; then printf '    %-5s ON    default\n' "$(printf '%s' "$p" | pretty)"
                elif is_on "php$p";     then printf '    %-5s ON%s\n'           "$(printf '%s' "$p" | pretty)" "$note"
                else                         printf '    %-5s off   about 2 GB to install%s\n' "$(printf '%s' "$p" | pretty)" "$note"
                fi
            done
            ;;
        on|off)
            [ -n "$name" ] || { err "which version? try: forge php list"; exit 1; }
            v="$(normalise "$name")"
            if [ "$action" = off ] && [ "$v" = "$def" ]; then
                err "PHP $(printf '%s' "$v" | pretty) is the default; nothing would answer a plain host name."
                echo "  Point the default elsewhere first:  forge use <version>" >&2
                exit 1
            fi
            if [ "$action" = on ] && is_preview "$v"; then
                warn "PHP $(printf '%s' "$v" | pretty) is a preview: Xdebug, Redis, APCu and Imagick are"
                echo "  prereleases until stable versions support it. Fine for trying a project"
                echo "  on it, not for judging a bug in one of them. It cannot be the default;"
                echo "  reach it with --p${v}: https://<site>--p${v}.$(dev_domain)"
            fi
            cmd_profile "$action" "php$v"
            ;;
        *) err "forge php [list|on <version>|off <version>]"; exit 1 ;;
    esac
}
