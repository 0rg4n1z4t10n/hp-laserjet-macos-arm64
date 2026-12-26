#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The output corpus: the filter's output for a fixed set of pages and
# options, as SHA-256 sums (the job date blanked).  A change that must not
# change what the printers get is checked against tests/corpus.sha256.
#   tests/corpus.sh FILTER write    rewrite tests/corpus.sha256
#   tests/corpus.sh FILTER check    compare with it
# B (default build) holds pbmtoraster; OUT (default build/corpus) the files.
set -euo pipefail
FILTER=$1 MODE=$2
B=${B:-build}
OUT=${OUT:-build/corpus}
SUMS=tests/corpus.sha256
PY=${PY:-python3}
export HPJBIG_LIBEXEC=${HPJBIG_LIBEXEC:-$B}
export HPJBIG_MARGINS=${HPJBIG_MARGINS:-$B/foo2zjs-margins.txt}
mkdir -p "$OUT"
[ -x "$B/pbmtoraster" ] || ${CC:-cc} -O2 -o "$B/pbmtoraster" tests/pbmtoraster.c -lcups

PAPERS="Letter:612:792 Legal:612:1008 Executive:522:756 A4:595:842 A5:420:595 B5:516:729
Env10:297:684 EnvDL:312:624 EnvC5:459:649 EnvISOB5:499:709 EnvMonarch:279:540"

raster() { # raster NAME KIND XRES YRES WPT HPT PAGES [BOX] [PAGESIZENAME] [RASTER_WPT RASTER_HPT]
    local f=$OUT/$1.ras
    [ -s "$f" ] && return 0
    local w=$(( ${10:-$5} * $3 / 72 )) h=$(( ${11:-$6} * $4 / 72 ))
    if [ "$2" = gray ]; then
        $PY -I tests/make-gray.py "$w" "$h"
    else
        $PY -I tests/make-pattern.py "$w" "$h" "$7"
    fi | PBMTORASTER_BOX="${8:-}" "$B/pbmtoraster" "$3" "$4" "$5" "$6" "${9:-$1}" > "$f" 2>/dev/null
}

cases() { # name raster protocol options
    for p in $PAPERS; do
        IFS=: read -r n w h <<< "$p"
        raster "bw-$n" bw 600 600 "$w" "$h" 1 "" "$n"
        for proto in zjs zjs1 xqx; do echo "paper-$n-$proto bw-$n $proto"; done
    done
    raster gray-Letter gray 300 300 612 792 1 "" Letter
    for proto in zjs zjs1 xqx; do
        echo "gray-default-$proto gray-Letter $proto"
        for ht in p1102w p1005 1022 m1319f p2035 p1505 p2014 m1005 m1120 p1606dn; do
            echo "gray-$ht-$proto gray-Letter $proto hpjbig-halftone=$ht"
        done
        echo "gray-diffusion-$proto gray-Letter $proto hpjbig-halftone=p1102w HPHalftone=Diffusion"
        echo "gray-threshold-$proto gray-Letter $proto hpjbig-halftone=p1102w HPHalftone=Threshold"
    done
    for proto in zjs xqx; do
        for o in HPDensity=1 HPDensity=5 HPEconoMode=True MediaType=Light MediaType=Labels \
                 MediaType=Envelope MediaType=Vellum MediaType=Color MediaType=Transparency \
                 InputSlot=Manual InputSlot=Tray1; do
            echo "opt-${o//=/-}-$proto bw-Letter $proto $o"
        done
    done
    raster box-Letter bw 600 600 612 792 1 "18 36 558 756" Letter 540 720
    raster custom bw 600 600 600 800 1 "" Custom
    raster two-pages bw 600 600 612 792 2 "" Letter
    raster gray-A4-600 gray 600 600 595 842 1 "" A4
    raster bw-Letter-1200 bw 1200 600 612 792 1 "" Letter
    for proto in zjs xqx; do echo "imageable-area-$proto box-Letter $proto"; done
    for proto in zjs zjs1 xqx; do
        echo "custom-size-$proto custom $proto"
        echo "two-pages-$proto two-pages $proto"
        echo "res-1200x600-$proto bw-Letter-1200 $proto"
    done
    echo "gray-A4-600-diffusion-xqx gray-A4-600 xqx HPHalftone=Diffusion"
    echo "gray-A4-600-p1005-xqx gray-A4-600 xqx hpjbig-halftone=p1005"
}

sum() {
    $PY -I - "$1" <<'PYEOF'
import hashlib, re, sys
d = re.sub(rb'JobAttr4=[0-9]*', b'JobAttr4=', open(sys.argv[1], 'rb').read())
print(hashlib.sha256(d).hexdigest())
PYEOF
}

result=$OUT/sums.txt
: > "$result"
while read -r name ras proto opts; do
    HPJBIG_FIXED_DATETIME=20260101000000 HPJBIG_ASSUME_FIRMWARE=1 \
        "$FILTER" 1 test test 1 "hpjbig-protocol=$proto ${opts:-}" "$OUT/$ras.ras" \
        > "$OUT/$name.out" 2> "$OUT/$name.log" || { echo "$name: filter failed"; cat "$OUT/$name.log"; exit 1; }
    echo "$(sum "$OUT/$name.out")  $name" >> "$result"
    rm -f "$OUT/$name.out"
done < <(cases)

if [ "$MODE" = write ]; then
    cp "$result" "$SUMS"
    echo "wrote $SUMS ($(wc -l < "$SUMS") cases)"
else
    if diff "$SUMS" "$result"; then
        echo "corpus: all $(wc -l < "$SUMS") cases give the same bytes"
    else
        echo "corpus: output differs (lines above: < before, > now)"; exit 1
    fi
fi
