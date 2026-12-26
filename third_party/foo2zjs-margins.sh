#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Writes the unprintable margins foo2zjs's own wrappers use for each paper,
# one line per printer language and paper code:
#   zjs|xqx CODE ULX ULY LRX LRY      (in 1200x600 dots)
# The wrappers are run as they are, with stand-ins for Ghostscript and for
# foo2zjs/foo2xqx that only record the options the wrapper chose.
#   third_party/foo2zjs-margins.sh FOO2ZJS_DIR > margins.txt
set -eu
SRC=$1
CODES="1 5 7 9 11 13 20 27 28 34 37"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
printf '#!/bin/sh\ncat >/dev/null\n' > "$T/gs"
printf '#!/bin/sh\necho "$*" > "%s/args"\ncat >/dev/null\n' "$T" > "$T/foo2zjs"
cp "$T/foo2zjs" "$T/foo2xqx"
chmod +x "$T/gs" "$T/foo2zjs" "$T/foo2xqx"
echo '%!PS' > "$T/page.ps"
for lang in zjs xqx; do
    for code in $CODES; do
        rm -f "$T/args"
        if [ $lang = zjs ]; then set -- -z2; else set --; fi
        PATH="$T:$PATH" sh "$SRC/foo2$lang-wrapper.in" -r1200x600 "$@" -p"$code" "$T/page.ps" \
            < /dev/null > /dev/null 2>&1 || true
        m=$(sed -n 's/.*-u \([0-9]*\)x\([0-9]*\) -l \([0-9]*\)x\([0-9]*\).*/\1 \2 \3 \4/p' "$T/args" 2>/dev/null)
        [ -n "$m" ] || { echo "foo2$lang-wrapper gave no margins for paper $code" >&2; exit 1; }
        echo "$lang $code $m"
    done
done
