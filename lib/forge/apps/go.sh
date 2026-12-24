# shellcheck shell=bash
# forge app, type go: compiled in the Go container, then the binary is run.
# Sourced by lib/forge/app.sh, which documents the functions each type defines.

# A go.mod inside the Go folder.
app_go_detect() { go_on && go_wd "$1" >/dev/null && [ -f "$1/go.mod" ]; }

app_go_service() { echo godev; }

# "package main" in a non-test file; external tests are package main_test.
app_go_is_main() { # dir
    local f
    for f in "${1%/}"/*.go; do
        case "$f" in *_test.go) continue ;; esac
        [ -f "$f" ] && grep -qE '^package main([[:space:]]|//|$)' "$f" && return 0
    done
    return 1
}

# The package to build: --main if given; else the folder itself when it is
# package main; else its only ./cmd/<x>. Several is a question, not a guess.
app_go_main() {
    [ -n "$APP_MAIN" ] && { echo "$APP_MAIN"; return; }
    if app_go_is_main "$APP_DIR"; then echo .; return; fi
    local mains=() d
    for d in "$APP_DIR"/cmd/*/; do
        [ -d "$d" ] && app_go_is_main "$d" && mains+=("./cmd/$(basename "$d")")
    done
    case "${#mains[@]}" in
        1) echo "${mains[0]}" ;;
        0) err "No main package in $APP_DIR or its cmd/ folder."
           echo "  Name it:  --main ./path/to/main" >&2; return 1 ;;
        *) err "More than one program here: ${mains[*]}"
           echo "  Pick one:  --main ${mains[0]}" >&2; return 1 ;;
    esac
}

# Built next to the one that may be running, then swapped in: a failed build
# leaves the running app alone. Prints the binary's hash, which is how start
# tells "nothing changed" from "restart".
app_go_build() {
    local main; main="$(app_go_main)" || return 1
    app_exec godev '
        cd "$1" || exit 1
        mkdir -p /home/devforge/.forge-apps
        out="/home/devforge/.forge-apps/$2"
        go build -o "$out.new" "$3" >&2 || exit 1
        sha256sum "$out.new" | cut -d" " -f1
        mv -f "$out.new" "$out"' "$APP_WD" "$APP_NAME" "$main"
}

app_go_command() { printf '/home/devforge/.forge-apps/%s %s' "$APP_NAME" "$APP_CMD"; }

# rm: the binary built for this name.
app_go_clean() { app_exec godev 'rm -f "/home/devforge/.forge-apps/$1" "/home/devforge/.forge-apps/$1.new"' "$APP_NAME"; }
