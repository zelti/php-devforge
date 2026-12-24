# shellcheck shell=bash
# Machine-readable output: forge status --json and the JSON helpers.
# Sourced by bin/forge from the repo root. Definitions only; the helpers they
# call (info/warn/err, need_env, is_on...) are bin/forge's own.

# ── Machine-readable output ─────────────────────────────────────────────────
#
# For the commands an agent or a script asks before deciding something:
# `status --json`, `url --json`, `tunnel status --json`. Not for the ones that
# do something -- their output is another program's, or a person's to read.
# The keys are a contract (DOCS.md, "JSON output"): add, do not rename.
# Written by hand rather than through jq, which the host may not have.

json_str() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"; s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"
    printf '"%s"' "$s"
}

# stdin lines -> a JSON array of strings
json_list() {
    local line first=1
    printf '['
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        [ "$first" = 1 ] || printf ','
        json_str "$line"; first=0
    done
    printf ']'
}

json_bool() { if "$@"; then printf true; else printf false; fi; }

# One object per database or mail service that is on: where the code reaches
# it (host/port, inside the network) and where a desktop client does
# (host_port, on 127.0.0.1). The ports follow the compose files: 54NN for
# PostgreSQL NN, 33NN for MariaDB NN.
status_services_json() {
    local p first=1 user pass nn
    user="$(sed -ne 's/^USER_DEV=//p' .env)"; pass="$(sed -ne 's/^PASSWD_DEV=//p' .env)"
    printf '['
    while IFS= read -r p; do
        case "$p" in
            pg[0-9]*)
                nn="${p#pg}"
                [ "$first" = 1 ] || printf ','; first=0
                printf '{"profile":%s,"kind":"postgres","version":%s,"host":%s,"port":5432,"host_port":%s,"user":%s,"password":%s}' \
                    "$(json_str "$p")" "$(json_str "$nn")" "$(json_str "postgres${nn}dev")" "$((5400 + 10#$nn))" \
                    "$(json_str "$user")" "$(json_str "$pass")" ;;
            mariadb[0-9]*)
                nn="${p#mariadb}"
                [ "$first" = 1 ] || printf ','; first=0
                printf '{"profile":%s,"kind":"mariadb","version":%s,"host":%s,"port":3306,"host_port":%s,"user":%s,"password":%s,"database":%s}' \
                    "$(json_str "$p")" "$(json_str "$nn")" "$(json_str "${p}dev")" "$((3300 + 10#$nn))" \
                    "$(json_str "$user")" "$(json_str "$pass")" "$(json_str "$user")" ;;
            mail)
                [ "$first" = 1 ] || printf ','; first=0
                printf '{"profile":"mail","kind":"smtp","host":"mailpit","port":1025,"web":%s}' \
                    "$(json_str "https://mail.$(dev_domain)")" ;;
        esac
    done <<<"$(enabled_profiles)"
    printf ']'
}

status_json() {
    local def containers
    def="$(current_version)"
    # Service and state only: the rest of `ps` is for people. Nothing (an
    # empty list) when Docker is not answering, rather than an error.
    containers="$(docker compose ps --format '{{.Service}}	{{.State}}' 2>/dev/null || true)"
    printf '{'
    printf '"forge_version":%s,' "$(json_str "$(forge_version_number)")"
    printf '"forge_dir":%s,' "$(json_str "$FORGE_DIR")"
    printf '"domain":%s,' "$(json_str "$(dev_domain)")"
    printf '"projects_dir":%s,' "$(json_str "$(projects_dir)")"
    printf '"php":{"default":%s,"installed":%s},' \
        "$(json_str "$(pretty <<<"$def")")" "$(installed_versions | pretty | json_list)"
    printf '"web_server":%s,' "$(json_str "$(if is_on nginx; then echo nginx; else echo apache; fi)")"
    printf '"images":%s,' "$(json_str "$(sed -ne 's/^IMAGE_MODE=//p' .env | grep . || echo missing)")"
    printf '"profiles":%s,' "$(enabled_profiles | json_list)"
    printf '"services":%s,' "$(status_services_json)"
    printf '"tunnel":{"on":%s},' "$(json_bool is_on tunnel)"
    printf '"go":{"on":%s,"dir":%s},' "$(json_bool go_on)" "$(json_str "$(go_dir)")"
    printf '"containers":['
    local first=1 svc state
    while IFS=$'\t' read -r svc state; do
        [ -n "$svc" ] || continue
        [ "$first" = 1 ] || printf ','; first=0
        printf '{"service":%s,"state":%s}' "$(json_str "$svc")" "$(json_str "$state")"
    done <<<"$containers"
    printf ']}\n'
}
