# shellcheck shell=bash
# forge app: a program that serves HTTP itself -- a Go binary, Vite, a Node
# server -- kept running in one of our containers and reachable at
# https://<name>.<dev domain>.
# Sourced by bin/forge from the repo root. Definitions only; the helpers they
# call (info/warn/err, need_env, is_on...) are bin/forge's own.
#
# How the pieces fit:
#   custom/apps/<name>.conf   what to run: type, folder, port... (the registry;
#                             survives containers being recreated)
#   custom/apps/<name>.log    its output, written from inside the container
#   custom/apps/<name>.pid    "pid starttime hash" of the running process
#   custom/proxy/<name>       "<service>:<port>", which Apache and nginx read on
#                             every request to send <name>.<domain> there
#
# What differs per kind of app lives in lib/forge/apps/<type>.sh, one file per
# type, each defining the same functions (a strategy):
#   app_<type>_detect <host dir>   0 when the folder looks like this type
#   app_<type>_service             the compose service it runs in
#   app_<type>_build               optional: compile, print the result's hash
#   app_<type>_command             the command line, given APP_* variables
#   app_<type>_clean               optional: what rm removes inside the container
# Everything else -- ports, the process, logs, the proxy file -- is shared here.

# Shared by the types that are Node underneath (vite, node): the project's own
# package manager, by its lockfile.
app_node_runner() { # exec|run
    if [ -f "$APP_DIR/pnpm-lock.yaml" ]; then echo "pnpm $1"
    elif [ -f "$APP_DIR/yarn.lock" ]; then echo yarn
    elif [ "$1" = exec ]; then echo "npx --no-install"
    else echo "npm run"; fi
}

APPS_DIR="custom/apps"
APPS_PROXY_DIR="custom/proxy"
APP_TYPES="go vite node"
APP_FIRST_PORT=8090

# One per entry in APP_TYPES. Sourced by name rather than in a loop so
# the linter follows them.
# shellcheck source=lib/forge/apps/go.sh
. "$FORGE_DIR"/lib/forge/apps/go.sh
# shellcheck source=lib/forge/apps/vite.sh
. "$FORGE_DIR"/lib/forge/apps/vite.sh
# shellcheck source=lib/forge/apps/node.sh
. "$FORGE_DIR"/lib/forge/apps/node.sh

# ── The registry ──

app_conf() { printf '%s/%s.conf\n' "$APPS_DIR" "$1"; }
app_exists() { [ -f "$(app_conf "$1")" ]; }

app_get() { # name key
    sed -ne "s/^$2=//p" "$(app_conf "$1")" 2>/dev/null | head -1
}

app_names() {
    local f
    for f in "$APPS_DIR"/*.conf; do
        [ -e "$f" ] || continue
        f="${f##*/}"; printf '%s\n' "${f%.conf}"
    done
}

# Built from the APP_* variables. Values are plain text read back with sed,
# never sourced, so a quote in an argument cannot run anything.
app_conf_text() {
    printf 'type=%s\nservice=%s\ndir=%s\nmain=%s\nport=%s\ncmd=%s\n' \
        "$APP_TYPE" "$APP_SERVICE" "$APP_DIR" "$APP_MAIN" "$APP_PORT" "$APP_CMD"
}

# Only once the app is up: a start that fails leaves the registry as it was.
app_save() { # name
    mkdir -p "$APPS_DIR"
    app_conf_text > "$(app_conf "$1").tmp"
    mv "$(app_conf "$1").tmp" "$(app_conf "$1")"
}

# DNS label rules, minus "--" (the folder separator in host names) and "mail"
# (Mailpit's own host, which its vhost answers before any of this).
app_name_ok() {
    case "$1" in
        mail|*--*) return 1 ;;
    esac
    [ "${#1}" -le 63 ] && grep -qE '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$' <<<"$1"
}

# ── The container side ──

# Who runs it and how: the PHP containers need a login shell for nvm, Go must
# not have one (Debian's /etc/profile drops Go from PATH).
app_user()  { case "$1" in godev) echo devforge ;; *) echo php-devforge ;; esac; }
app_shell() { case "$1" in godev) echo "-c" ;; *) echo "-lc" ;; esac; }

app_exec() { # service, script, args...
    local svc="$1" script="$2"; shift 2
    docker exec -u "$(app_user "$svc")" "$svc" bash "$(app_shell "$svc")" "$script" forge-app "$@" </dev/null
}

# The folder as the service sees it: Go's is mounted at its own path, the PHP
# containers' at /home/php-devforge/public_html.
app_container_dir() { # service host-dir
    case "$1" in
        godev) go_wd "$2" ;;
        *)     container_path "$2" ;;
    esac
}

# A process is ours only if its start time still matches: a pid alone can be
# reused once the app dies, and stop would then kill something else.
app_alive() { # name [service, while it is not saved yet] -> 0 when running
    local name="$1" svc="${2:-}" pid st
    [ -f "$APPS_DIR/$name.pid" ] || return 1
    read -r pid st _ < "$APPS_DIR/$name.pid" || return 1
    [ -n "$pid" ] && [ -n "$st" ] || return 1
    [ -n "$svc" ] || svc="$(app_get "$name" service)"
    container_running "$svc" || return 1
    app_exec "$svc" 's="$(sed "s/.*) //" "/proc/$1/stat" 2>/dev/null | cut -d" " -f20)"; [ -n "$s" ] && [ "$s" = "$2" ]' \
        "$pid" "$st" 2>/dev/null
}

app_pid() { [ -f "$APPS_DIR/$1.pid" ] && cut -d' ' -f1 "$APPS_DIR/$1.pid"; }

port_open() { # service port -> 0 when something accepts on it
    app_exec "$1" '(exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null' "$2"
}

# The first port from 8090 that no other app has claimed and nothing in the
# container is using right now.
app_free_port() { # service name
    local p="$APP_FIRST_PORT" n taken
    taken="$(for n in $(app_names); do [ "$n" = "$2" ] || app_get "$n" port; done)"
    while [ "$p" -le 65535 ]; do
        if ! grep -qx "$p" <<<"$taken" && ! port_open "$1" "$p"; then
            echo "$p"; return 0
        fi
        p=$((p + 1))
    done
    return 1
}

app_stop_process() { # name
    local name="$1" svc pid
    app_alive "$name" || { rm -f "$APPS_DIR/$name.pid"; return 0; }
    svc="$(app_get "$name" service)"; pid="$(app_pid "$name")"
    # setsid made it a group leader: the group takes its children with it
    # (go run's binary, npm's node).
    app_exec "$svc" 'kill -TERM -- "-$1" 2>/dev/null
        for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 -- "-$1" 2>/dev/null || exit 0; sleep 0.5; done
        kill -KILL -- "-$1" 2>/dev/null; exit 0' "$pid" || true
    rm -f "$APPS_DIR/$name.pid"
}

# ── forge app start ──

app_usage() {
    cat >&2 <<'EOF'
  forge app start <name> [--type go|vite|node] [--port N] [-C DIR] [--main PKG] [-- ARGS...]
  forge app start <name> --in <php84|go|...> [-C DIR] [--port N] -- <command...>
  forge app stop|rm|logs <name>      forge app ls [--json]
EOF
}

app_service_of() { # --in value -> compose service
    case "$1" in
        go|godev) echo godev ;;
        php[0-9][0-9]|php[0-9][0-9]dev) echo "${1%dev}dev" ;;
        [0-9].[0-9]|[0-9][0-9]) echo "php$(normalise "$1")dev" ;;
        *) return 1 ;;
    esac
}

# start is four steps, each one a function below: work out what to run
# (app_resolve, which sets the APP_* variables the strategies read), build it
# if its type compiles, run it unless what runs already matches, and point the
# name at it.
app_start() {
    app_resolve "$@"
    local name="$APP_NAME" svc="$APP_SERVICE" port="$APP_PORT"

    # A type that compiles (Go) does it first, so a broken build fails here
    # with the compiler's words, and the app that is running keeps running.
    local hash=""
    if declare -F "app_${APP_TYPE}_build" >/dev/null; then
        hash="$("app_${APP_TYPE}_build")" || exit 1
    fi

    local changed=1 old_conf=""
    app_exists "$name" && old_conf="$(cat "$(app_conf "$name")")"
    # A new port taken by something else fails before the running app is touched.
    if [ "$port" != "$(app_get "$name" port)" ] && port_open "$svc" "$port"; then
        app_port_taken
    fi
    if app_alive "$name"; then
        local old_hash; old_hash="$(cut -d' ' -f3 "$APPS_DIR/$name.pid")"
        if [ "$old_conf" = "$(app_conf_text)" ] && [ "$old_hash" = "$hash" ]; then
            changed=0
        else
            app_stop_process "$name"
        fi
    fi

    if [ "$changed" = 1 ]; then
        port_open "$svc" "$port" && app_port_taken
        app_launch "$hash"
    fi
    app_publish

    if [ "$changed" = 1 ]; then info "$name is up"; else info "$name was already up to date"; fi
    echo "  https://$name.$(dev_domain)   ($APP_TYPE in $svc, port $port)"
    if [ -d "$(projects_dir)/$name" ]; then
        warn "A folder called $name is in your projects too; this app answers that name now."
    fi
}

app_port_taken() {
    err "Something else in $APP_SERVICE is already listening on port $APP_PORT."
    echo "  Pick another:  forge app start $APP_NAME --port <n>   (or leave --port out)" >&2
    exit 1
}

# The arguments, over what was saved last time, into APP_NAME, APP_TYPE,
# APP_SERVICE, APP_DIR (host), APP_WD (container), APP_MAIN, APP_PORT, APP_CMD.
# Exits with the reason when any of it cannot be worked out.
app_resolve() {
    local name="${1:-}"; shift || true
    [ -n "$name" ] || { err "Which app?"; app_usage; exit 1; }
    app_name_ok "$name" || {
        err "'$name' cannot be an app name: lowercase letters, digits and single dashes, up to 63, not 'mail'."
        exit 1; }

    # What was saved last time is the default for everything not given now.
    local type="" port="" dir="" main="" in="" cmd="" have_args=0
    if app_exists "$name"; then
        type="$(app_get "$name" type)"; port="$(app_get "$name" port)"
        dir="$(app_get "$name" dir)";  main="$(app_get "$name" main)"
        cmd="$(app_get "$name" cmd)"
        [ "$type" = custom ] && in="$(app_get "$name" service)"
    fi
    local new_dir="" new_type="" new_in=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --type|--port|-C|--dir|--main|--in)
                [ $# -ge 2 ] && [ -n "$2" ] || { err "$1 needs a value"; app_usage; exit 1; } ;;
        esac
        case "$1" in
            --type)   new_type="${2:-}"; shift 2 ;;
            --port)   port="${2:-}"; shift 2 ;;
            -C|--dir) new_dir="${2:-}"; shift 2 ;;
            --main)   main="${2:-}"; shift 2 ;;
            --in)     new_in="${2:-}"; shift 2 ;;
            --)       shift; have_args=1; break ;;
            *) err "Unknown option: $1"; app_usage; exit 1 ;;
        esac
    done

    # The folder: -C (absolute, or under the Go or PHP projects), else where you
    # are when nothing is saved yet.
    if [ -n "$new_dir" ]; then
        case "$new_dir" in
            /*) dir="$new_dir" ;;
            *)  if [ -d "$INVOCATION_DIR/$new_dir" ]; then dir="$INVOCATION_DIR/$new_dir"
                elif [ -n "$(go_dir)" ] && [ -d "$(go_dir)/$new_dir" ]; then dir="$(go_dir)/$new_dir"
                else dir="$(projects_dir)/$new_dir"; fi ;;
        esac
    fi
    [ -n "$dir" ] || dir="$INVOCATION_DIR"
    dir="$(cd "$dir" 2>/dev/null && pwd -P)" || { err "No such folder: $dir"; exit 1; }

    # The type: --in means a command of your own; --type is taken as given;
    # otherwise each strategy is asked, in order, whether the folder is its kind.
    if [ -n "$new_in" ]; then in="$new_in"; type=custom; fi
    if [ -n "$new_type" ]; then
        case " $APP_TYPES " in *" $new_type "*) type="$new_type"; in="" ;;
            *) err "Unknown type: $new_type (one of: $APP_TYPES, or --in <container> -- <command>)"; exit 1 ;;
        esac
    fi
    if [ -z "$type" ]; then
        local t
        for t in $APP_TYPES; do
            if "app_${t}_detect" "$dir"; then type="$t"; break; fi
        done
        [ -n "$type" ] || {
            err "Could not tell what kind of app is in $dir."
            echo "  Say it:  forge app start $name --type go|vite|node" >&2
            echo "  or run your own:  forge app start $name --in php84 -- <command>" >&2
            exit 1; }
    fi

    # After --: for --in, the command line itself, run by bash, so '$PORT' in
    # single quotes reaches it; for the other types, extra arguments for the
    # program, each kept whole.
    if [ "$have_args" = 1 ]; then
        if [ $# -eq 0 ]; then cmd=""
        elif [ "$type" = custom ]; then cmd="$*"
        else cmd="$(printf '%q ' "$@")"; cmd="${cmd% }"; fi
    elif [ -n "$new_type$new_in" ]; then
        # A different kind of app: the old command or arguments do not carry over.
        cmd=""
    fi

    local svc
    if [ "$type" = custom ]; then
        svc="$(app_service_of "$in")" || { err "Unknown container for --in: $in (php84, go...)"; exit 1; }
        [ -n "$cmd" ] || { err "--in needs the command after --"; app_usage; exit 1; }
    else
        svc="$("app_${type}_service")"
    fi
    [ "$svc" = godev ] && need_go
    need_running "$svc"
    app_exec "$svc" 'test -d /forge-apps' 2>/dev/null || {
        err "$svc was created before forge app existed and has no /forge-apps."
        echo "  Recreate it:  forge start" >&2; exit 1; }

    local wd; wd="$(app_container_dir "$svc" "$dir")" || {
        if [ "$svc" = godev ]; then err "$dir is not inside your Go folder ($(go_dir))."
        else err "$dir is not inside your projects folder ($(projects_dir))."; fi
        exit 1; }

    # The port: --port, else the saved one, else the first free one.
    if [ -n "$port" ]; then
        case "$port" in *[!0-9]*|"") err "Not a port: $port"; exit 1 ;; esac
        port=$((10#$port))
        if [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then err "Use a port from 1024 to 65535."; exit 1; fi
        local other
        for other in $(app_names); do
            [ "$other" != "$name" ] && [ "$(app_get "$other" port)" = "$port" ] \
                && [ "$(app_get "$other" service)" = "$svc" ] && {
                err "Port $port is already $other's."; exit 1; }
        done
    else
        port="$(app_free_port "$svc" "$name")" || { err "No free port in $svc."; exit 1; }
    fi

    APP_TYPE="$type"; APP_SERVICE="$svc"; APP_DIR="$dir"; APP_WD="$wd"
    APP_MAIN="$main"; APP_PORT="$port"; APP_CMD="$cmd"; APP_NAME="$name"
}

# Starts the process in its container and waits for its port; exits with the
# last lines of its log when it dies on the way.
app_launch() { # hash
    local name="$APP_NAME" svc="$APP_SERVICE" port="$APP_PORT" wd="$APP_WD" hash="$1"
    local command; command="$("app_${APP_TYPE}_command")"
    : > "$APPS_DIR/$name.log"
    # setsid: its own session and process group, so stop takes the whole
    # tree, and it outlives this docker exec. Every descriptor goes to the
    # log or /dev/null, or the exec would wait on them.
    local started
    started="$(app_exec "$svc" '
        cd "$1" || exit 1
        export PORT="$2" HOST=0.0.0.0
        setsid bash -c "$3" >"/forge-apps/$4.log" 2>&1 </dev/null &
        pid=$!
        echo "$pid $(sed "s/.*) //" "/proc/$pid/stat" | cut -d" " -f20)"' \
        "$wd" "$port" "$command" "$name")" || { err "Could not start $name."; exit 1; }
    printf '%s %s\n' "$started" "$hash" > "$APPS_DIR/$name.pid"

    # Up when the port answers; dead if the process is gone first. A dev
    # server can take a while on its first run (Vite pre-bundles).
    local i
    for i in $(seq 1 60); do
        if ! app_alive "$name" "$svc"; then
            err "$name stopped while starting. Last lines of its log:"
            tail -n 20 "$APPS_DIR/$name.log" | sed 's/^/    /' >&2
            rm -f "$APPS_DIR/$name.pid"
            exit 1
        fi
        port_open "$svc" "$port" && break
        [ "$i" = 60 ] && warn "$name is running but not answering on port $port yet. Its log: $APPS_DIR/$name.log"
        sleep 0.5
    done
}

# Saved only now that it runs: a start that failed leaves nothing behind.
app_publish() {
    app_save "$APP_NAME"
    mkdir -p "$APPS_PROXY_DIR"
    printf '%s:%s\n' "$APP_SERVICE" "$APP_PORT" > "$APPS_PROXY_DIR/$APP_NAME.tmp"
    mv "$APPS_PROXY_DIR/$APP_NAME.tmp" "$APPS_PROXY_DIR/$APP_NAME"
}

app_stop() {
    local name="${1:-}"
    [ -n "$name" ] || { err "Which app?"; app_usage; exit 1; }
    app_exists "$name" || return 0
    app_stop_process "$name"
    info "$name stopped (its address stays; forge app start $name brings it back)"
}

app_rm() {
    local name="${1:-}"
    [ -n "$name" ] || { err "Which app?"; app_usage; exit 1; }
    app_name_ok "$name" || return 0
    if app_exists "$name"; then
        app_stop_process "$name"
        # What a type leaves inside its container (Go: the built binary).
        local t; t="$(app_get "$name" type)"
        if declare -F "app_${t}_clean" >/dev/null && container_running "$(app_get "$name" service)"; then
            APP_NAME="$name" "app_${t}_clean" || true
        fi
    fi
    rm -f "$(app_conf "$name")" "$APPS_DIR/$name.log" "$APPS_DIR/$name.pid" "$APPS_PROXY_DIR/$name"
    info "$name removed"
}

app_logs() {
    local name="${1:-}" follow=""
    [ "${2:-}" = -f ] && follow=1
    [ -n "$name" ] && app_exists "$name" || { err "No app called '${name}'."; exit 1; }
    if [ -n "$follow" ]; then tail -n 100 -f "$APPS_DIR/$name.log"
    else tail -n 100 "$APPS_DIR/$name.log" 2>/dev/null || true; fi
}

# --in <container> -- <command>: the command as given.
app_custom_command() { printf '%s' "$APP_CMD"; }

app_ls() {
    local json="" n first=1 running pid
    [ "${1:-}" = --json ] && json=1
    if [ -n "$json" ]; then printf '['; fi
    for n in $(app_names); do
        if app_alive "$n"; then running=true; pid="$(app_pid "$n")"; else running=false; pid=""; fi
        if [ -n "$json" ]; then
            [ "$first" = 1 ] || printf ','; first=0
            printf '{"name":%s,"type":%s,"service":%s,"dir":%s,"port":%s,"running":%s,"pid":%s,"url":%s,"log":%s,"conflict":%s}' \
                "$(json_str "$n")" "$(json_str "$(app_get "$n" type)")" "$(json_str "$(app_get "$n" service)")" \
                "$(json_str "$(app_get "$n" dir)")" "$(app_get "$n" port)" "$running" "${pid:-null}" \
                "$(json_str "https://$n.$(dev_domain)")" "$(json_str "$FORGE_DIR/$APPS_DIR/$n.log")" \
                "$(json_bool test -d "$(projects_dir)/$n")"
        else
            printf '  %-28s %-5s %-6s %-8s %s\n' "https://$n.$(dev_domain)" "$(app_get "$n" type)" \
                "$(app_get "$n" port)" "$([ "$running" = true ] && echo up || echo DOWN)" "$(app_get "$n" dir)"
        fi
    done
    if [ -n "$json" ]; then printf ']\n'
    elif [ -z "$(app_names)" ]; then echo "  No apps. Start one:  forge app start <name>"; fi
}

cmd_app() {
    need_env
    local action="${1:-ls}"; shift || true
    case "$action" in
        start) app_start "$@" ;;
        stop)  app_stop "$@" ;;
        rm)    app_rm "$@" ;;
        logs)  app_logs "$@" ;;
        ls|list) app_ls "$@" ;;
        *) err "Unknown: forge app $action"; app_usage; exit 1 ;;
    esac
}
