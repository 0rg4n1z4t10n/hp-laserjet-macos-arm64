#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the unsigned v1 installer: dist/hpv1-VERSION.pkg
# Usage: v1/pkg/build-pkg.sh VERSION HPV1_X86 HPV1_RUN
#   HPV1_X86, HPV1_RUN: the emulator and the launcher, built for arm64
set -euo pipefail
VERSION=$1 EMU=$2 RUN=$3
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
B=build/v1-pkg
STAGE=$B/root
rm -rf "$B" dist/hpv1-*.pkg
P=$STAGE/Library/Printers/hpv1
mkdir -p "$P/bin" "$P/libexec" "$P/etc" "$B/scripts" "$B/resources" dist
for f in "$EMU" "$RUN"; do
    lipo -archs "$f" | grep -qw arm64 || { echo "$f is not built for arm64"; exit 1; }
done
install -m 0755 "$EMU" "$P/libexec/hpv1-x86"
install -m 0755 "$RUN" "$P/libexec/hpv1-run"
# Ad-hoc signatures (Apple silicon runs nothing unsigned)
codesign --force --sign - --timestamp=none "$P/libexec/hpv1-x86" "$P/libexec/hpv1-run"
install -m 0755 v1/pkg/hpv1-setup v1/pkg/hpv1-engine v1/pkg/hpv1-uninstall "$P/bin/"
install -m 0644 LICENSE "$P/LICENSE.txt"
echo "$VERSION" > "$P/VERSION"
install -m 0755 v1/pkg/postinstall "$B/scripts/postinstall"

pkgbuild --root "$STAGE" --identifier hpv1.driver --version "$VERSION" \
    --scripts "$B/scripts" --ownership recommended --install-location / "$B/hpv1-component.pkg"
sed "s/@VERSION@/$VERSION/g" v1/pkg/distribution.xml > "$B/distribution.xml"
cp v1/pkg/welcome.txt "$B/resources/"
productbuild --distribution "$B/distribution.xml" --resources "$B/resources" \
    --package-path "$B" "dist/hpv1-$VERSION.pkg"
echo "built dist/hpv1-$VERSION.pkg"
pkgutil --payload-files "dist/hpv1-$VERSION.pkg" | sed 's/^/  /'
