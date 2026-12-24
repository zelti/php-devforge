# shellcheck shell=bash
# forge app, type node: the project's own `dev` script, in the default PHP
# container, with PORT and HOST=0.0.0.0 set (many servers default to
# 127.0.0.1, which Apache cannot reach from its own container).
# Sourced by lib/forge/app.sh, which documents the functions each type defines.

app_node_detect() { [ -f "$1/package.json" ] && grep -qE '"dev"[[:space:]]*:' "$1/package.json"; }

app_node_service() { echo "php$(current_version)dev"; }

app_node_command() {
    if [ -n "$APP_CMD" ]; then printf '%s dev -- %s' "$(app_node_runner run)" "$APP_CMD"
    else printf '%s dev' "$(app_node_runner run)"; fi
}
