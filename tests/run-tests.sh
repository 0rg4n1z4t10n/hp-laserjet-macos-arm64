#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Tests for rastertohpjbig.  Run from the repository root after
# `make all decoders swift` (FILTER picks another build of the filter).
#
#  1. Golden tests: the filter's output must be byte-identical to foo2zjs /
#     foo2xqx run by hand on the same 1-bit page.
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

FILTER=${FILTER:-$B/swift/rastertohpjbig}
export HPJBIG_LIBEXEC=${HPJBIG_LIBEXEC:-$B}
export HPJBIG_MARGINS=${HPJBIG_MARGINS:-$B/foo2zjs-margins.txt}
FOO2ZJS_DIR=${FOO2ZJS_DIR:-$B}
[ -x "$FILTER" ] || { echo "missing $FILTER; run 'make swift'"; exit 2; }
for t in foo2zjs foo2xqx zjsdecode xqxdecode foo2zjs-margins.txt; do
    [ -e "$B/$t" ] || { echo "missing $B/$t; run 'make all decoders'"; exit 2; }
done
if [ ! -x "$B/pbmtoraster" ]; then
    cc -O2 -w -o "$B/pbmtoraster" tests/pbmtoraster.c -lcups
fi

echo "== $("$FILTER" --version 2>&1 | head -1)"
if command -v lipo >/dev/null; then
    echo "== architectures: $(lipo -archs "$FILTER")"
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
    echo "== golden tests against foo2zjs and foo2xqx run by hand"
    # name  pt_w pt_h  px_w  px_h  code  xqx-clip  extra (e = EconoMode)
    while read -r name ptw pth pxw pxh code xu xl extra; do
        pbm=$OUT/golden-$name.pbm
        ras=$OUT/golden-$name.ras
        $PY tests/make-pattern.py "$pxw" "$pxh" 2 > "$pbm"
        "$B/pbmtoraster" 1200 600 "$ptw" "$pth" "${name%-*}" < "$pbm" > "$ras"
        common="-r1200x600 -g${pxw}x${pxh} -p$code -m1 -n1 -d1 -s7 -T3"
        opts=""
        if [ "$extra" = e ]; then common="$common -t"; opts="HPEconoMode=True"; fi
        "$FOO2ZJS_DIR/foo2zjs" $common -z2 -P -L0 -u192x96 -l192x96 < "$pbm" > "$OUT/golden-$name.ref.zjs" 2>/dev/null
        "$FOO2ZJS_DIR/foo2zjs" $common -z1 -P -L0 -u192x96 -l192x96 < "$pbm" > "$OUT/golden-$name.ref.zjs1" 2>/dev/null
        "$FOO2ZJS_DIR/foo2xqx" $common -u"$xu" -l"$xl" < "$pbm" > "$OUT/golden-$name.ref.xqx" 2>/dev/null
        for p in zjs zjs1 xqx; do
            case $p in zjs) ref="foo2zjs -z2";; zjs1) ref="foo2zjs -z1";; *) ref=foo2xqx;; esac
            HPJBIG_FIXED_DATETIME=20260101000000 HPJBIG_ASSUME_FIRMWARE=1 \
                "$FILTER" 1 test test 1 "hpjbig-protocol=$p $opts" "$ras" \
                > "$OUT/golden-$name.$p" 2>"$OUT/golden-$name.$p.log"
            if same_stream "$OUT/golden-$name.ref.$p" "$OUT/golden-$name.$p"; then
                pass "golden $name $p ($(wc -c < "$OUT/golden-$name.$p" | tr -d ' ') bytes, identical to $ref)"
            else
                fail "golden $name $p differs from $ref"
            fi
        done
        rm -f "$pbm"
    done <<'EOF'
Letter 612 792 10200 6600 1 177x84 177x84 -
A4 595 842 9920 7016 9 176x84 176x84 -
Legal-econo 612 1008 10200 8400 5 177x96 177x96 e
EOF
else
    echo "== golden tests skipped (set FOO2ZJS_DIR to a built foo2zjs checkout)"
fi

# ------------------------------------------------------- mixed page sizes
# A job with a Letter page then an A4 page: foo2zjs and foo2xqx take one
# size per run, so the filter starts a run for each size.  Both pages must
# come out, each with its own paper code.
echo "== a job with pages of two sizes"
{ $PY tests/make-pattern.py 5100 6600 1; $PY tests/make-pattern.py 4958 7016 1; } > "$OUT/mixed.pbm"
"$B/pbmtoraster" 600 600 0 0 - < "$OUT/mixed.pbm" > "$OUT/mixed.ras" 2>/dev/null
for p in zjs xqx; do
    HPJBIG_ASSUME_FIRMWARE=1 "$FILTER" 1 test test 1 "hpjbig-protocol=$p" "$OUT/mixed.ras" \
        > "$OUT/mixed.$p" 2> "$OUT/mixed.$p.log" || { fail "mixed sizes $p: filter failed"; cat "$OUT/mixed.$p.log"; continue; }
    dec=zjsdecode; [ $p = xqx ] && dec=xqxdecode
    "$B/$dec" < "$OUT/mixed.$p" > "$OUT/mixed.$p.txt" 2>&1 || true
    codes=$(grep -oE "DMPAPER, [0-9]+" "$OUT/mixed.$p.txt" | grep -oE "[0-9]+$" | tr '\n' ' ')
    if [ "$codes" = "1 9 " ]; then
        pass "mixed sizes $p: a Letter page, then an A4 page"
    else
        fail "mixed sizes $p: paper codes '$codes', expected '1 9'"
    fi
done

# ------------------------------------------------------------ filter chain
if ! command -v cupsfilter >/dev/null; then
    echo "== cupsfilter not found; skipping filter chain tests"
else
    echo "== filter chain tests with cupsfilter"
    # model          protocol  clip
    while read -r model proto ulx uly; do
        ppd=$OUT/$model.ppd
        sed "s|/Library/Printers/hpjbig/filter/rastertohpjbig|$FILTER|" \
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
                "$FILTER" 1 test test 1 "" "$ras" > "$out" 2> "$out.log"; then
            fail "$model: filter failed"; cat "$out.log"; continue
        fi
        grep "Page [0-9]*:" "$out.log" | sed 's/^/   /'
        rm -f "$OUT/$model-dec"*
        dec=zjsdecode; [ "$proto" = xqx ] && dec=xqxdecode
        "$B/$dec" -d "$OUT/$model-dec" < "$out" > "$out.decoded.txt" 2>&1 || true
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

        # No full "cupsfilter -m printer/foo" run here: macOS cupsfilter
        # ends that chain in PostScript and never runs a PPD's filter.  The
        # whole macOS chain is tested through cupsd in cups-queue-test.sh.
    done <<'EOF'
HP-LaserJet-Pro-P1102w zjs 192 96
HP-LaserJet-P2035 zjs1 192 96
HP-LaserJet-P1005 xqx 176 84
EOF

    # Every PPD: the filter must pick the PPD's protocol and produce a
    # stream that decodes to the two test pages.
    ras=$OUT/HP-LaserJet-Pro-P1102w.ras
    if [ -s "$ras" ]; then
        n=0; bad=0
        for f in ppd/*.ppd; do
            model=$(basename "$f" .ppd)
            proto=$(sed -n 's/^\*hpjbigProtocol: *"\(.*\)"/\1/p' "$f")
            ppd=$OUT/all-$model.ppd
            sed "s|/Library/Printers/hpjbig/filter/rastertohpjbig|$FILTER|" "$f" > "$ppd"
            out=$OUT/all-$model.out
            if ! HPJBIG_ASSUME_FIRMWARE=1 PPD=$ppd "$FILTER" 1 test test 1 "" "$ras" \
                    > "$out" 2> "$out.log"; then
                fail "$model: filter failed"; bad=1; continue
            fi
            magic=$($PY - "$out" <<'EOF'
import sys
d = open(sys.argv[1], 'rb').read()
i = d.find(b'\x1b%-12345X', 10) + 9      # end of the PJL header
m = d[i:i + 4]
if m == b'JZJZ':
    rsvd = int.from_bytes(d[i + 16:i + 18], 'big')
    print('zjs1' if rsvd == 0x24 else 'zjs')
elif m == b',XQX':
    print('xqx')
else:
    print('unknown')
EOF
)
            if [ "$magic" != "$proto" ]; then
                fail "$model: PPD says $proto, stream is $magic"; bad=1; continue
            fi
            dec=zjsdecode; [ "$proto" = xqx ] && dec=xqxdecode
            rm -f "$OUT/all-dec"*
            "$B/$dec" -d "$OUT/all-dec" < "$out" > /dev/null 2>&1 || true
            pages=$(ls "$OUT/all-dec"* 2>/dev/null | wc -l | tr -d ' ')
            if [ "$pages" != 2 ]; then
                fail "$model: $pages decoded pages, expected 2"; bad=1; continue
            fi
            rm -f "$out" "$OUT/all-dec"*
            n=$((n + 1))
        done
        [ $bad = 0 ] && pass "all $n PPDs: filter uses each PPD's protocol and the output decodes"
    fi
fi

# ----------------------------------------------------------------- PPDs
# The halftone tables match data/hp-halftone.txt.
if $PY scripts/gen-halftone.py --check; then pass "halftone tables are up to date"
else fail "halftone tables are out of date"; fi

if command -v cupstestppd >/dev/null; then
    bad=0
    for f in ppd/*.ppd; do
        if ! cupstestppd -q -I filters -W translations "$f" > "$OUT/cupstestppd.txt" 2>&1; then
            fail "cupstestppd $(basename "$f")"; sed 's/^/   /' "$OUT/cupstestppd.txt" | head -20; bad=1
        fi
    done
    [ $bad = 0 ] && pass "cupstestppd: all $(ls ppd/*.ppd | wc -l | tr -d ' ') PPDs"
fi

echo
if [ $FAILS -ne 0 ]; then
    echo "$FAILS test(s) failed"
    exit 1
fi
echo "All tests passed"
