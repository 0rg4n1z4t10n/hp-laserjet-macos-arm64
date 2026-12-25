#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# CI only: build Unicorn and hpv1-envcheck, run the check from a shell and
# then as a CUPS filter launched by cupsd (inside the CUPS sandbox), and
# print both reports.  Needs sudo.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
B=$ROOT/build/v1-emu
mkdir -p "$B"
UC_TAG=${UC_TAG:-2.1.4}
UC=${UC_PREFIX:-$B/unicorn}

if [ ! -f "$UC/lib/libunicorn.a" ]; then
    rm -rf "$B/uc-src" "$B/uc-build"
    git clone -q --depth 1 --branch "$UC_TAG" https://github.com/unicorn-engine/unicorn.git "$B/uc-src"
    cmake -S "$B/uc-src" -B "$B/uc-build" -DCMAKE_BUILD_TYPE=Release -DUNICORN_ARCH=x86 \
        -DUNICORN_BUILD_TESTS=OFF -DCMAKE_INSTALL_PREFIX="$UC" > "$B/uc-cmake.log"
    cmake --build "$B/uc-build" -j "$(sysctl -n hw.ncpu)" > "$B/uc-build.log"
    cmake --install "$B/uc-build" > /dev/null
fi
cc -O2 -Wall -I"$UC/include" -o "$B/hpv1-envcheck" v1/emu/envcheck.c "$UC/lib/libunicorn.a" -lpthread -lm
codesign -dvv "$B/hpv1-envcheck" 2>&1 | grep -E "Signature|flags" || true

echo "== from a shell"
"$B/hpv1-envcheck" 2>/dev/null | tee "$B/shell.txt"

echo "== from a shell, as root"
sudo "$B/hpv1-envcheck" 2>/dev/null | tee "$B/root.txt"

echo "== as a CUPS filter, run by cupsd"
FILTER=/usr/libexec/cups/filter/hpv1-envcheck
sudo install -o root -g wheel -m 755 "$B/hpv1-envcheck" "$FILTER"
port=9150
while lsof -nP -iTCP:$port -sTCP:LISTEN > /dev/null 2>&1; do port=$((port + 1)); done
cap=$B/cups.txt
: > "$cap"
python3 -I tests/listen.py $port "$cap" 120 &
lpid=$!
sleep 1
sudo lpadmin -p hpv1_envcheck -E -v socket://127.0.0.1:$port -P v1/emu/envcheck.ppd
sudo cupsenable hpv1_envcheck
lp -d hpv1_envcheck -t "hpv1 envcheck" tests/testpage.pdf
for i in $(seq 1 120); do
    [ -z "$(lpstat -o hpv1_envcheck 2>/dev/null)" ] && break
    sleep 1
done
sleep 2
kill $lpid 2>/dev/null || true
wait $lpid 2>/dev/null || true
cat "$cap"
if ! grep -q '^done' "$cap"; then
    echo "(the filter's report did not reach the printer)"
    lpstat -l -p hpv1_envcheck || true
    sudo grep -E "envcheck|\\[Job" /var/log/cups/error_log | tail -60 || true
    log show --last 10m --style compact --predicate 'eventMessage CONTAINS "envcheck" OR (process == "kernel" AND eventMessage CONTAINS "Sandbox")' 2>/dev/null | tail -40 || true
fi
sudo lpadmin -x hpv1_envcheck || true
