# shellcheck shell=bash
# forge app, type vite: the Vite dev server, in the default PHP container (Node
# and pnpm live there), listening on every interface so Apache can reach it.
# Sourced by lib/forge/app.sh, which documents the functions each type defines.

app_vite_detect() { [ -f "$1/package.json" ] && grep -q '"vite"' "$1/package.json"; }

app_vite_service() { echo "php$(current_version)dev"; }

# The project's own package manager, by its lockfile.
app_node_runner() { # exec|run
    if [ -f "$APP_DIR/pnpm-lock.yaml" ]; then echo "pnpm $1"
    elif [ -f "$APP_DIR/yarn.lock" ]; then echo yarn
    elif [ "$1" = exec ]; then echo "npx --no-install"
    else echo "npm run"; fi
}

app_vite_command() {
    printf '%s vite --host 0.0.0.0 --port "$PORT" --strictPort %s' "$(app_node_runner exec)" "$APP_CMD"
}
