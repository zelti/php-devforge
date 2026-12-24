#!/usr/bin/env bash
# Per-domain Cloudflare logins for `forge tunnel`, against a fake cloudflared.
#
# A login cert is good for one zone, and `cloudflared tunnel route dns` given a
# hostname outside it appends the cert's zone instead of failing -- the bug
# this guards: app.other.com became app.other.com.yourdomain.com while forge
# said OK. The fake below does the same thing, so these checks fail the way
# the real one did.
set -euo pipefail

LIB="$(cd "$(dirname "$0")/../.." && pwd)/lib/forge"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
fails=0

# The functions under test, cut out of lib/forge/tunnel.sh so nothing else runs;
# the DNS and password modules hold only definitions, so they come whole.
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
sed -n '/^cert_field()/,/^tunnel_dns_by_hand() {/p' "$LIB/tunnel.sh" | sed '$d' >> "$WORK/lib.sh"
sed -n '/^tunnel_dns_by_hand() {/,/^}/p' "$LIB/tunnel.sh" >> "$WORK/lib.sh"
sed -n '/^tunnel_pick_host() {/,/^}/p' "$LIB/tunnel.sh" >> "$WORK/lib.sh"
cat "$LIB/tunnel_dns.sh" "$LIB/tunnel_auth.sh" >> "$WORK/lib.sh"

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

# `forge tunnel dns`, against a fake Cloudflare API. one.test holds a record
# in use, an orphan, another tunnel's record and an A record; two.test's
# token is refused. The fake checks the token arrives as a header on stdin.
cat >> "$WORK/lib.sh" <<'EOF'
json_str() { printf '"%s"' "$1"; }
need_login() { :; }
curl() {
    local hdr url; hdr="$(cat)"; url="${*: -1}"
    case "$hdr" in "Authorization: Bearer tok-one") ;; *)
        echo '{"success":false,"errors":[{"code":10000,"message":"Authentication error"}]}'; return 0 ;; esac
    case "$*" in *"-X DELETE"*)
        echo "${url##*/}" >> "$DELETED"; echo '{"success":true,"result":{"id":"x"}}'; return 0 ;; esac
    case "$url" in
        *name=a.one.test) echo '{"result":[{"id":"r1","name":"a.one.test","type":"CNAME","content":"5a3654a7.cfargotunnel.com"}],"success":true}'; return 0 ;;
        *name=gone.one.test) echo '{"result":[{"id":"r2","name":"gone.one.test","type":"CNAME","content":"5a3654a7.cfargotunnel.com"}],"success":true}'; return 0 ;;
        *name=old.one.test) echo '{"result":[{"id":"r3","name":"old.one.test","type":"CNAME","content":"99999999.cfargotunnel.com"}],"success":true}'; return 0 ;;
        *name=*) echo '{"result":[],"success":true}'; return 0 ;;
        *page=1) ;;
        *) echo '{"success":true,"result":[]}'; return 0 ;;
    esac
    printf '%s' '{"result":[{"id":"r1","name":"a.one.test","type":"CNAME","content":"5a3654a7.cfargotunnel.com","meta":{}},'
    printf '%s' '{"id":"r2","name":"gone.one.test","type":"CNAME","content":"5a3654a7.cfargotunnel.com","comment":null},'
    printf '%s' '{"id":"r3","name":"old.one.test","type":"CNAME","content":"99999999.cfargotunnel.com"},'
    printf '%s' '{"id":"r4","name":"www.one.test","type":"CNAME","content":"one.test"}],'
    echo '"success":true,"errors":[],"result_info":{"page":1,"count":4}}'
}
EOF
D="$WORK/dns"; mkdir -p "$D/.cf"
fake_tok() { printf -- '-----BEGIN ARGO TUNNEL TOKEN-----\n%s\n-----END ARGO TUNNEL TOKEN-----\n' \
    "$(printf '{"zoneID":"%s","accountID":"a","apiToken":"%s"}' "$1" "$2" | base64 | tr -d '\n')"; }
fake_tok id-one tok-one > "$D/.cf/cert-one.test.pem"
fake_tok id-two tok-bad > "$D/.cf/cert-two.test.pem"
cp "$D/.cf/cert-one.test.pem" "$D/.cf/cert.pem"
printf 'a\ta.one.test\n' > "$D/sites"
printf 'tunnel: x\ncredentials-file: /home/nonroot/.cloudflared/5a3654a7.json\n' > "$D/config.yml"
dns_out="$(CLOUDFLARED_HOME="$D/.cf" TUNNEL_SITES="$D/sites" TUNNEL_CONFIG="$D/config.yml" \
    bash -c 'source "$0"; tunnel_dns "$@"' "$WORK/lib.sh" 2>&1)"
dns_json="$(CLOUDFLARED_HOME="$D/.cf" TUNNEL_SITES="$D/sites" TUNNEL_CONFIG="$D/config.yml" \
    bash -c 'source "$0"; tunnel_dns --json' "$WORK/lib.sh" 2>&1)"
check() { if grep -qE -- "$2" <<<"$1"; then echo "ok    dns: $3"; else echo "FAIL  dns: $3"; sed 's/^/      /' <<<"$1"; fails=$((fails + 1)); fi; }
check "$dns_out" 'a\.one\.test +in use +-> a'           "mapped record is in use"
check "$dns_out" 'gone\.one\.test +orphan'               "unmapped record is an orphan"
check "$dns_out" 'old\.one\.test +other tunnel'          "another tunnel's record is told apart"
if grep -q 'www.one.test' <<<"$dns_out"; then echo "FAIL  dns: non-tunnel CNAME listed"; fails=$((fails + 1)); else echo "ok    dns: non-tunnel CNAME left out"; fi
check "$dns_out" 'could not list it: Authentication error' "a refused token is reported per zone"
check "$dns_out" '1 orphan'                                 "orphans are counted"
check "$dns_json" '"host":"gone.one.test","state":"orphan","site":null' "json orphan"
check "$dns_json" '"errors":\[\{"zone":"two.test","message":"Authentication error"\}\],"orphans":1\}' "json errors and count"
if grep -q 'tok-one' <<<"$dns_out$dns_json"; then echo "FAIL  dns: token leaked into output"; fails=$((fails + 1)); else echo "ok    dns: token stays out of the output"; fi

# Deleting a record: only this tunnel's, and a failure says what to do by hand.
export DELETED="$WORK/deleted"; : > "$DELETED"
del() { CLOUDFLARED_HOME="$D/.cf" TUNNEL_SITES="$D/sites" TUNNEL_CONFIG="$D/config.yml" \
    bash -c 'source "$0"; tunnel_dns_delete "$@"' "$WORK/lib.sh" "$@" 2>&1; }
out="$(del a.one.test)";   check "$out" 'Deleted the DNS record for a\.one\.test' "deletes this tunnel's record"
grep -qx r1 "$DELETED" && echo "ok    dns: DELETE went to r1" || { echo "FAIL  dns: no DELETE for r1"; fails=$((fails + 1)); }
out="$(del old.one.test)"; check "$out" 'points at 99999999\.cfargotunnel\.com, not this tunnel; left alone' "another tunnel's record is left alone"
grep -qx r3 "$DELETED" && { echo "FAIL  dns: deleted another tunnel's record"; fails=$((fails + 1)); } || echo "ok    dns: no DELETE for r3"
out="$(del none.one.test)"; check "$out" 'none\.one\.test has no DNS record' "no record, nothing to do"
out="$(del x.two.test)";   check "$out" 'Could not look up x\.two\.test.*Authentication error' "refused token is reported"
check "$out" 'dash\.cloudflare\.com/a/two\.test/dns/records' "and the dashboard link is given"
check "$out" 'CNAME  x\.two\.test  ->  5a3654a7\.cfargotunnel\.com' "with the record to delete"
out="$(del x.three.test)"; check "$out" 'not under any domain you logged in to' "a host outside the logins is not tried"
if grep -q 'tok-one' <<<"$out$(cat "$DELETED")"; then echo "FAIL  dns: token leaked"; fails=$((fails + 1)); fi

# prune: only orphans, only after a yes, never from an empty mapping.
prune() { CLOUDFLARED_HOME="$D/.cf" TUNNEL_SITES="$D/sites" TUNNEL_CONFIG="$D/config.yml" \
    bash -c 'source "$0"; tunnel_dns_prune "$@"' "$WORK/lib.sh" "$@" 2>&1 </dev/null; }
: > "$DELETED"
out="$(prune --dry-run)"; check "$out" '^  gone\.one\.test$' "dry run lists the orphan"
[ ! -s "$DELETED" ] && echo "ok    prune: dry run deletes nothing" || { echo "FAIL  prune: dry run deleted"; fails=$((fails + 1)); }
if grep -qE 'a\.one\.test|old\.one\.test' <<<"$out"; then echo "FAIL  prune: lists more than orphans"; fails=$((fails + 1)); else echo "ok    prune: in-use and other-tunnel records are not candidates"; fi
out="$(prune || true)"; check "$out" 'Not deleting without a confirmation' "no terminal, no --yes: refuses"
[ ! -s "$DELETED" ] && echo "ok    prune: refusal deletes nothing" || { echo "FAIL  prune: deleted without confirmation"; fails=$((fails + 1)); }
out="$(prune --yes)"; check "$out" 'Deleted the DNS record for gone\.one\.test' "--yes deletes the orphan"
[ "$(cat "$DELETED")" = r2 ] && echo "ok    prune: only r2 deleted" || { echo "FAIL  prune: deleted $(tr '\n' ' ' < "$DELETED")"; fails=$((fails + 1)); }
check "$out" 'two\.test: could not list it' "a zone it cannot list is reported"
: > "$DELETED"; mv "$D/sites" "$D/sites.bak"; : > "$D/sites"
out="$(prune --yes || true)"; check "$out" 'Not pruning from an empty mapping' "empty mapping: refuses"
[ ! -s "$DELETED" ] && echo "ok    prune: empty mapping deletes nothing" || { echo "FAIL  prune: deleted with empty mapping"; fails=$((fails + 1)); }
mv "$D/sites.bak" "$D/sites"

[ "$fails" = 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
