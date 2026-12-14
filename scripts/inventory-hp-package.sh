#!/bin/bash
# Inventory of Apple's last "HP Printer Drivers" package (5.1.1, 2021), run in
# CI on a Mac.  It prints what the package installs for the LaserJet
# P1102/P1005 family and which CPU architectures its programs were built
# for, then tests firmware extraction.  Nothing from the package is kept or
# uploaded: HP's files are not ours to redistribute.
#
# Usage: scripts/inventory-hp-package.sh [DMG]
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
URL=$(sed -n 's/^DMG_URL="\(.*\)"$/\1/p' "$ROOT/scripts/hpjbig-get-firmware")
WORK=$(mktemp -d /tmp/hp-inventory.XXXXXX)
MNT=$WORK/mnt
trap 'hdiutil detach -quiet "$MNT" 2>/dev/null || true; rm -rf "$WORK"' EXIT

DMG=${1:-}
if [ -z "$DMG" ]; then
    DMG=$WORK/hp.dmg
    echo "== downloading $URL"
    curl -fL --retry 3 -sS -o "$DMG" "$URL"
fi
echo "== dmg: $(wc -c < "$DMG" | tr -d ' ') bytes, sha256 $(shasum -a 256 "$DMG" | cut -d' ' -f1)"

mkdir -p "$MNT"
hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$DMG"
PKG=$(find "$MNT" -maxdepth 2 -name '*.pkg' | head -1)
echo "== package: $(basename "$PKG")"
pkgutil --check-signature "$PKG" | head -8
pkgutil --expand-full "$PKG" "$WORK/x" >/dev/null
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
    -o -iname '*p110x*' \) | sed "s|^$X/||" | head -60

echo
echo "== PPDs for these models and the filters they call"
find "$X" -type f \( -iname '*.gz' -o -iname '*.ppd' \) \
    \( -iname '*p1102*' -o -iname '*p1005*' -o -iname '*p1006*' \) | while read -r p; do
    echo "-- ${p#"$X"/}"
    { gzip -dc "$p" 2>/dev/null || cat "$p"; } | grep -E '^\*(cupsFilter2?|cupsPreFilter|NickName|1284DeviceID|APPrinterIconPath|cupsModelNumber)' | head -12
done

echo
echo "== filters those PPDs name"
find "$X" -type f \( -iname '*.gz' -o -iname '*.ppd' \) \
    \( -iname '*p1102*' -o -iname '*p1005*' \) -print0 \
    | xargs -0 -I{} sh -c 'gzip -dc "{}" 2>/dev/null || cat "{}"' \
    | sed -n 's/^\*cupsFilter2\{0,1\}: *"[^ ]* [^ ]* \([^" ]*\).*/\1/p' | sort -u | while read -r flt; do
    hits=$(find "$X" -type f -name "$(basename "$flt")" | head -3)
    if [ -z "$hits" ]; then echo "$flt: not found in the package"; continue; fi
    for h in $hits; do
        echo "$flt -> ${h#"$X"/}: $(lipo -archs "$h" 2>/dev/null || file -b "$h" | cut -c1-60)"
    done
done

echo
echo "== firmware candidates"
"$ROOT/scripts/hpjbig-get-firmware" --list --from "$X" --arm2hpdl "$ROOT/build/arm2hpdl" 2>&1 | head -60

echo
echo "== firmware extraction test"
"$ROOT/scripts/hpjbig-get-firmware" --from "$X" --dest "$WORK/fw" --arm2hpdl "$ROOT/build/arm2hpdl" 2>&1 || echo "(firmware extraction failed)"
