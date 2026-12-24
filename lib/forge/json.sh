# shellcheck shell=bash
# Writing JSON by hand: the helpers every --json output is built from.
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

# A JSON string field, the first one in the text given. For reading answers
# (Cloudflare's), not for writing. Empty, not a failure, when it is absent.
json_field() { { grep -oE "\"$1\" *: *\"[^\"]*\"" <<<"$2" || true; } | head -1 | sed -E 's/.*"([^"]*)"$/\1/'; }
