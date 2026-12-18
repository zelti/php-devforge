#!/usr/bin/env bash
# Per-domain Cloudflare logins for `forge tunnel`, against a fake cloudflared.
#
# A login cert is good for one zone, and `cloudflared tunnel route dns` given a
# hostname outside it appends the cert's zone instead of failing -- the bug
# this guards: app.other.com became app.other.com.yourdomain.com while forge
# said OK. The fake below does the same thing, so these checks fail the way
# the real one did.
set -euo pipefail

FORGE="$(cd "$(dirname "$0")/../.." && pwd)/bin/forge"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
fails=0

# The functions under test, cut out of bin/forge so nothing else runs.
cat > "$WORK/lib.sh" <<'EOF'
TUNNEL_NAME=php-devforge
info() { echo "[OK] $*"; }; warn() { echo "[WARN] $*"; }; err() { echo "[ERR] $*" >&2; }
tunnel_uuid() { echo 5a3654a7; }
fake_cert() {
    printf -- '-----BEGIN ARGO TUNNEL TOKEN-----\n%s\n-----END ARGO TUNNEL TOKEN-----\n' \
        "$(printf '{"zoneID":"%s","accountID":"a","apiToken":"t"}' "$1" | base64 | tr -d '\n')"
}
zone_name() { case "$1" in id-one) echo one.test ;; id-two) echo two.test ;; esac; }
# `login` writes a cert for $NEXT_LOGIN; `route dns` names the record the way
# cloudflared does: under the zone of whichever cert it was handed.
tunnel_cf() {
    local cert="$CLOUDFLARED_HOME/cert.pem"
    shift
    if [ "$1" = --origincert ]; then cert="$CLOUDFLARED_HOME/${2##*/}"; shift 2; fi
    if [ "$1" = login ]; then fake_cert "$NEXT_LOGIN" > "$CLOUDFLARED_HOME/cert.pem"; return; fi
    local z h="$4"; z="$(zone_name "$(cert_zone_id "$cert")")"
    case "$h" in *."$z") ;; *) h="$h.$z" ;; esac
    echo "INF Added CNAME $h which will route to this tunnel tunnelID=5a3654a7"
}
EOF
sed -n '/^cert_zone_id()/,/^tunnel_dns_by_hand() {/p' "$FORGE" | sed '$d' >> "$WORK/lib.sh"
sed -n '/^tunnel_dns_by_hand() {/,/^}/p' "$FORGE" >> "$WORK/lib.sh"
sed -n '/^tunnel_pick_host() {/,/^}/p' "$FORGE" >> "$WORK/lib.sh"

# run <home> <expect-exit> <grep-for> <command...>
run() {
    local home="$1" want="$2" pat="$3" out code=0; shift 3
    out="$(CLOUDFLARED_HOME="$home" bash -c 'set -euo pipefail; source "$0"; "$@"' "$WORK/lib.sh" "$@" 2>&1)" || code=$?
    if [ "$code" = "$want" ] && grep -q -- "$pat" <<<"$out"; then
        echo "ok    $*"
    else
        echo "FAIL  $*  (exit $code, wanted $want, looking for: $pat)"; echo "$out" | sed 's/^/      /'
        fails=$((fails + 1))
    fi
}
has() { if [ -e "$1" ]; then echo "ok    $1 exists"; else echo "FAIL  missing $1"; fails=$((fails + 1)); fi; }

# A login from before per-domain ones: domain unknown, so route dns is tried
# and its answer checked.
H="$WORK/legacy"; mkdir -p "$H"
source "$WORK/lib.sh"; fake_cert id-one > "$H/cert.pem"
run "$H" 0 "DNS: a.one.test"           tunnel_route_dns a.one.test
run "$H" 1 "created b.two.test.one.test, not b.two.test" tunnel_route_dns b.two.test
run "$H" 1 "CNAME  b.two.test  ->  5a3654a7.cfargotunnel.com" tunnel_route_dns b.two.test

# Naming the old login, then adding a second domain.
NEXT_LOGIN=id-one run "$H" 0 "same domain as your earlier login" tunnel_login one.test
has "$H/cert-one.test.pem"
NEXT_LOGIN=id-one run "$H" 1 "That login was for one.test, not two.test" tunnel_login two.test
[ ! -e "$H/cert-two.test.pem" ] && echo "ok    wrong pick saved nothing" || { echo "FAIL  wrong pick was saved"; fails=$((fails + 1)); }
NEXT_LOGIN=id-two run "$H" 0 "Logged in for two.test" tunnel_login two.test
[ "$(CLOUDFLARED_HOME="$H" bash -c 'source "$0"; cert_zone_id "$CLOUDFLARED_HOME/cert.pem"' "$WORK/lib.sh")" = id-one ] \
    && echo "ok    cert.pem kept as the first login" || { echo "FAIL  cert.pem changed"; fails=$((fails + 1)); }

run "$H" 0 "DNS: b.two.test"           tunnel_route_dns b.two.test
run "$H" 0 "DNS: a.one.test"           tunnel_route_dns a.one.test
run "$H" 0 "DNS: deep.sub.two.test"    tunnel_route_dns deep.sub.two.test
# Every login has a name now, so a host outside them never reaches route dns.
run "$H" 1 "Not creating the DNS record for x.three.test" tunnel_route_dns x.three.test

# A first login made with a domain becomes cert.pem too.
H="$WORK/fresh"; mkdir -p "$H"
NEXT_LOGIN=id-two run "$H" 0 "Logged in for two.test" tunnel_login two.test
has "$H/cert.pem"
run "$H" 1 "not under any domain you logged in to (two.test)" tunnel_route_dns a.one.test

# The hostname `add` uses when none is typed. A bare `add` once moved
# drhidraulica.yostin.cl to drhidraulica.ardolie.cl because ardolie.cl came
# first in the list.
# pick <sites-file-content> <expect-exit> <expect-stdout> <grep-stderr> <name> <old> <typed>
pick() {
    local sites="$1" want="$2" want_out="$3" pat="$4" out errf code=0; shift 4
    printf '%b' "$sites" > "$WORK/sites"; errf="$WORK/pick.err"
    out="$(TUNNEL_SITES="$WORK/sites" bash -c 'source "$0"; tunnel_pick_host "$@"' "$WORK/lib.sh" "$@" 2>"$errf")" || code=$?
    if [ "$code" = "$want" ] && [ "$out" = "$want_out" ] && { [ -z "$pat" ] || grep -q -- "$pat" "$errf"; }; then
        echo "ok    pick $*"
    else
        echo "FAIL  pick $*  (exit $code/$want, got '$out' wanted '$want_out', stderr wanted: $pat)"
        sed 's/^/      /' "$errf"; fails=$((fails + 1))
    fi
}
TWO='bakerone\tbakerone.ardolie.cl\ndrhidraulica\tdrhidraulica.yostin.cl\n'
ONE='a\ta.tunnel.one.test\nb\tb.tunnel.one.test\n'
pick "$TWO" 0 drhidraulica.yostin.cl "keeping it"          drhidraulica drhidraulica.yostin.cl ""
pick "$TWO" 1 ""                     "more than one domain"  newsite "" ""
pick "$TWO" 1 ""                     "newsite.yostin.cl"     newsite "" ""
pick "$ONE" 0 c.tunnel.one.test      ""                      c "" ""
pick ""     1 ""                     "none to copy"          c "" ""
pick "$TWO" 0 drhidraulica.ardolie.cl "stops answering"      drhidraulica drhidraulica.yostin.cl drhidraulica.ardolie.cl
pick "$TWO" 0 x.yostin.cl            ""                      x "" x.yostin.cl

[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
