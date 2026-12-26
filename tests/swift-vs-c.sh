#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The Swift hpjbig-wifi and hpjbig-firmwared must do exactly what the C
# ones in src/ do.  Needs macOS and both builds:
#   make all && swift build -c release
# SWIFT_BIN picks the folder with the Swift programs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
B=$ROOT/build
S=${SWIFT_BIN:-$(swift build -c release --show-bin-path)}
OUT=$B/swift-vs-c
rm -rf "$OUT"; mkdir -p "$OUT"
PY="python3 -I"
FAILS=0; PASSES=0
pass() { PASSES=$((PASSES + 1)); }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

for t in hpjbig-wifi hpjbig-firmwared; do
    [ -x "$S/$t" ] || { echo "missing $S/$t"; exit 1; }
done

# ------------------------------------------------------------ hpjbig-wifi
if WIFI_BIN=$S/hpjbig-wifi PORT=18181 ./tests/wifi-test.sh > "$OUT/wifi.txt" 2>&1; then
    pass
else
    fail "Wi-Fi tests against the Swift hpjbig-wifi"; cat "$OUT/wifi.txt"
fi
"$B/hpjbig-wifi" list > "$OUT/c.list" 2>&1; c=$?
"$S/hpjbig-wifi" list > "$OUT/s.list" 2>&1; s=$?
{ [ "$c" = "$s" ] && cmp -s "$OUT/c.list" "$OUT/s.list"; } && pass || fail "hpjbig-wifi list: C $c, Swift $s"
"$B/hpjbig-wifi" frob > /dev/null 2>&1; c=$?
"$S/hpjbig-wifi" frob > /dev/null 2>&1; s=$?
[ "$c" = "$s" ] && pass || fail "hpjbig-wifi usage exit: C $c, Swift $s"

# ------------------------------------------------------------ hpjbig-firmwared
"$B/hpjbig-firmwared" --scan 2>&1 | sed 's/^[0-9-]* [0-9:]* //' > "$OUT/c.fw"
"$S/hpjbig-firmwared" --scan 2>&1 | sed 's/^[0-9-]* [0-9:]* //' > "$OUT/s.fw"
cmp -s "$OUT/c.fw" "$OUT/s.fw" && pass || { fail "hpjbig-firmwared --scan"; cat "$OUT/c.fw" "$OUT/s.fw"; }
"$S/hpjbig-firmwared" --bogus > /dev/null 2>&1; [ $? = 2 ] && pass || fail "hpjbig-firmwared usage exit"

echo "== $PASSES passed, $FAILS failed"
[ "$FAILS" = 0 ]
