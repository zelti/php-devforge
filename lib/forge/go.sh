# shellcheck shell=bash
# The Go container: forge go, and forge run inside GO_PROJECTS_DIR.
# Sourced by bin/forge from the repo root. Definitions only; the helpers they
# call (info/warn/err, need_env, is_on...) are bin/forge's own.

# ── Go ──
#
# The Go container sees one folder, GO_PROJECTS_DIR, mounted at the same path it
# has here (docker-compose.yml says why). So a host directory needs no
# translating, only checking that it is inside -- with -P on both sides, so a
# symlinked spelling of the same folder still counts.
go_dir() { sed -ne 's/^GO_PROJECTS_DIR=//p' .env 2>/dev/null | head -1; }

go_wd() { # host dir -> the same dir, resolved; 1 when Go is off or it is outside
    local root abs
    is_on go || return 1
    root="$(go_dir)"
    [ -n "$root" ] || return 1
    root="$(cd "$root" 2>/dev/null && pwd -P)" || return 1
    abs="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
    case "$abs" in
        "$root"|"$root"/*) printf '%s\n' "$abs" ;;
        *) return 1 ;;
    esac
}

go_on() { is_on go && [ -n "$(go_dir)" ]; }

need_go() {
    go_on && return 0
    err "Go is off."
    echo "  Turn it on:  forge go on <folder with your Go projects>" >&2
    exit 1
}

# Plain `bash -c`, not the login shell the PHP side needs for nvm: Debian's
# /etc/profile resets PATH and would drop Go from it.
run_go() { # dir-or-empty, command...
    local dir="$1" wd root; shift
    need_go
    need_running godev
    root="$(go_dir)"
    if [ -n "$dir" ]; then
        case "$dir" in /*) ;; *) dir="$root/$dir" ;; esac
        wd="$(go_wd "$dir")" || { err "No such folder under $root: $dir"; exit 1; }
    else
        wd="$(go_wd "$INVOCATION_DIR")" || {
            err "You are not inside $root, so there is no Go project to run this in."
            echo "  cd into it, or name it:  forge run --go -C my-app $1 ..." >&2
            exit 1
        }
    fi
    local cmdline; cmdline="$(printf '%q ' "$@")"
    local tty=(); [ -t 0 ] && [ -t 1 ] && tty=(-t)
    exec docker exec -i "${tty[@]+"${tty[@]}"}" -u devforge -w "$wd" \
         godev bash -c "$cmdline"
}

cmd_go() {
    need_env
    case "${1:-status}" in
        status)
            if go_on; then
                echo "  go:      ON"
                echo "  folder:  $(go_dir)"
                if grep -qx godev <<<"$(docker ps --format '{{.Names}}' 2>/dev/null)"; then
                    echo "  version: $(docker exec godev go env GOVERSION 2>/dev/null || echo '?')"
                else
                    echo "  godev is not running  (forge start)"
                fi
            else
                echo "  go:      off   (forge go on <folder>)"
            fi
            ;;
        on)
            local dir="${2:-$(go_dir)}" abs
            [ -n "$dir" ] || {
                err "Which folder holds your Go projects?"
                echo "  e.g.  forge go on ~/Projects/go" >&2; exit 1; }
            case "$dir" in /*) ;; *) dir="$INVOCATION_DIR/$dir" ;; esac
            abs="$(cd "$dir" 2>/dev/null && pwd -P)" || { err "No such folder: $dir"; exit 1; }
            # .env is read as shell by compose and the installer: a space or a
            # quote in the value breaks every command, not just this one.
            case "$abs" in
                *[!A-Za-z0-9._/+@-]*)
                    err "The Go folder's path can only have letters, digits and . _ - + @ /"
                    echo "  $abs" >&2; exit 1 ;;
            esac
            # Mounted at its own path inside the container, so it must not land
            # on top of what the image needs.
            case "$abs" in
                /|/bin|/bin/*|/boot*|/dev*|/etc|/etc/*|/lib*|/opt|/proc*|/root|/root/*|/run*|/sbin*|/srv|/sys*|/tmp|/usr|/usr/*|/var|/var/*|/go-cache*|/caroot*|/home|/home/devforge|/home/devforge/*)
                    err "$abs cannot be the Go folder: it would cover part of the container."; exit 1 ;;
            esac
            # Overlapping the PHP projects would send every forge run there to Go.
            local php_root; php_root="$(cd "$(projects_dir)" 2>/dev/null && pwd -P)" || php_root=""
            if [ -n "$php_root" ]; then
                case "$abs/" in "$php_root"/*) err "$abs is inside your PHP projects folder; Go needs its own."; exit 1 ;; esac
                case "$php_root/" in "$abs"/*) err "$abs holds your PHP projects folder; Go needs its own."; exit 1 ;; esac
            fi
            if grep -q '^GO_PROJECTS_DIR=' .env; then
                sed -i "s|^GO_PROJECTS_DIR=.*|GO_PROJECTS_DIR=${abs}|" .env
            else
                printf '\nGO_PROJECTS_DIR=%s\n' "$abs" >> .env
            fi
            if is_on go; then compose_up; else cmd_profile on go; fi
            info "Go projects: $abs"
            echo "  Inside it, forge run uses Go:  forge run go test ./..."
            ;;
        off)
            cmd_profile off go ;;
        *) err "forge go [status|on <folder>|off]"; exit 1 ;;
    esac
}
