#!/bin/bash
# Tests for rastertohpjbig.  Run from the repository root after `make all decoders`.
#
#  1. Golden tests: the filter's output must be byte-identical to foo2zjs /
#     foo2xqx for the same 1-bit page (set FOO2ZJS_DIR to a built checkout
#     of https://github.com/OpenPrinting/foo2zjs; skipped otherwise).
#  2. Filter chain: tests/testpage.pdf through cupsfilter (cgpdftoraster on
#     macOS, cups-filters on Linux) to a raster, then through our filter for
#     each PPD; the result is decoded and checked region by region.
#  3. Full cupsfilter run with the PPD's own filter line, to printer data.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
B=$ROOT/build
OUT=${OUT:-$B/test-out}
rm -rf "$OUT"
mkdir -p "$OUT"
FAILS=0
PY="python3 -I"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

for t in rastertohpjbig zjsdecode xqxdecode; do
    [ -x "$B/$t" ] || { echo "missing $B/$t; run 'make all decoders'"; exit 2; }
done
if [ ! -x "$B/pbmtoraster" ]; then
    cc -O2 -w -o "$B/pbmtoraster" tests/pbmtoraster.c -lcups
fi

echo "== $("$B/rastertohpjbig" --version 2>&1 | head -1)"
if command -v lipo >/dev/null; then
    echo "== architectures: $(lipo -archs "$B/rastertohpjbig")"
fi

same_stream() { # same_stream a b: equal apart from the job date
    $PY - "$1" "$2" <<'EOF'
import re, sys
n = lambda p: re.sub(rb'JobAttr4=[^"]*', b'JobAttr4=', open(p, 'rb').read())
sys.exit(0 if n(sys.argv[1]) == n(sys.argv[2]) else 1)
EOF
}

# ---------------------------------------------------------------- golden
if [ -n "${FOO2ZJS_DIR:-}" ] && [ -x "$FOO2ZJS_DIR/foo2zjs" ] && [ -x "$FOO2ZJS_DIR/foo2xqx" ]; then
    echo "== golden tests against foo2zjs ($(cd "$FOO2ZJS_DIR" && git rev-parse --short HEAD 2>/dev/null || echo unknown))"
    # name  pt_w pt_h  px_w  px_h  code  zjs-clip        xqx-clip
    while read -r name ptw pth pxw pxh code xu xl; do
        pbm=$OUT/golden-$name.pbm
        ras=$OUT/golden-$name.ras
        $PY tests/make-pattern.py "$pxw" "$pxh" 2 > "$pbm"
        "$B/pbmtoraster" 1200 600 "$ptw" "$pth" "$name" < "$pbm" > "$ras"
        common="-r1200x600 -g${pxw}x${pxh} -p$code -m1 -n1 -d1 -s7 -T3"
        "$FOO2ZJS_DIR/foo2zjs" $common -z2 -P -L0 -u192x96 -l192x96 < "$pbm" > "$OUT/golden-$name.ref.zjs" 2>/dev/null
        "$FOO2ZJS_DIR/foo2xqx" $common -u"$xu" -l"$xl" < "$pbm" > "$OUT/golden-$name.ref.xqx" 2>/dev/null
        for p in zjs xqx; do
            HPJBIG_FIXED_DATETIME=20260101000000 HPJBIG_ASSUME_FIRMWARE=1 \
                "$B/rastertohpjbig" 1 test test 1 "hpjbig-protocol=$p" "$ras" \
                > "$OUT/golden-$name.$p" 2>"$OUT/golden-$name.$p.log"
            if same_stream "$OUT/golden-$name.ref.$p" "$OUT/golden-$name.$p"; then
                pass "golden $name $p ($(wc -c < "$OUT/golden-$name.$p" | tr -d ' ') bytes, identical to foo2${p})"
            else
                fail "golden $name $p differs from foo2${p}"
            fi
        done
        rm -f "$pbm"
    done <<'EOF'
Letter 612 792 10200 6600 1 177x84 177x84
A4 595 842 9920 7016 9 176x84 176x84
EOF
else
    echo "== golden tests skipped (set FOO2ZJS_DIR to a built foo2zjs checkout)"
fi

# ------------------------------------------------------------ filter chain
if ! command -v cupsfilter >/dev/null; then
    echo "== cupsfilter not found; skipping filter chain tests"
else
    echo "== filter chain tests with cupsfilter"
    # model          protocol  clip
    while read -r model proto ulx uly; do
        ppd=$OUT/$model.ppd
        sed "s|/Library/Printers/hpjbig/filter/rastertohpjbig|$B/rastertohpjbig|" \
            "ppd/$model.ppd" > "$ppd"
        ras=$OUT/$model.ras
        if ! cupsfilter -p "$ppd" -m application/vnd.cups-raster tests/testpage.pdf \
                > "$ras" 2> "$OUT/$model.cupsfilter-raster.log"; then
            fail "$model: cupsfilter could not make a raster"
            tail -20 "$OUT/$model.cupsfilter-raster.log"
            continue
        fi
        out=$OUT/$model.$proto
        if ! HPJBIG_DEBUG=1 HPJBIG_ASSUME_FIRMWARE=1 HPJBIG_FIXED_DATETIME=20260101000000 PPD=$ppd \
                "$B/rastertohpjbig" 1 test test 1 "" "$ras" > "$out" 2> "$out.log"; then
            fail "$model: filter failed"; cat "$out.log"; continue
        fi
        grep "Page [0-9]*:" "$out.log" | sed 's/^/   /'
        rm -f "$OUT/$model-dec"*
        "$B/${proto}decode" -d "$OUT/$model-dec" < "$out" > "$out.decoded.txt" 2>&1 || true
        pages=( $(ls "$OUT/$model-dec"* 2>/dev/null | sort) )
        if [ "${#pages[@]}" -ne 2 ]; then
            fail "$model: expected 2 decoded pages, got ${#pages[@]}"
            continue
        fi
        ok=1
        for i in 1 2; do
            $PY tests/check-page.py "${pages[$((i-1))]}" "$i" "$ulx" "$uly" \
                > "$out.check$i.txt" 2>&1 || ok=0
            sed 's/^/   /' "$out.check$i.txt"
        done
        if [ $ok = 1 ]; then pass "$model: test page decodes and looks right"; else fail "$model: test page check"; fi

        # Full chain, letting cupsfilter run our filter from the PPD.  Only
        # on macOS: Linux cups-filters routes printer/foo through its own
        # "universal" filter and never reaches the PPD's filter line.
        full=$OUT/$model.full.$proto
        if [ "$(uname -s)" != Darwin ]; then
            echo "   (full cupsfilter chain runs on macOS only)"
        elif HPJBIG_ASSUME_FIRMWARE=1 cupsfilter -p "$ppd" -m printer/foo tests/testpage.pdf > "$full" 2> "$full.log" \
                && [ "$(head -c 9 "$full" | tail -c 8)" = "%-12345X" ]; then
            "$B/${proto}decode" -d "$OUT/$model-full" < "$full" > /dev/null 2>&1 || true
            if $PY tests/check-page.py "$(ls "$OUT/$model-full"* | sort | head -1)" 1 "$ulx" "$uly" > "$full.check.txt" 2>&1; then
                pass "$model: full cupsfilter chain ($(wc -c < "$full" | tr -d ' ') bytes)"
            else
                fail "$model: full cupsfilter chain output check"; cat "$full.check.txt"
            fi
        else
            # cupsfilter may refuse a filter that is not owned by root.  The
            # installed copy is tested the same way in cups-queue-test.sh, so
            # here this is only a note, with what cupsfilter said.
            echo "   NOTE: $model: full cupsfilter chain with the build-tree filter did not give printer data"
            cupsfilter --list-filters -p "$ppd" -m printer/foo tests/testpage.pdf 2>&1 | sed 's/^/     filters: /' || true
            grep -vE '^DEBUG2' "$full.log" | head -25 | sed 's/^/     /'
        fi
    done <<'EOF'
HP-LaserJet-Pro-P1102w zjs 192 96
HP-LaserJet-P1005 xqx 176 84
EOF
fi

echo
if [ $FAILS -ne 0 ]; then
    echo "$FAILS test(s) failed"
    exit 1
fi
echo "All tests passed"
