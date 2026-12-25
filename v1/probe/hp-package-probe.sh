#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# v1 feasibility probe: can HP's original Intel drivers from Apple's last
# "HP Printer Drivers" package (5.1.1, 2021) run on an Apple silicon Mac?
#
# Runs in CI on a throwaway Mac.  It
#   1. describes the machine: macOS version, CPU, SIP, and whether Rosetta
#      and the Intel system libraries are there;
#   2. downloads Apple's package, refuses it unless Apple signed it, and
#      lists every program, plug-in and library in it: CPU types, the
#      oldest macOS each was built for, what it links against, how many
#      outside functions it calls, and who signed it;
#   3. copies HP's files where the package would put them and checks which
#      places macOS still lets an installer write to;
#   4. prints through real CUPS queues made from HP's own printer files,
#      so HP's filters run the way macOS runs them: launched by cupsd,
#      inside the CUPS sandbox, translated by Rosetta.
#
# Nothing from HP's package is kept or uploaded; only text reports.
#
# Usage: v1/probe/hp-package-probe.sh [DMG]
# Env:   OUT=dir   where the reports go (default build/v1-probe)
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
OUT=${OUT:-$ROOT/build/v1-probe}
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)
WORK=$(mktemp -d /tmp/v1-probe.XXXXXX)
MNT=$WORK/mnt
trap 'hdiutil detach -quiet "$MNT" 2>/dev/null || true; rm -rf "$WORK"' EXIT
log() { echo; echo "== $*"; }

# ------------------------------------------------------------ the machine
log "machine"
sw_vers
echo "cpu: $(uname -m), $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
csrutil status 2>&1 | head -2
if arch -x86_64 /usr/bin/true 2>/dev/null; then
    echo "rosetta: runs Intel programs"
else
    echo "rosetta: NOT available ($(arch -x86_64 /usr/bin/true 2>&1 | head -1))"
fi
ls -d /Library/Apple/usr/libexec/oah 2>/dev/null && ls /Library/Apple/usr/libexec/oah | head
pgrep -l oahd || echo "oahd: not running"
echo "-- system library caches (an Intel one is what Rosetta loads programs against):"
for d in /System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld /System/Library/dyld \
         /System/Cryptexes/OS/System/Library/dyld; do
    [ -d "$d" ] && ls -l "$d" | grep -E 'dyld_shared_cache_[a-z0-9_]+$' | sed "s|^|   $d: |"
done
echo "-- the print dialog's plug-in host (it must run Intel code to load an Intel PDE):"
find /System/Library/PrivateFrameworks /System/Library/Frameworks -maxdepth 6 -iname '*PDE*' \
    \( -name '*.xpc' -o -name '*.app' -o -name '*.bundle' \) 2>/dev/null | while IFS= read -r b; do
    exe=$(find "$b/Contents/MacOS" -type f 2>/dev/null | head -1)
    echo "   $b: $( [ -n "$exe" ] && lipo -archs "$exe" 2>/dev/null)"
done
echo "-- CUPS:"
echo "libcups $(cups-config --version 2>/dev/null)"
echo "-- System Integrity Protection exceptions for CUPS (what an installer may write when SIP is on):"
grep -n -i cups /System/Library/Sandbox/rootless.conf 2>/dev/null | sed 's/^/   /' || echo "   (rootless.conf not readable)"
grep -E '^(Sandboxing|ServerBin|DataDir)' /etc/cups/cups-files.conf 2>/dev/null || true

# ------------------------------------------------------------ the package
URL=$(sed -n 's/^DMG_URL="\(.*\)"$/\1/p' scripts/hpjbig-get-firmware)
DMG=${1:-${HP_DMG:-}}
if [ -z "$DMG" ]; then
    DMG=$WORK/hp.dmg
    curl -fL --retry 3 -sS -o "$DMG" "$URL" || exit 1
fi
mkdir -p "$MNT"
hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$DMG" || exit 1
PKG=$(find "$MNT" -maxdepth 2 -name '*.pkg' | head -1)
if ! pkgutil --check-signature "$PKG" 2>&1 | grep -q "Status: signed Apple Software"; then
    echo "HP package is not signed by Apple; stopping"; exit 1
fi
X=$WORK/x
pkgutil --expand-full "$PKG" "$X" >/dev/null || exit 1
hdiutil detach -quiet "$MNT"
P=$(find "$X" -maxdepth 2 -type d -name Payload | head -1)

log "where the package installs files (top folders, file counts)"
(cd "$P" && find . -type f | awk -F/ '{ d=$2"/"$3; if (NF>4) d=d"/"$4; print d }' | sort | uniq -c | sort -rn | head -30)
echo "-- files outside /Library (macOS protects most of these now):"
(cd "$P" && find . -type f -not -path './Library/*' | sed 's|^\.||')
echo "-- the package's install checks (which Macs and macOS versions it accepts):"
for d in "$X"/Distribution "$X"/*/Distribution; do
    [ -f "$d" ] && grep -n -iE 'allowed-os|os-version|installation-check|volume-check|hostArchitectures|ProductVersion|compareVersions|arch|return false' "$d" | head -30 | sed 's/^/   /'
done
echo "-- package scripts:"
for s in "$X"/*/Scripts/*; do [ -f "$s" ] && { echo "   -- $(basename "$s"):"; head -60 "$s" | sed 's/^/      /'; }; done

log "every Mach-O file: type, CPUs, oldest macOS, signer, links"
# kind<TAB>archs<TAB>minos<TAB>undefined<TAB>signer<TAB>deps<TAB>path
: > "$OUT/macho.tsv"
find "$P" -type f -print0 | xargs -0 file 2>/dev/null | grep 'Mach-O' | sed 's/ (for architecture [^)]*)//' | cut -d: -f1 | sort -u | while IFS= read -r f; do
    archs=$(lipo -archs "$f" 2>/dev/null | tr ' ' ,)
    a=x86_64; case ",$archs," in *,x86_64,*) ;; *) a=${archs%%,*} ;; esac
    kind=$(otool -arch "$a" -hv "$f" 2>/dev/null | awk 'NR==4 {print $5}')
    minos=$(otool -arch "$a" -l "$f" 2>/dev/null | awk '
        /LC_VERSION_MIN_MACOSX/ { m=1 } /LC_BUILD_VERSION/ { b=1 }
        m && $1=="version" { print $2; exit } b && $1=="minos" { print $2; exit }')
    undef=$(nm -arch "$a" -u "$f" 2>/dev/null | wc -l | tr -d ' ')
    signer=$(codesign -dv --verbose=2 "$f" 2>&1 | sed -n 's/^Authority=//p' | head -1)
    [ -n "$signer" ] || signer=$(codesign -dv "$f" 2>&1 | grep -q 'not signed' && echo unsigned || echo adhoc)
    deps=$(otool -arch "$a" -L "$f" 2>/dev/null | tail -n +2 | awk '{print $1}' \
        | sed -E 's|.*/([^/]+)\.framework/.*|\1|; s|.*/||; s/\.dylib$//; s/\.[0-9.]*$//' | sort -u | tr '\n' ' ')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${kind:-?}" "$archs" "${minos:-?}" "$undef" "$signer" "$deps" "${f#"$P"}" >> "$OUT/macho.tsv"
done
echo "Mach-O files: $(wc -l < "$OUT/macho.tsv" | tr -d ' ')"
echo "-- by kind and CPUs:"; cut -f1,2 "$OUT/macho.tsv" | sort | uniq -c | sort -rn
echo "-- by oldest macOS:"; cut -f3 "$OUT/macho.tsv" | sort -V | uniq -c
echo "-- by signer:"; cut -f5 "$OUT/macho.tsv" | sort | uniq -c | sort -rn
echo "-- libraries linked, by how many files use them:"
cut -f6 "$OUT/macho.tsv" | tr ' ' '\n' | grep -v '^$' | sort | uniq -c | sort -rn | head -70
echo "-- programs that CUPS runs (filters and backends), one per line:"
echo "   kind  CPUs  macOS  outside-calls  signer  links  path"
grep -E '/(filter|backend|MacOS)/[^/]*(raster|command|filter|backend|usbink|Inkjet|Laserjet|Deskjet|Officejet|Photosmart|Designjet|hpcp1020|hpPostProcessing|octet)[^/]*$|/Resources/hpcp1020$|backend' "$OUT/macho.tsv" \
    | awk -F'\t' '{ printf "   %s  %s  %s  %s  %s  [%s]  %s\n", $1, $2, $3, $4, $5, $6, $7 }'
echo "-- print dialog plug-ins (PDEs), HP Utility and its plug-ins, scanner apps, kernel extensions:"
grep -E '\.plugin/|\.app/|\.task/|\.hptask/|\.kext/' "$OUT/macho.tsv" | grep -E 'PDE|Utility|Scanner|\.kext|ScanEvent|hpdot4d' \
    | awk -F'\t' '{ printf "   %s  %s  %s  %s  [%s]  %s\n", $1, $2, $3, $5, $6, $7 }' | head -60
# How self-contained each CUPS program is: an emulator without Rosetta
# would have to supply every library it links, so fewer and simpler is
# easier.  A "plain" program links only the C, C++, CUPS and zlib
# libraries; "cf" adds CoreFoundation; "objc" adds Foundation/AppKit or
# HP's own frameworks.
echo "-- CUPS programs by what an emulator would have to provide:"
grep -E '/(filter|backend)/|\.(driver|filter|bundle|plugin)/Contents/(MacOS|Resources)/' "$OUT/macho.tsv" | grep -vE 'PDE|\.app/' \
    | awk -F'\t' '$1 == "EXECUTE" {
        d=$6; c="plain"
        if (d ~ /CoreFoundation|CoreServices|ApplicationServices|IOKit|CoreGraphics|ImageIO|Quartz/) c="cf+system-frameworks"
        if (d ~ /Foundation |AppKit|Cocoa|objc/) c="objc"
        if (d ~ /HP|Crossbow|Matterhorn|Interlaken|ResourceManager|DC/) c="hp-frameworks"
        printf "   %-22s %s\n", c, $7 }' | sort

# ------------------------------------------------------------ install
log "copying HP's files where the package would put them"
sudo mkdir -p /Library/Printers/hp
sudo ditto "$P/Library/Printers/hp" /Library/Printers/hp && echo "/Library/Printers/hp: ok"
# As the installer would leave them: owned by root, writable only by root
# (cupsd refuses to run a filter anyone else could change).
sudo chown -R root:wheel /Library/Printers/hp && sudo chmod -R go-w /Library/Printers/hp
sudo mkdir -p /Library/Printers/PPDs/Contents/Resources
sudo ditto "$P/Library/Printers/PPDs/Contents/Resources" /Library/Printers/PPDs/Contents/Resources && echo "PPDs: ok"
[ -d "$P/Library/Image Capture" ] && sudo ditto "$P/Library/Image Capture" "/Library/Image Capture" && echo "Image Capture: ok"
# Outside /Library: does macOS still let a third-party installer write
# there?  (System Integrity Protection guards most of /usr.  CI runners
# have it off, so this only shows the copy works; rootless.conf above
# shows what a Mac with it on allows.)
(cd "$P" && find . -type f -not -path './Library/*' | sed 's|^\.||') | while IFS= read -r f; do
    if sudo mkdir -p "$(dirname "$f")" 2>/dev/null && sudo cp "$P$f" "$f" 2>"$WORK/cp.err"; then
        echo "$f: written"
    else
        echo "$f: REFUSED ($(head -1 "$WORK/cp.err"))"
    fi
done
for k in "$P"/Library/Extensions/*.kext; do
    [ -d "$k" ] || continue
    echo "$(basename "$k"): not loaded (an Intel kernel extension can't load on Apple silicon); CPUs: $(lipo -archs "$k"/Contents/MacOS/* 2>/dev/null || echo 'no code')"
    /usr/libexec/PlistBuddy -c 'Print :IOKitPersonalities' "$k/Contents/Info.plist" 2>/dev/null | head -30 | sed 's/^/   /'
done

# ------------------------------------------------------------ run outside CUPS
log "HP's programs started directly (Rosetta translates them)"
for f in /Library/Printers/hp/laserjet/p1100_1560_1600series/hpRaster.bundle/Contents/MacOS/rastertozjs \
         /Library/Printers/hp/laserjet/hplaserjetzjs.bundle/Contents/MacOS/rasterToHPZJS \
         "/Library/Printers/hp/Utilities/HP Utility.app/Contents/MacOS/HP Utility"; do
    # With no arguments a CUPS filter prints its usage and exits; that is
    # enough to show the program loads and runs.
    out=$(perl -e 'alarm 20; exec @ARGV' "$f" < /dev/null 2>&1 | head -3 | tr '\n' ' ')
    echo "$(basename "$f"): exit $?: $out"
done

# ------------------------------------------------------------ run inside CUPS
log "printing through CUPS with HP's own printer files"
sudo cupsctl --debug-logging || true
PPDDIR=/Library/Printers/PPDs/Contents/Resources
# One printer per kind of HP driver: a name, and a pattern that picks the
# first HP printer file containing it.
cat > "$WORK/queues.txt" <<'EOF2'
P1102w	NickName: "HP LaserJet Professional P1100w
P1005	NickName: "HP LaserJet P1005,
M1132	NickName: "HP LaserJet Professional M1130 MFP
CLJ2600	NickName: "HP Color LaserJet 2600
CP1025	NickName: "HP LaserJet CP1025,
M125	NickName: "HP LaserJet Pro MFP M125-M126
LJ1010	NickName: "hp LaserJet 1010
PostScript	hpPostProcessing
Deskjet	Deskjet.driver
Inkjet4	Inkjet4.driver
Photosmart	Photosmart.driver
Designjet	Designjet1Raster
Fax	rastertofax
EOF2
port=9100
while IFS=$'\t' read -r name nick; do
    ppd=$(for p in "$PPDDIR"/*; do
        { gzip -dc "$p" 2>/dev/null || cat "$p"; } | LC_ALL=C grep -a -q -F "$nick" && { echo "$p"; break; }
    done)
    if [ -z "$ppd" ]; then echo "-- $name: no HP printer file contains \"$nick\""; continue; fi
    q=hpv1_$name; cap=$OUT/$name.cap; : > "$cap"
    python3 -I tests/listen.py "$port" "$cap" 200 &
    lpid=$!
    sleep 1
    sudo lpadmin -p "$q" -E -v "socket://127.0.0.1:$port" -P "$ppd" 2> "$WORK/lpadmin.err" \
        || { echo "-- $name: lpadmin failed: $(head -2 "$WORK/lpadmin.err")"; kill $lpid; continue; }
    sudo cupsenable "$q"
    t0=$(date +%s)
    lp -d "$q" -t "v1 probe" tests/testpage.pdf > /dev/null
    for i in $(seq 1 360); do
        [ -z "$(lpstat -o "$q" 2>/dev/null)" ] && break
        sleep 0.5
    done
    left=$(lpstat -o "$q" 2>/dev/null | wc -l | tr -d ' ')
    [ "$left" = 0 ] || cancel -a "$q" 2>/dev/null
    sleep 2
    kill $lpid 2>/dev/null; wait $lpid 2>/dev/null
    size=$(wc -c < "$cap" | tr -d ' ')
    lang=$(LC_ALL=C grep -a -o -m1 -E 'JZJZ|,XQX|ENTER LANGUAGE ?= ?[A-Z0-9]+|%!PS|PCLm|\x1bE|\x1b%-12345X' "$cap" | head -1 | tr -cd '[:print:]')
    sum=$(shasum -a 256 "$cap" | cut -c1-16)
    echo "-- $name ($(basename "$ppd")): $size bytes (sha256 $sum) to the printer in $(( $(date +%s) - t0 )) s${left:+, $left job(s) left and cancelled}; starts like: ${lang:-?}"
    flt=$(sed -n 's/^\*cupsFilter2\{0,1\}: *"\([^"]*\)".*/\1/p' <({ gzip -dc "$ppd" 2>/dev/null || cat "$ppd"; }) | tr '\n' ';')
    echo "   filters: $flt"
    lpstat -l -p "$q" 2>/dev/null | sed -n '1,4p' | sed 's/^/   /'
    sudo lpadmin -x "$q"
    port=$((port + 1))
done < "$WORK/queues.txt"
echo "-- filter messages and errors from cupsd (HP programs, sandbox, Rosetta):"
sudo log show --last 60m --style compact --predicate 'process == "cupsd" OR senderImagePath CONTAINS "/Library/Printers/hp"' 2>/dev/null \
    | grep -iE 'hpv1_|/Library/Printers/hp' | grep -iE 'error|crash|deny|rosetta|exited|stopped|signal|STATE:|Started' | head -150
sudo grep -E 'hpv1_' /var/log/cups/error_log 2>/dev/null \
    | grep -iE 'ERROR|crash|sandbox|deny|rosetta|oah|exited|stopped|signal|STATE:|Started filter|Started backend' \
    | sed -E 's/^[A-Z] \[[^]]*\] //' | head -250
echo "-- sandbox denials for CUPS programs in the last 30 minutes:"
sudo log show --last 30m --style compact --predicate 'sender == "Sandbox" OR eventMessage CONTAINS[c] "deny("' 2>/dev/null \
    | grep -iE 'cups|rastert|command|filter|hp|Inkjet|Laserjet|pdftopdf|oah' | head -80
echo "-- Rosetta messages in the last 30 minutes:"
sudo log show --last 30m --style compact --predicate 'process == "oahd" OR subsystem CONTAINS "rosetta" OR subsystem CONTAINS "oah"' 2>/dev/null | head -40
