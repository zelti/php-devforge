# shellcheck shell=bash
# Where a project answers: forge link and forge url.
# Sourced by bin/forge from the repo root. Definitions only; the helpers they
# call (info/warn/err, need_env, is_on...) are bin/forge's own.

# The name a folder goes by: frameworks all point at .../public, so the folder
# name alone is useless -- fall back to the project directory above it. Used for
# a forge link with no name, and for what forge tunnel shows and presents as SNI.
project_slug() { # abs dir
    local name; name="$(basename "$1")"
    case "$name" in
        public|web|htdocs|public_html|www) name="$(basename "$(dirname "$1")")" ;;
    esac
    printf '%s\n' "$name"
}

# Publishing a project is making a symlink under sites/. Doing it by hand means
# getting a relative path right from the wrong directory, which is easy to botch.
cmd_link() {
    need_env
    local target="${1:-}" name="${2:-}"
    [ -n "$target" ] || { err "usage: forge link <path-to-public-folder> [name]"; exit 1; }

    local root; root="$(projects_dir)"
    local abs; abs="$(cd "$target" 2>/dev/null && pwd)" || { err "No such folder: $target"; exit 1; }

    # The containers only see PROJECTS_DIR, so a link out of it resolves to nothing.
    case "$abs/" in
        "$root"/*) ;;
        *) err "That folder is outside $root, so the containers cannot reach it."; exit 1 ;;
    esac

    [ -f "$abs/index.php" ] || warn "No index.php there; the site will return 403."

    [ -n "$name" ] || name="$(project_slug "$abs")"
    case "$name" in .*|*/*) err "Bad name: $name"; exit 1 ;; esac

    # Browsers lowercase the host before it is ever sent, so a link named
    # myApp would never be matched on Linux, where sites/ is case-sensitive:
    # the site answered 404 with nothing pointing at the capital letter.
    local lower; lower="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')"
    if [ "$lower" != "$name" ]; then
        info "Named ${lower}: browsers send host names in lowercase"
        name="$lower"
    fi

    mkdir -p "$root/sites"
    # Relative, not absolute. The containers mount PROJECTS_DIR at a different path,
    # so an absolute link resolves on the host and points at nothing inside.
    # Both ends live under $root, so "../" plus the remainder is all it takes -- and
    # it avoids `ln -r`, which macOS does not have.
    ln -sfn "../${abs#"$root"/}" "$root/sites/$name"
    info "https://${name}.$(dev_domain)"
}

# ── forge url ──
#
# Where a project is served, without publishing anything. The answer the
# resolver would give for the folder: a sites/ link pointing at it if there is
# one, otherwise the path spelt as a host, right to left and joined with "--"
# (projects/shop/public -> public--shop--projects). A framework root with
# public/ inside answers for public/, where its index.php is.
# Fields are split on \x1f, not a tab: read treats a tab as whitespace and
# folds an empty first field away, which shifted the problem into the docroot.
url_for() { # abs dir -> "host<US>docroot<US>problem"
    local abs="$1" root link name="" rel seg host="" problem=""
    root="$(cd "$(projects_dir)" 2>/dev/null && pwd -P)" || return 1
    abs="$(cd "$abs" && pwd -P)"

    if [ ! -f "$abs/index.php" ] && [ -f "$abs/public/index.php" ]; then
        abs="$abs/public"
    fi

    for link in "$root"/sites/*; do
        [ -L "$link" ] || continue
        if [ "$(cd "$link" 2>/dev/null && pwd -P)" = "$abs" ]; then
            name="$(basename "$link")"; break
        fi
    done

    if [ -n "$name" ]; then
        host="$name"
        [ "$name" = "$(tr '[:upper:]' '[:lower:]' <<<"$name")" ] \
            || problem="the sites/ link has capitals; browsers send the host in lowercase"
    else
        case "$abs" in
            "$root") problem="this is the projects folder itself, not a project" ;;
            "$root"/*)
                rel="${abs#"$root"/}"
                local -a parts=(); IFS=/ read -r -a parts <<<"$rel"
                local i
                for (( i=${#parts[@]}-1; i>=0; i-- )); do
                    seg="${parts[$i]}"
                    if [[ ! "$seg" =~ ^[A-Za-z0-9-]+$ ]] || [[ "$seg" == *--* ]]; then
                        problem="'$seg' cannot be part of a host name; publish it with: forge link"
                    elif [ "$seg" != "$(tr '[:upper:]' '[:lower:]' <<<"$seg")" ]; then
                        problem="'$seg' has capitals, which a browser never sends; publish it with: forge link"
                    fi
                    host="${host:+$host--}$(tr '[:upper:]' '[:lower:]' <<<"$seg")"
                done ;;
            *) problem="outside $(projects_dir), so the containers cannot see it" ;;
        esac
    fi
    printf '%s\x1f%s\x1f%s\n' "$host" "$abs" "$problem"
}

cmd_url() {
    need_env
    local json=0 arg="" abs host docroot problem domain def v
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) json=1 ;;
            *) arg="$1" ;;
        esac
        shift
    done

    # An app's name answers before any folder: `forge url my-api`. With no
    # argument, the app whose folder you are in, if there is one.
    local app=""
    if [ -n "$arg" ] && app_exists "$arg"; then app="$arg"
    elif [ -z "$arg" ]; then
        local here n; here="$(cd "$INVOCATION_DIR" && pwd -P)"
        for n in $(app_names); do [ "$(app_get "$n" dir)" = "$here" ] && { app="$n"; break; }; done
    fi
    if [ -n "$app" ]; then
        local running=false; app_alive "$app" && running=true
        if [ "$json" = 1 ]; then
            printf '{"type":"app","name":%s,"url":%s,"target":%s,"port":%s,"running":%s,"reachable":%s,"dir":%s}\n' \
                "$(json_str "$app")" "$(json_str "https://$app.$(dev_domain)")" \
                "$(json_str "$(app_get "$app" service):$(app_get "$app" port)")" "$(app_get "$app" port)" \
                "$running" "$running" "$(json_str "$(app_get "$app" dir)")"
        else
            echo "https://$app.$(dev_domain)"
            [ "$running" = true ] || warn "$app is not running:  forge app start $app" >&2
        fi
        return 0
    fi

    abs="$(cd "$INVOCATION_DIR" && cd "${arg:-.}" 2>/dev/null && pwd)" \
        || { err "No such folder: ${arg:-.}"; exit 1; }
    IFS=$'\x1f' read -r host docroot problem <<<"$(url_for "$abs")"
    domain="$(dev_domain)"; def="$(current_version)"

    if [ "$json" = 1 ]; then
        printf '{"url":%s,"docroot":%s,"php":%s,"reachable":%s,"problem":%s,"by_version":{' \
            "$( [ -n "$host" ] && [ -z "$problem" ] && json_str "https://${host}.${domain}" || printf null)" \
            "$(json_str "$docroot")" "$(json_str "$(pretty <<<"$def")")" \
            "$( [ -z "$problem" ] && echo true || echo false)" \
            "$( [ -n "$problem" ] && json_str "$problem" || printf null)"
        local first=1
        if [ -n "$host" ] && [ -z "$problem" ]; then
            while IFS= read -r v; do
                [ -n "$v" ] || continue
                [ "$first" = 1 ] || printf ','; first=0
                printf '%s:%s' "$(json_str "$(pretty <<<"$v")")" "$(json_str "https://${host}--p${v}.${domain}")"
            done <<<"$(installed_versions)"
        fi
        printf '}}\n'
        [ -z "$problem" ] || exit 1
        return 0
    fi

    if [ -n "$problem" ]; then
        err "$docroot has no URL: $problem"
        exit 1
    fi
    echo "https://${host}.${domain}"
    while IFS= read -r v; do
        [ -n "$v" ] && [ "$v" != "$def" ] || continue
        echo "https://${host}--p${v}.${domain}   (PHP $(pretty <<<"$v"))"
    done <<<"$(installed_versions)"
}
