#!/bin/bash
# Build the unsigned installer: dist/hpjbig-VERSION.pkg
# Run on macOS after `make swift` (the installer ships the Swift programs).
set -euo pipefail
VERSION=${1:-0.1.0}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
B=build
STAGE=$B/pkgroot
rm -rf "$STAGE" "$B/pkg" dist
P=$STAGE/Library/Printers/hpjbig
mkdir -p "$P/filter" "$P/bin" "$P/libexec" "$P/firmware" \
    "$STAGE/Library/Printers/PPDs/Contents/Resources" "$STAGE/Library/LaunchDaemons" \
    "$B/pkg" dist

S=$B/swift
for t in rastertohpjbig arm2hpdl hpjbig-wifi hpjbig-firmwared; do
    [ -x "$S/$t" ] || { echo "missing $S/$t: run make swift"; exit 1; }
done
install -m 0755 $S/rastertohpjbig "$P/filter/"
install -m 0755 $S/hpjbig-firmwared $S/arm2hpdl "$P/libexec/"
install -m 0755 scripts/hpjbig-get-firmware packaging/hpjbig-uninstall $S/hpjbig-wifi "$P/bin/"
install -m 0644 LICENSE "$P/LICENSE.txt"
install -m 0644 README.md "$P/README.md"
touch "$P/firmware/.keep"
install -m 0644 packaging/hpjbig.firmwared.plist packaging/hpjbig.get-firmware.plist "$STAGE/Library/LaunchDaemons/"

python3 -I scripts/gen-ppds.py "$VERSION" "$B/ppd"
for f in "$B"/ppd/*.ppd; do
    n=$(basename "$f" .ppd)
    gzip -9n -c "$f" > "$STAGE/Library/Printers/PPDs/Contents/Resources/hpjbig-$n.ppd.gz"
done

# Keep the installer from changing ownership of the shared folders.
pkgbuild --analyze --root "$STAGE" "$B/pkg/components.plist" >/dev/null
pkgbuild --root "$STAGE" --component-plist "$B/pkg/components.plist" \
    --identifier hpjbig.driver --version "$VERSION" \
    --scripts packaging/scripts --ownership recommended \
    --install-location / "$B/pkg/hpjbig-component.pkg"

sed "s/@VERSION@/$VERSION/g" packaging/distribution.xml > "$B/pkg/distribution.xml"
mkdir -p "$B/pkg/resources"
cp packaging/welcome.txt "$B/pkg/resources/"
productbuild --distribution "$B/pkg/distribution.xml" --resources "$B/pkg/resources" \
    --package-path "$B/pkg" "dist/hpjbig-$VERSION.pkg"
echo "built dist/hpjbig-$VERSION.pkg"
pkgutil --payload-files "dist/hpjbig-$VERSION.pkg" | sed 's/^/  /'
