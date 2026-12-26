#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Downloads foo2zjs at a pinned commit, checks it, and puts the files the
# build uses (foo2zjs, foo2xqx, arm2hpdl, the decoders, JBIG-KIT and the
# wrappers that hold the page margins) in DIR, with
# third_party/foo2zjs.patch applied.  foo2zjs and JBIG-KIT are GPL-2.0-or-later.
#   third_party/fetch-foo2zjs.sh DIR
set -eu
COMMIT=3bab462024694eb292d9f6a9ea8db97c9db9a342
SHA256=9833ad1e3a6fd2c84e5cecb2e87b77a230fea1a43d9dabd82caf818ed191a03e
URL=https://github.com/OpenPrinting/foo2zjs/archive/$COMMIT.tar.gz
FILES="jbig.c jbig.h jbig_ar.c jbig_ar.h arm2hpdl.c zjs.h xqx.h zjsdecode.c xqxdecode.c
    foo2zjs.c foo2xqx.c foo2zjs-wrapper.in foo2xqx-wrapper.in"
HERE=$(cd "$(dirname "$0")" && pwd)
DIR=$1
TMP=$DIR.tmp
rm -rf "$TMP"
mkdir -p "$TMP"
curl -fsSL --retry 4 -o "$TMP/foo2zjs.tar.gz" "$URL"
echo "$SHA256  $TMP/foo2zjs.tar.gz" | shasum -a 256 -c - >/dev/null
for f in $FILES; do set -- "$@" "foo2zjs-$COMMIT/$f"; done
shift
tar -xzf "$TMP/foo2zjs.tar.gz" -C "$TMP" "$@"
(cd "$TMP/foo2zjs-$COMMIT" && patch -s -p1 < "$HERE/foo2zjs.patch")
rm -rf "$DIR"
mv "$TMP/foo2zjs-$COMMIT" "$DIR"
rm -rf "$TMP"
