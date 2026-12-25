#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# CI only: install dist/hpv1-*.pkg as a user would (the installer downloads
# HP's drivers from Apple), check what it installed, print through real
# CUPS queues with HP's own printer files with Rosetta and with the
# emulator, then uninstall.  Needs sudo.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
B=$ROOT/build/v1-pkg-test
rm -rf "$B"; mkdir -p "$B"
PREFIX=/Library/Printers/hpv1
FAILS=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

PKG=$(ls dist/hpv1-*.pkg | head -1)
echo "== installing $PKG"
t0=$SECONDS
sudo installer -pkg "$PKG" -target / -verboseR 2>&1 | tail -5
echo "installer took $((SECONDS - t0)) s; what hpv1-setup said:"
sudo grep -a "hpv1" /var/log/install.log | grep -v "PackageKit: Extracting\|Touched bundle" | sed 's/^.*\(hpv1\)/\1/' | tail -15

[ -x "$PREFIX/libexec/hpv1-x86" ] && pass "emulator installed" || fail "no emulator"
[ -s "$PREFIX/etc/hp-files.txt" ] && pass "HP's files installed: $(wc -l < "$PREFIX/etc/hp-files.txt" | tr -d ' ')" || fail "hpv1-setup did not install HP's files"
ZJS=/Library/Printers/hp/laserjet/hplaserjetzjs.bundle/Contents/MacOS/rasterToHPZJS
P1100=/Library/Printers/hp/laserjet/p1100_1560_1600series/hpRaster.bundle/Contents/MacOS/rastertozjs
for f in "$ZJS" "$P1100" /usr/libexec/cups/backend/hpFaxbackend; do
    echo "$f: $(file -b "$f" | cut -c1-60); HP's: $(file -b "$f.intel" 2>/dev/null || file -b "$PREFIX/intel$f" 2>/dev/null | cut -c1-80)"
    lipo -archs "$f" 2>/dev/null | grep -qw arm64 && pass "hpv1-run in front of $(basename "$f")" || fail "$f is not wrapped"
done
echo "-- wrapped programs:"; find /Library/Printers/hp -name '*.intel' | wc -l
ls -l /usr/libexec/cups/backend/ | grep -i hp
"$PREFIX/bin/hpv1-engine"

# A filter on its own (usage message) both ways
for e in rosetta emulator; do
    out=$(HPV1_ENGINE=$e "$ZJS" 2>&1 < /dev/null | head -3)
    echo "rasterToHPZJS ($e): $out"
    echo "$out" | grep -q "Usage" && pass "rasterToHPZJS starts ($e)" || fail "rasterToHPZJS ($e)"
done

# Real queues from HP's installed printer files, the way a Mac prints
ppd_for() {     # NickName text -> HP's installed printer file
    local f
    for f in /Library/Printers/PPDs/Contents/Resources/*.gz; do
        case "$(basename "$f")" in hpjbig-*) continue ;; esac
        gzip -dc "$f" > "$B/cand.ppd" 2>/dev/null || continue      # (grep -q in a pipe would break gzip's pipe)
        if LC_ALL=C grep -a -q -F "$1" "$B/cand.ppd"; then echo "$f"; return; fi
    done
}
port=9400
queue() {   # queue NAME PPD ENGINE: print the test page, capture what the printer gets
    local name=$1 ppd=$2 eng=$3 q cap lpid i job
    echo "$eng" | sudo tee "$PREFIX/etc/engine" > /dev/null
    q=hpv1_${name}_$eng; cap=$B/$name-$eng.cap; : > "$cap"
    python3 -I tests/listen.py "$port" "$cap" 60 & lpid=$!
    sleep 1
    sudo lpadmin -p "$q" -E -v "socket://127.0.0.1:$port" -P "$ppd" || { fail "$q: lpadmin"; kill $lpid; return; }
    sudo cupsenable "$q"
    local t0=$SECONDS
    job=$(lp -d "$q" -o page-ranges=1 tests/testpage.pdf | sed -n 's/.*-\([0-9][0-9]*\) .*/\1/p')
    for i in $(seq 1 100); do
        [ -z "$(lpstat -o "$q" 2>/dev/null)" ] && break
        lpstat -p "$q" 2>/dev/null | grep -q disabled && break
        sleep 0.5
    done
    local left; left=$(lpstat -o "$q" 2>/dev/null | wc -l | tr -d ' ')
    [ "$left" != 0 ] && cancel -a "$q" 2>/dev/null
    sleep 2; kill $lpid 2>/dev/null; wait $lpid 2>/dev/null
    local note=""; [ "$left" != 0 ] && note=", job still waiting for the printer"
    echo "$name ($eng): $(wc -c < "$cap" | tr -d ' ') bytes in $((SECONDS - t0)) s$note"
    sudo grep -F "[Job $job]" /var/log/cups/error_log 2>/dev/null | grep -E "hpv1|ERROR|crash|signal|PID|thread 0x|lock holder" \
        | grep -v "hpv1-x86: [a-z_0-9]*(" | sed -E 's/^[A-Z] \[[^]]*\] \[Job [0-9]+\] //' | cut -c1-200 | head -30
    if [ "$eng" = emulator ]; then
        local tf
        for tf in $(sudo find /private/var/spool/cups/tmp /tmp -maxdepth 1 -name 'hpv1-x86-*.trace' 2>/dev/null); do
            echo "-- $(basename "$tf"): $(sudo cat "$tf" | wc -l | tr -d ' ') lines; each thread's last calls:"
            local th
            for th in $(sudo cat "$tf" | sed -n 's/^hpv1-x86 \[\([0-9a-f]*\)\]: .*/\1/p' | sort -u); do
                echo "   thread $th:"
                sudo cat "$tf" | grep "^hpv1-x86 \[$th\]: " | tail -8 | cut -c1-200
            done
            echo "   kevent changes handed back, most common:"
            sudo cat "$tf" | grep ":   change " | sed -E 's/data .*//; s/^hpv1-x86 \[[0-9a-f]*\]: +//' | sort | uniq -c | sort -rn | head -8
            echo "   the last timer changes:"; sudo cat "$tf" | grep -E ":   (change .*filter -7|timer [0-9])" | tail -6 | cut -c1-200
            echo "   the first timer changes:"; sudo cat "$tf" | grep -E ":   (change .*filter -7|timer [0-9])" | head -10 | cut -c1-200
            echo "   the last lines:"; sudo tail -30 "$tf" | cut -c1-200
            sudo rm -f "$tf"
        done
    fi
    sudo lpadmin -x "$q"
    port=$((port + 1))
}
sudo cupsctl --debug-logging || true
sudo touch "$PREFIX/etc/trace"      # the emulated filters write down their system calls
while IFS=$'\t' read -r name nick must; do
    ppd=$(ppd_for "$nick")
    [ -n "$ppd" ] || { fail "$name: no HP printer file"; continue; }
    echo "-- $name: $(basename "$ppd")"
    queue "$name" "$ppd" auto
    queue "$name" "$ppd" emulator
    a=$B/$name-auto.cap; e=$B/$name-emulator.cap
    # The job's own PJL lines name the queue, the job and the time, which differ between the two
    # queues; the rest (the page itself) must be the same byte for byte.
    LC_ALL=C sed '/^@PJL/d' "$a" > "$a.page"; LC_ALL=C sed '/^@PJL/d' "$e" > "$e.page"
    if [ "$(wc -c < "$a")" -gt 1000 ] && cmp -s "$a.page" "$e.page"; then
        pass "$name: same page with Rosetta and the emulator ($(wc -c < "$e" | tr -d ' ') bytes)"
        cmp -s "$a" "$e" || { echo "   PJL lines that differ:"; diff <(LC_ALL=C grep -a '^@PJL' "$a") <(LC_ALL=C grep -a '^@PJL' "$e") | head -6; }
    elif [ "$must" = must ]; then fail "$name: Rosetta $(wc -c < "$a") bytes, emulator $(wc -c < "$e") bytes"; cmp "$a" "$e" | head -2
    else echo "NOT YET: $name: Rosetta $(wc -c < "$a") bytes, emulator $(wc -c < "$e") bytes"; cmp "$a.page" "$e.page" 2>&1 | head -1; fi
done <<'KINDS'
P1102w	NickName: "HP LaserJet Professional P1100w	must
P1005	NickName: "HP LaserJet P1005,	must
CLJ2600	NickName: "HP Color LaserJet 2600	info
M1132	NickName: "HP LaserJet Professional M1130 MFP	info
M125	NickName: "HP LaserJet Pro MFP M125-M126	info
LJ1010	NickName: "hp LaserJet 1010	info
PostScript	hpPostProcessing	info
Inkjet4	Inkjet4.driver	info
Photosmart	Photosmart.driver	info
Designjet	Designjet1Raster	info
KINDS
echo auto | sudo tee "$PREFIX/etc/engine" > /dev/null
sudo rm -f "$PREFIX/etc/trace"

# Installing again (an upgrade) keeps everything wrapped once
sudo "$PREFIX/bin/hpv1-setup" --quiet 2>&1 | tail -3
n=$(find /Library/Printers/hp -name '*.intel.intel' | wc -l | tr -d ' ')
[ "$n" = 0 ] && lipo -archs "$ZJS" | grep -qw arm64 && file -b "$ZJS.intel" | grep -q x86_64 \
    && pass "setup run twice" || fail "setup run twice ($n double-wrapped)"

echo "== uninstalling"
sudo "$PREFIX/bin/hpv1-uninstall"
[ ! -e /Library/Printers/hp ] && [ ! -e "$PREFIX" ] && [ ! -e /usr/libexec/cups/backend/hpFaxbackend ] \
    && pass "uninstalled" || fail "files left after uninstall"
echo "failures: $FAILS"
exit $FAILS
