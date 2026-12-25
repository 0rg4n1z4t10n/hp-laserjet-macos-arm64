#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Tests hpjbig-wifi against tests/fake-ledm.py over TCP (no printer needed):
# status, scan (with a 202 and chunked replies), and join, checking the
# exact profile XML the printer receives.  Runs on Linux and macOS.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
B=$ROOT/build
OUT=$B/wifi-test
rm -rf "$OUT"; mkdir -p "$OUT"
PORT=${PORT:-18080}
FAILS=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

WIFI_BIN=${WIFI_BIN:-$B/hpjbig-wifi}
[ -x "$WIFI_BIN" ] || make "$B/hpjbig-wifi" >/dev/null
python3 -I tests/fake-ledm.py "$PORT" "$OUT/puts.log" &
srv=$!
trap 'kill $srv 2>/dev/null' EXIT
for i in $(seq 1 50); do
    (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && break
    sleep 0.1
done
W="$WIFI_BIN --host 127.0.0.1:$PORT"

$W status > "$OUT/status1.txt" 2>&1
if grep -q 'Wi-Fi adapter: Wifi0 (radio off)' "$OUT/status1.txt" && grep -q 'Network: *(none)' "$OUT/status1.txt"; then
    pass "status before joining"
else
    fail "status before joining"; cat "$OUT/status1.txt"
fi

$W scan > "$OUT/scan.txt" 2>&1
if [ "$(sed -n 2p "$OUT/scan.txt" | awk '{print $1, $2}')" = "Home Network" ] \
    && grep -q '^Cafe Free WiFi  *1  *none' "$OUT/scan.txt" \
    && grep -q 'PUT /IoMgmt/Adapters/Wifi0$' "$OUT/puts.log"; then
    pass "scan (radio turned on, 202 retried, SSIDs decoded, strongest first)"
else
    fail "scan"; cat "$OUT/scan.txt"
fi

echo 'correct horse battery' | $W --password-stdin --wait 20 join "Home Network" > "$OUT/join.txt" 2>&1
# The PUT the printer received: SSID and passphrase in hex, WPA, infrastructure.
ssid_hex=$(printf 'Home Network' | od -An -tx1 | tr -d ' \n')
pw_hex=$(printf 'correct horse battery' | od -An -tx1 | tr -d ' \n')
prof=$(sed -n '/^PUT \/IoMgmt\/Adapters\/Wifi0\/Profiles\/Active$/{n;p;}' "$OUT/puts.log")
if grep -q "Joined.  IP address: 192.168.1.57" "$OUT/join.txt" \
    && grep -q "<wifi:SSID>$ssid_hex</wifi:SSID>" <<<"$prof" \
    && grep -q "<wifi:PassPhrase>$pw_hex</wifi:PassPhrase>" <<<"$prof" \
    && grep -q "<wifi:EncryptionType>WPA2</wifi:EncryptionType><wifi:AuthenticationMode>WPA2</wifi:AuthenticationMode>" <<<"$prof" \
    && grep -q "<wifi:EncryptionType>wpa</wifi:EncryptionType><wifi:AuthenticationMode>wpa</wifi:AuthenticationMode>" <<<"$prof" \
    && ! grep -q "refused" "$OUT/join.txt" \
    && grep -q "<wifi:CommunicationMode>infrastructure</wifi:CommunicationMode>" <<<"$prof" \
    && python3 -I -c 'import sys,xml.dom.minidom as m; [m.parseString(l) for l in sys.stdin.read().splitlines() if l]' <<<"$prof"; then
    pass "join (scan's WPA2 refused, then wpa taken; XML well formed, SSID and password hex-encoded, address reported)"
else
    fail "join"; cat "$OUT/join.txt"; echo "$prof"
fi
if grep -q 'correct horse' "$OUT/join.txt"; then fail "password shown in output"; else pass "password not echoed"; fi

echo 'short' | $W --password-stdin join "Home Network" > "$OUT/short.txt" 2>&1 \
    && fail "short WPA password accepted" || { grep -q '8 to 63' "$OUT/short.txt" && pass "short WPA password refused"; }

$W join "No Such Network" > "$OUT/missing.txt" 2>&1 \
    && fail "unknown network accepted" || { grep -q 'cannot see a network called' "$OUT/missing.txt" && pass "unknown network refused"; }

echo 'reject me please' | $W --password-stdin --wait 0 join "Home Network" > "$OUT/refused.txt" 2>&1 \
    && fail "refused settings reported as accepted" \
    || { grep -q 'refused the network settings for "Home Network"' "$OUT/refused.txt" \
         && grep -q 'security WPA2: HTTP 400 (400 Bad Request Unsupported EncryptionType WPA2)' "$OUT/refused.txt" \
         && grep -q 'security wpa: HTTP 400 (Invalid passphrase)' "$OUT/refused.txt" \
         && ! grep -q 'reject me' "$OUT/refused.txt" \
         && pass "refusal shows what the printer objected to" || { fail "refusal message"; cat "$OUT/refused.txt"; }; }

pw_hex=$(printf 'correct horse battery' | od -An -tx1 | tr -d ' \n')
saved_hex=$(printf 'saved secret' | od -An -tx1 | tr -d ' \n')
echo 'correct horse battery' | $W -vv --password-stdin --wait 0 join "Home Network" > "$OUT/verbose.txt" 2>&1
if grep -q 'trying security wpa/wpa' "$OUT/verbose.txt" && grep -q '<wifi:PassPhrase>(hidden)</wifi:PassPhrase>' "$OUT/verbose.txt" \
    && ! grep -qi "$pw_hex" "$OUT/verbose.txt" && ! grep -qi "$saved_hex" "$OUT/verbose.txt" \
    && ! grep -q 'correct horse' "$OUT/verbose.txt"; then
    pass "verbose log hides passwords (sent and saved)"
else
    fail "verbose log"; cat "$OUT/verbose.txt"
fi

# A wrong password: the printer saves it, then reports VSA603 instead of
# connecting.  join stops once the printer says so twice, before --wait.
start=$(date +%s)
echo 'wrong password!' | $W --password-stdin --wait 60 join "Home Network" > "$OUT/wrong.txt" 2>&1
rc=$?; took=$(( $(date +%s) - start ))
if [ $rc = 2 ] && [ $took -lt 55 ] && grep -q 'Waiting up to 60 seconds' "$OUT/wrong.txt" \
    && grep -q 'could not connect to "Home Network"' "$OUT/wrong.txt" \
    && grep -q "Printer says:  The router wants a WPA password, and the one saved in the printer doesn't match it. (VSA603, critical)" "$OUT/wrong.txt"; then
    pass "join with a wrong password stops early and shows the printer's reason (${took}s)"
else
    fail "join with a wrong password (rc $rc, ${took}s)"; cat "$OUT/wrong.txt"
fi
$W status > "$OUT/status-saved.txt" 2>&1
grep -q 'Network: *Home Network (saved, not connected)' "$OUT/status-saved.txt" \
    && grep -q 'Security: *wpa' "$OUT/status-saved.txt" \
    && grep -q 'Printer says: .*(VSA603, critical)' "$OUT/status-saved.txt" \
    && pass "status: a saved network with no address is not connected, with the printer's reason" \
    || { fail "status saved, not connected"; cat "$OUT/status-saved.txt"; }

$W --security none --wait 0 join "Cafe Free WiFi" > "$OUT/open.txt" 2>&1
prof=$(sed -n '/^PUT \/IoMgmt\/Adapters\/Wifi0\/Profiles\/Active$/{n;p;}' "$OUT/puts.log" | tail -1)
if grep -q "<wifi:EncryptionType>none</wifi:EncryptionType><wifi:AuthenticationMode>open</wifi:AuthenticationMode></io:WifiProfile>" <<<"$prof"; then
    pass "join an open network (no key sent)"
else
    fail "join an open network"; cat "$OUT/open.txt"; echo "$prof"
fi

$W status > "$OUT/status2.txt" 2>&1
grep -q 'IP address: *192.168.1.57 (DHCPv4)' "$OUT/status2.txt" && grep -q 'Host name: *NPI1A2B3C' "$OUT/status2.txt" && grep -q 'Network: *Cafe Free WiFi (connected)' "$OUT/status2.txt" \
    && pass "status after joining" || { fail "status after joining"; cat "$OUT/status2.txt"; }

# Printers report the live address in different places; status finds it in
# each, and an empty or 0.0.0.0 entry never hides it.
for layout in profile dyn first-empty; do
    curl -s -X PUT --data-binary "$layout" "http://127.0.0.1:$PORT/Test/Layout" > /dev/null
    $W status > "$OUT/status-$layout.txt" 2>&1
    grep -q 'Network: *Cafe Free WiFi (connected)' "$OUT/status-$layout.txt" \
        && grep -q 'IP address: *192.168.1.57' "$OUT/status-$layout.txt" \
        && ! grep -q 'Printer says' "$OUT/status-$layout.txt" \
        && pass "status finds the address ($layout)" \
        || { fail "status finds the address ($layout)"; cat "$OUT/status-$layout.txt"; }
done
curl -s -X PUT --data-binary protocols "http://127.0.0.1:$PORT/Test/Layout" > /dev/null

[ $FAILS = 0 ] && echo "all wifi tests passed" || echo "$FAILS wifi test(s) failed"
exit $FAILS
