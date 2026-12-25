#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Inventory of Apple's last "HP Printer Drivers" package (5.1.1, 2021), run in
# CI on a Mac.  It prints what the package installs for the LaserJet
# P1102/P1005 family and which CPU architectures its programs were built
# for, then tests firmware extraction.  Nothing from the package is kept or
# uploaded: HP's files are not ours to redistribute.
#
# Usage: scripts/inventory-hp-package.sh [DMG]
set -u   # keep going: this is a report, and `| head` can trip pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
URL=$(sed -n 's/^DMG_URL="\(.*\)"$/\1/p' "$ROOT/scripts/hpjbig-get-firmware")
WORK=$(mktemp -d /tmp/hp-inventory.XXXXXX)
MNT=$WORK/mnt
trap 'hdiutil detach -quiet "$MNT" 2>/dev/null || true; rm -rf "$WORK"' EXIT

DMG=${1:-}
if [ -z "$DMG" ]; then
    DMG=$WORK/hp.dmg
    echo "== downloading $URL"
    curl -fL --retry 3 -sS -o "$DMG" "$URL" || exit 1
fi
echo "== dmg: $(wc -c < "$DMG" | tr -d ' ') bytes, sha256 $(shasum -a 256 "$DMG" | cut -d' ' -f1)"

mkdir -p "$MNT"
hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$DMG" || exit 1
PKG=$(find "$MNT" -maxdepth 2 -name '*.pkg' | head -1)
echo "== package: $(basename "$PKG")"
pkgutil --check-signature "$PKG" | head -8
pkgutil --expand-full "$PKG" "$WORK/x" >/dev/null || exit 1
hdiutil detach -quiet "$MNT"
X=$WORK/x

echo
echo "== component packages"
find "$X" -maxdepth 1 -mindepth 1 -type d -exec basename {} \; | sort | head -50

echo
echo "== architectures of all Mach-O files"
find "$X" -type f -perm -u+x -print0 | xargs -0 file 2>/dev/null | grep 'Mach-O' > "$WORK/macho.txt" || true
echo "total Mach-O files: $(wc -l < "$WORK/macho.txt" | tr -d ' ')"
# Count files by the set of architectures they contain.
while IFS=: read -r f _; do
    lipo -archs "$f" 2>/dev/null || echo unknown
done < "$WORK/macho.txt" | sort | uniq -c | sort -rn

echo
echo "== files for the LaserJet P1102 / P1005 family"
find "$X" \( -iname '*p1102*' -o -iname '*p1005*' -o -iname '*p1006*' -o -iname '*p100x*' \
    -o -iname '*p110*' -o -iname '*p1007*' -o -iname '*p1008*' -o -iname '*zjs*' \
    -o -iname '*.dl' -o -iname '*.acl' \) | sed "s|^$X/||" | head -80

echo
echo "== PPDs that name these models"
# Search PPD contents too: the P1102w may be listed under a family name.
: > "$WORK/ppds.txt"
find "$X" -type f -path '*PPDs*' -print0 | while IFS= read -r -d '' p; do
    if { gzip -dc "$p" 2>/dev/null || cat "$p"; } | grep -qiE '^\*(NickName|ModelName|Product).*(P110[0-9]|P100[5-8])'; then
        printf '%s\n' "$p" >> "$WORK/ppds.txt"
    fi
done
while IFS= read -r p; do
    echo "-- ${p#"$X"/}"
    { gzip -dc "$p" 2>/dev/null || cat "$p"; } \
        | grep -E '^\*(cupsFilter2?|cupsPreFilter|NickName|1284DeviceID|APPrinterIconPath|cupsModelNumber|Product)' | head -14
done < "$WORK/ppds.txt"

echo
echo "== filters those PPDs name"
while IFS= read -r p; do
    { gzip -dc "$p" 2>/dev/null || cat "$p"; } \
        | sed -n 's/^\*cupsFilter2\{0,1\}: *"[^ ]* [^ ]* \([^"]*\)".*/\1/p'
done < "$WORK/ppds.txt" | sort -u | while IFS= read -r flt; do
    hits=$(find "$X" -type f -name "$(basename "$flt")" | head -3)
    if [ -z "$hits" ]; then echo "$flt: not found in the package"; continue; fi
    while IFS= read -r h; do
        echo "$flt -> ${h#"$X"/}: $(lipo -archs "$h" 2>/dev/null || file -b "$h" | cut -c1-60)"
    done <<< "$hits"
done

echo
echo "== driver bundles for these models"
find "$X" -type d -name '*.bundle' \( -iname '*zjs*' -o -iname '*p11*' -o -iname '*p10*' \) | while IFS= read -r b; do
    echo "-- ${b#"$X"/}"
    find "$b" -type f | while IFS= read -r f; do
        sz=$(wc -c < "$f" | tr -d ' ')
        kind=$(lipo -archs "$f" 2>/dev/null || file -b "$f" | cut -c1-50)
        printf '   %10s  %-50s  %s\n' "$sz" "${f#"$b"/}" "$kind"
    done | grep -v '\.lproj/' | head -80
done

echo
echo "== first bytes of the .acl and .dl files"
find "$X" -type f \( -iname '*.acl' -o -iname '*.dl' \) | head -10 | while IFS= read -r f; do
    echo "-- ${f#"$X"/} ($(wc -c < "$f" | tr -d ' ') bytes)"
    head -c 64 "$f" | xxd | head -4
done

echo
echo "== every PPD in the package, grouped by the raster filter it uses"
# One line per PPD: filter<TAB>NickName<TAB>1284 MDL.  Then a count per filter.
find "$X" -type f -path '*PPDs*' -print0 | while IFS= read -r -d '' p; do
    { gzip -dc "$p" 2>/dev/null || cat "$p"; } > "$WORK/one.ppd"
    nick=$(sed -n 's/^\*NickName: *"\(.*\)"/\1/p' "$WORK/one.ppd" | head -1)
    lang=$(sed -n 's/^\*LanguageLevel: *"\(.*\)"/\1/p' "$WORK/one.ppd" | head -1)
    flt=$(sed -n 's/^\*cupsFilter2\{0,1\}: *"\([^"]*\)".*/\1/p' "$WORK/one.ppd" \
          | awk '$1 ~ /raster|postscript|pdf/ {print $1 ":" $NF}' | tr '\n' ' ')
    [ -n "$flt" ] || flt="(none: PostScript printer)"
    printf '%s\t%s\tLL%s\t%s\n' "$flt" "$nick" "$lang" "$p"
done | sort > "$WORK/ppd-filters.txt"
echo "PPDs: $(wc -l < "$WORK/ppd-filters.txt" | tr -d ' ')"
echo "-- PPD count per filter:"
cut -f1 "$WORK/ppd-filters.txt" | sort | uniq -c | sort -rn | head -60
echo "-- models per non-PostScript filter:"
# Laser and other small groups in full; the big inkjet, fax, Designjet and
# PostScript groups go to a second list so neither is cut off.
grep -vE '^\(none|hpPostProcessing|rastertofax|Designjet|/cups/(Inkjet|Photosmart|Officejet|Deskjet|CompactPhotosmart)' \
    "$WORK/ppd-filters.txt" | awk -F'\t' '{n=split($1,a,"/"); print "   " a[n] " | " $2}'
echo "-- inkjet models (HP's Inkjet*/Photosmart/Officejet/Deskjet drivers):"
grep -E '/cups/(Inkjet|Photosmart|Officejet|Deskjet|CompactPhotosmart)' "$WORK/ppd-filters.txt" \
    | awk -F'\t' '{n=split($1,a,"/"); print "   " a[n] " | " $2}'
echo "-- PostScript models with no filter:"
grep '^(none' "$WORK/ppd-filters.txt" | cut -f2 | sed 's/^/   /'

echo
echo "== laser PPD details (the models this driver can cover)"
grep -E 'rasterToHPZJS|/rastertozjs|/rastertotiff|hpcp1020|Laserjet.driver|raster2pclm' "$WORK/ppd-filters.txt" | cut -f4 | sort -u | while IFS= read -r p; do
    [ -n "$p" ] || continue
    echo "-- ${p#"$X"/}"
    { gzip -dc "$p" 2>/dev/null || cat "$p"; } | LC_ALL=C grep -a -E '^\*(NickName|Product|ModelName|1284DeviceID|cupsModelNumber|cupsFilter|APDuplexRequiresFlippedMargin|cupsManualCopies|Throughput|ColorDevice|OpenUI|Default(InputSlot|Duplex|Resolution|MediaType))|acl|[Ff]irmware|FWVER' | sed 's/^/   /' | head -60
done
echo "-- strings in HP's ZjStream filters that name firmware:"
find "$X" -type f \( -name rasterToHPZJS -o -name commandToHPZJS -o -name rastertozjs -o -name usbink \) | while IFS= read -r f; do
    echo "   ${f#"$X"/}:"
    strings -a "$f" | LC_ALL=C grep -i -E '\.acl|firmware|sihp|FWVER|P1009|P1505|1020' | sort -u | head -30 | sed 's/^/      /'
done
echo "-- HP LaserJet Professional Utility (P1100 series) resources:"
find "$X" -type d -name 'HP LaserJet Professional Utility.app' | while IFS= read -r a; do
    find "$a/Contents/Resources" -maxdepth 2 \( -name '*.nib' -o -name '*.strings' -o -name '*.plist' -o -name '*.xml' \) | sed "s|^$a/|   |" | sort | head -60
    for s in "$a/Contents/Resources/English.lproj/Localizable.strings" "$a/Contents/Resources/en.lproj/Localizable.strings"; do
        [ -f "$s" ] && { echo "   -- $s (first 80 lines)"; iconv -f UTF-16 -t UTF-8 "$s" 2>/dev/null | head -80 || head -80 "$s"; }
    done
done

echo
echo "== filter programs and their architectures"
find "$X" -type f -perm -u+x \( -path '*/MacOS/*' -o -path '*/filter/*' -o -path '*/libexec/*' \) \
    \( -iname '*raster*' -o -iname '*command*' -o -iname '*filter*' -o -iname '*usb*' -o -iname '*backend*' \) \
    | while IFS= read -r f; do
        printf '   %-12s %s\n' "$(lipo -archs "$f" 2>/dev/null | tr ' ' ,)" "${f#"$X"/}"
    done | sort -k2 | head -120

echo
echo "== applications and utilities in the package"
find "$X" -type d -name '*.app' -not -path '*.app/*' | while IFS= read -r a; do
    exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$a/Contents/Info.plist" 2>/dev/null)
    id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$a/Contents/Info.plist" 2>/dev/null)
    ver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$a/Contents/Info.plist" 2>/dev/null)
    archs=$(lipo -archs "$a/Contents/MacOS/$exe" 2>/dev/null | tr ' ' ,)
    printf '   %-12s %-40s %s %s\n' "${archs:-?}" "${a#"$X"/}" "$id" "$ver"
done
echo "-- other bundles (plugins, PDEs, frameworks):"
find "$X" -type d \( -name '*.plugin' -o -name '*.bundle' -o -name '*.framework' -o -name '*.kext' \) \
    -not -path '*.app/*' -not -path '*.plugin/*' -not -path '*.bundle/*/*' | sed "s|^$X/|   |" | sort | head -80
echo "-- launchd jobs and scripts:"
find "$X" -path '*Launch*' -type f | sed "s|^$X/|   |"
find "$X" -maxdepth 3 -path '*Scripts*' -type f | sed "s|^$X/|   |" | head -20

echo
echo "== firmware candidates"
"$ROOT/scripts/hpjbig-get-firmware" --list --from "$X" --arm2hpdl "$ROOT/build/arm2hpdl" 2>&1 | head -60

echo
echo "== firmware extraction test"
"$ROOT/scripts/hpjbig-get-firmware" --from "$X" --dest "$WORK/fw" --arm2hpdl "$ROOT/build/arm2hpdl" 2>&1 || echo "(firmware extraction failed)"

echo
echo "== how HP's driver reported paper, status and supplies (P1100 and P1005 families)"
for m in 'HP LaserJet Professional P1102w' 'HP LaserJet P1005'; do
    p=$(awk -F'\t' -v m="$m" 'index($0, m) { print $4; exit }' "$WORK/ppd-filters.txt")
    [ -n "$p" ] || continue
    echo "-- ${p#"$X"/} (keywords outside the option lists)"
    { gzip -dc "$p" 2>/dev/null || cat "$p"; } | LC_ALL=C grep -a -E '^\*(AP|cups|HP|hp|Product|1284)' | grep -v -E '^\*(HP|hp)[A-Za-z]* [^:]*/' | sed 's/^/   /' | head -60
done
echo "-- status words in HP's filters and command filters:"
find "$X" -type f \( -name rasterToHPZJS -o -name commandToHPZJS -o -name rastertozjs -o -name usbink \) | while IFS= read -r f; do
    echo "   ${f#"$X"/}:"
    strings -a "$f" | LC_ALL=C grep -E 'STATE:|ATTR:|marker|media-|toner|door|jam|offline|PJL|USTATUS|DevMgmt|IoMgmt|\.xml|cupsBackChannel|cupsSideChannel|ReportLevels|PrintSelfTestPage|Clean|AutoConfigure|IOUSB|kIO|INFO ' \
        | sort -u | head -80 | sed 's/^/      /'
    echo "      (linked: $(otool -L "$f" 2>/dev/null | tail -n +2 | awk '{print $1}' | xargs -n1 basename 2>/dev/null | tr '\n' ' '))"
done
echo "-- which printer status codes HP's filters turned into which printer states"
echo "   (only the functions that decide it; the status words and PJL codes are"
echo "   all that matters, to report the same states in Print Center)"
find "$X" -type f \( -name rasterToHPZJS -o -name commandToHPZJS -o -name rastertozjs \) | sort | while IFS= read -r f; do
    a=x86_64
    lipo -archs "$f" 2>/dev/null | grep -qw x86_64 || a=$(lipo -archs "$f" 2>/dev/null | awk '{print $1}')
    echo "   ${f#"$X"/} ($a):"
    echo "      symbols:"
    nm -arch "$a" "$f" 2>/dev/null | LC_ALL=C grep -iE 'status|tracker|reader|state|ustatus|condition|error' | awk '{print $NF}' | sort -u | head -80 | sed 's/^/         /'
    otool -arch "$a" -tvV "$f" 2>/dev/null | awk '
        /^[^ \t0-9][^\t]*:$/ { flush(); name=$0; n=0; hit=(name ~ /StatusTracker|[Rr]eader|[Ss]tatus|[Cc]ondition|[Ss]tate/); next }
        { if (n < 700) buf[n++]=$0; if ($0 ~ /media-|toner|door|cover|USTATUS DEVICE code|INFO STATUS code|STATE:|offline/) hit=1 }
        function flush(   i) { if (hit && name != "" && shown < 14) { shown++; print "      " name; for (i=0;i<n;i++) print "        " buf[i] } name=""; n=0; hit=0 }
        END { flush() }' | head -4000
    # Stripped programs have few function names: show the code just before
    # and after each place that uses a status word as well.
    otool -arch "$a" -tvV "$f" > "$WORK/dis.txt" 2> "$WORK/dis.err"
    echo "      otool: $(wc -l < "$WORK/dis.txt" | tr -d ' ') lines; $(head -c 300 "$WORK/dis.err" | tr '\n' ' ')"
    if [ "$(basename "$f")" = rastertozjs ]; then
        echo "      the filter's own tables:"
        python3 -I "$ROOT/scripts/hp-status-tables.py" "$f" 2>&1 | sed 's/^/         /'
    fi
    echo "      around each use of a status word:"
    awk 'NR==FNR { if ($0 ~ /media-|toner|door|cover|USTATUS DEVICE code|INFO STATUS code|STATE: none|offline/) { for (i=FNR-160;i<=FNR+40;i++) want[i]=1 } next }
         (FNR in want) { if (FNR != last+1) print "        ----"; print "        " $0; last=FNR }' "$WORK/dis.txt" "$WORK/dis.txt" | head -3000
done
echo "-- the P1005 family's status code (Objective-C): its status classes and the codes it compares"
find "$X" -type f \( -name rasterToHPZJS -o -name commandToHPZJS \) | sort | while IFS= read -r f; do
    echo "   ${f#"$X"/}:"
    otool -arch x86_64 -oV "$f" 2>/dev/null > "$WORK/objc.txt"
    otool -arch x86_64 -tvV "$f" 2>/dev/null > "$WORK/dis.txt"
    echo "      methods of the status classes:"
    awk '$1 == "name" && NF >= 3 { n=$NF } $1 == "imp" { line=$0; sub(/^ */, "", line); if (tolower(n line) ~ /status|pjl|tracker|state|response|suppl|code/) print "         " n "  " line }' "$WORK/objc.txt" | sort -u | head -150
    echo "      the methods that choose the printer state, with their strings:"
    python3 -I "$ROOT/scripts/hp-objc-methods.py" "$f" "$WORK/objc.txt" "$WORK/dis.txt" \
        printerStateReasonsForCode: handleDeviceStatusResponse: reportPrinterStateReasons: \
        clearPrinterStateReasons: clearAllKnownStates statusTracker:didNoticeDeviceResponse: \
        reportedErrorPrinterStateReasons reportedWarningPrinterStateReasons reportedNoticePrinterStateReasons \
        2>&1 | head -2500
    echo "      status-code-sized numbers it compares (10000-59999), with the lines around them:"
    awk 'function hex(h,   i, v) { v = 0; for (i = 3; i <= length(h); i++) v = v * 16 + index("0123456789abcdef", substr(h, i, 1)) - 1; return v }
         NR==FNR { if (match($0, /\$0x[0-9a-f]+,/)) { v=hex(substr($0, RSTART+1, RLENGTH-2)); if (v >= 10000 && v < 60000) for (i=FNR-6;i<=FNR+3;i++) want[i]=1 } next }
         (FNR in want) { if (FNR != last+1) print "        ----"; print "        " $0; last=FNR }' "$WORK/dis.txt" "$WORK/dis.txt" | head -700
done
echo "   files beside them that may hold a status table:"
find "$X" -path '*hplaserjetzjs.bundle/Contents/Resources/*' -type f \( -name '*.plist' -o -name '*.strings' \) | while IFS= read -r r; do
    if plutil -convert xml1 -o - "$r" 2>/dev/null | LC_ALL=C grep -qE 'media-|toner|jam|40021|41002|PJL|[Ss]tatus'; then
        echo "      ${r#"$X"/}:"
        plutil -convert xml1 -o - "$r" 2>/dev/null | LC_ALL=C grep -E 'media-|toner|[Jj]am|[Pp]aper|[Dd]oor|[Cc]over|<integer>[1-5][0-9]{4}<|[Ss]tatus' | head -40 | sed 's/^/         /'
    fi
done
echo "-- the messages HP's PPDs gave those states (English, and which languages)"
for m in 'HP LaserJet Professional P1100w' 'HP LaserJet P1005'; do
    p=$(awk -F'\t' -v m="$m" 'index($0, m) { print $4; exit }' "$WORK/ppd-filters.txt")
    [ -n "$p" ] || { echo "   (no PPD found for $m)"; continue; }
    echo "   ${p#"$X"/}:"
    { gzip -dc "$p" 2>/dev/null || cat "$p"; } > "$WORK/ppd.txt"
    LC_ALL=C grep -a -E '^\*(cupsIPPReason|APStatusMonitorPath|cupsStatus|cupsStateReason|StatusMessage)|PrinterReady|OutOfPaper|InputJam|CoverOpen|ManualFeed|TonerMissing|EngineComm' "$WORK/ppd.txt" | head -60 | sed 's/^/      /'
    echo "      languages with their own: $(LC_ALL=C grep -a -oE '^\*[a-z][a-z](_[A-Z][A-Z])?\.cupsIPPReason' "$WORK/ppd.txt" | sed 's/\..*//; s/\*//' | sort -u | tr '\n' ' ')"
done
echo "-- the P1100 utility: how it finds the printer and sets up Wi-Fi:"
find "$X" -type d -name 'HP LaserJet Professional Utility.app' | while IFS= read -r a; do
    /usr/libexec/PlistBuddy -c Print "$a/Contents/Info.plist" 2>/dev/null | head -40 | sed 's/^/   /'
    exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$a/Contents/Info.plist" 2>/dev/null)
    strings -a "$a/Contents/MacOS/$exe" | LC_ALL=C grep -E 'DevMgmt|IoMgmt|\.xml|Wireless|Wifi|WiFi|SSID|ssid|PJL|IOUSB|cups|lpoptions|printer-|ppd|APPrinter' \
        | sort -u | head -80 | sed 's/^/      /'
done
