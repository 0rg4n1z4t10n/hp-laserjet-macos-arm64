#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the unsigned installer: dist/hpjbig-VERSION.pkg
# Run on macOS after `make swift` (the installer ships the Swift programs).
set -euo pipefail
VERSION=${1:-$(cat VERSION)}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
B=build
STAGE=$B/pkgroot
rm -rf "$STAGE" "$B/pkg" dist
P=$STAGE/Library/Printers/hpjbig
mkdir -p "$P/filter" "$P/bin" "$P/libexec" "$P/share" "$P/firmware" \
    "$STAGE/Library/Printers/PPDs/Contents/Resources" "$STAGE/Library/LaunchDaemons" \
    "$B/pkg" dist

S=$B/swift
for t in rastertohpjbig commandtohpjbig hpjbig-wifi hpjbig-firmwared hpjbig-utility; do
    [ -x "$S/$t" ] || { echo "missing $S/$t: run make swift"; exit 1; }
done
for t in foo2zjs foo2xqx arm2hpdl foo2zjs-margins.txt; do
    [ -e "$B/$t" ] || { echo "missing $B/$t: run make all"; exit 1; }
done
install -m 0755 $S/rastertohpjbig $S/commandtohpjbig "$P/filter/"
install -m 0755 $S/hpjbig-firmwared $B/foo2zjs $B/foo2xqx $B/arm2hpdl "$P/libexec/"
install -m 0644 $B/foo2zjs-margins.txt "$P/share/"
install -m 0755 scripts/hpjbig-get-firmware scripts/hpjbig-update-queues packaging/hpjbig-uninstall $S/hpjbig-wifi "$P/bin/"
install -m 0644 LICENSE "$P/LICENSE.txt"
mkdir -p "$P/LICENSES"
install -m 0644 LICENSES/*.txt "$P/LICENSES/"
install -m 0644 README.md "$P/README.md"
touch "$P/firmware/.keep"

# The Wi-Fi setup app, opened from Printers & Scanners (*APPrinterUtilityPath).
APP="$P/hpjbig Printer Utility.app"
mkdir -p "$APP/Contents/MacOS"
install -m 0755 $S/hpjbig-utility "$APP/Contents/MacOS/hpjbig Printer Utility"
# CFBundleVersion is the CI run number: a plain number that grows with every
# build, so macOS always sees a new build as newer than the installed one.
BUNDLE_VERSION=${BUNDLE_VERSION:-${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-1}}}
sed -e "s/@VERSION@/$VERSION/g" -e "s/@BUNDLE_VERSION@/$BUNDLE_VERSION/g" \
    packaging/utility-Info.plist > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
plutil -lint "$APP/Contents/Info.plist"
# Ad-hoc signature over the whole bundle (Apple silicon runs nothing unsigned).
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"
install -m 0644 packaging/hpjbig.firmwared.plist "$STAGE/Library/LaunchDaemons/"

python3 -I scripts/gen-ppds.py "$VERSION" "$B/ppd"
for f in "$B"/ppd/*.ppd; do
    n=$(basename "$f" .ppd)
    gzip -9n -c "$f" > "$STAGE/Library/Printers/PPDs/Contents/Resources/hpjbig-$n.ppd.gz"
done

# Keep the installer from changing ownership of the shared folders.
pkgbuild --analyze --root "$STAGE" "$B/pkg/components.plist" >/dev/null
# Install the app where the PPDs point, never over a "relocated" copy.
i=0
while plutil -extract "$i" xml1 -o /dev/null "$B/pkg/components.plist" 2>/dev/null; do
    plutil -replace "$i.BundleIsRelocatable" -bool NO "$B/pkg/components.plist"
    # Replace the app whatever version is installed (older test builds had
    # higher-looking versions, and Installer kept those).
    plutil -replace "$i.BundleIsVersionChecked" -bool NO "$B/pkg/components.plist"
    plutil -replace "$i.BundleOverwriteAction" -string upgrade "$B/pkg/components.plist"
    i=$((i + 1))
done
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
