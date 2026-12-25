#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The Swift programs must do exactly what the C ones do.  Runs both on the
# same input for every printer file and a set of options, and compares the
# output byte for byte.  Needs macOS (libcups, cupsfilter) and both builds:
#   make all && swift build -c release
# SWIFT_BIN picks the folder with the Swift programs.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
B=$ROOT/build
S=${SWIFT_BIN:-$(swift build -c release --show-bin-path)}
OUT=$B/swift-vs-c
rm -rf "$OUT"; mkdir -p "$OUT"
PY="python3 -I"
FAILS=0; PASSES=0
pass() { PASSES=$((PASSES + 1)); }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

for t in rastertohpjbig arm2hpdl hpjbig-wifi hpjbig-firmwared; do
    [ -x "$S/$t" ] || { echo "missing $S/$t"; exit 1; }
done
[ -x "$B/pbmtoraster" ] || cc -O2 -w -o "$B/pbmtoraster" tests/pbmtoraster.c -lcups

# ------------------------------------------------------------ rasters
# 1-bit patterns at 1200x600 (what the golden tests use) ...
R=$OUT/rasters; mkdir -p "$R"
while read -r name ptw pth; do
    pxw=$(( ptw * 1200 / 72 )); pxh=$(( pth * 600 / 72 ))
    $PY tests/make-pattern.py "$pxw" "$pxh" 2 > "$R/$name.pbm"
    "$B/pbmtoraster" 1200 600 "$ptw" "$pth" "$name" < "$R/$name.pbm" > "$R/pattern-$name.ras"
    rm -f "$R/$name.pbm"
done <<EOF2
Letter 612 792
A4 595 842
Legal 612 1008
EnvDL 312 624
EOF2
# ... and what macOS makes from PDFs for our printer files: 8-bit gray with
# halftoning, the photo-like gray steps included.
$PY tests/make-oracle-pdf.py 612 792 "$OUT/oracle-letter.pdf"
$PY tests/make-oracle-pdf.py 595 842 "$OUT/oracle-a4.pdf"
for proto in zjs xqx; do
    ppd=$(grep -l "hpjbigProtocol: \"$proto\"" ppd/*.ppd | head -1)
    cupsfilter -p "$ppd" -m application/vnd.cups-raster -o media=Letter "$OUT/oracle-letter.pdf" \
        > "$R/gray-letter-$proto.ras" 2>/dev/null || fail "cupsfilter letter $proto"
    cupsfilter -p "$ppd" -m application/vnd.cups-raster -o media=A4 "$OUT/oracle-a4.pdf" \
        > "$R/gray-a4-$proto.ras" 2>/dev/null || fail "cupsfilter a4 $proto"
    cupsfilter -p "$ppd" -m application/vnd.cups-raster -o media=Letter tests/testpage.pdf \
        > "$R/testpage-$proto.ras" 2>/dev/null || fail "cupsfilter testpage $proto"
done
ls -l "$R"

# ------------------------------------------------------------ the filter
OPTS=(
    ""
    "HPEconoMode=True HPDensity=5"
    "HPDensity=1 MediaType=Heavy InputSlot=Manual"
    "HPHalftone=Threshold MediaType=Envelope"
    "HPHalftone=Diffusion"
)
run_filter() {   # bin ppd opts raster out
    HPJBIG_ASSUME_FIRMWARE=1 HPJBIG_FIXED_DATETIME=20260101000000 PPD=$2 \
        "$1" 1 test test 1 "$3" "$4" > "$5" 2> "$5.log" < /dev/null
    echo "exit $?" >> "$5.log"
}
n=0
for f in ppd/*.ppd; do
    model=$(basename "$f" .ppd)
    sed "s|/Library/Printers/hpjbig/filter/rastertohpjbig|/x|" "$f" > "$OUT/cur.ppd"
    proto=$(sed -n 's/^\*hpjbigProtocol: *"\(.*\)".*/\1/p' "$f")
    fam=zjs; [ "$proto" = xqx ] && fam=xqx
    # Every page and option set for one printer of each kind (the P1102w and
    # P1005 among them); the first page with default options for the rest.
    case "$model" in
        HP-LaserJet-Pro-P1102w|HP-LaserJet-P1005|HP-LaserJet-1022|HP-LaserJet-Pro-M1132|HP-LaserJet-Pro-P1606dn)
            rasters=("$R"/pattern-*.ras "$R"/gray-*-$fam.ras "$R"/testpage-$fam.ras); opts=("${OPTS[@]}") ;;
        *)  rasters=("$R"/pattern-Letter.ras "$R"/gray-letter-$fam.ras); opts=("") ;;
    esac
    for ras in "${rasters[@]}"; do
        for o in "${opts[@]}"; do
            n=$((n + 1))
            t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
            run_filter "$B/rastertohpjbig" "$OUT/cur.ppd" "$o" "$ras" "$OUT/c.out"
            t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
            run_filter "$S/rastertohpjbig" "$OUT/cur.ppd" "$o" "$ras" "$OUT/s.out"
            t2=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
            if [ "$n" -le 3 ] || [ $((n % 50)) -eq 0 ]; then
                echo "   time $model $(basename "$ras" .ras) [$o]: C $(echo "$t1 - $t0" | bc) s, Swift $(echo "$t2 - $t1" | bc) s"
            fi
            what="$model $(basename "$ras" .ras) [$o]"
            if ! cmp -s "$OUT/c.out" "$OUT/s.out"; then
                fail "filter output differs: $what ($(wc -c < "$OUT/c.out") vs $(wc -c < "$OUT/s.out") bytes, first at $(cmp "$OUT/c.out" "$OUT/s.out" 2>&1 | head -1))"
                tail -3 "$OUT/s.out.log"
            elif [ "$(tail -1 "$OUT/c.out.log")" != "$(tail -1 "$OUT/s.out.log")" ]; then
                fail "filter exit status differs: $what"
            else
                pass
            fi
        done
    done
done
echo "== filter: $n runs over $(ls ppd/*.ppd | wc -l | tr -d ' ') printer files"

# The same with job options that pick the language, no printer file.
for p in zjs zjs1 xqx; do
    for ras in "$R"/pattern-Letter.ras "$R"/gray-letter-zjs.ras; do
        HPJBIG_FIXED_DATETIME=20260101000000 "$B/rastertohpjbig" 1 t t 1 "hpjbig-protocol=$p" "$ras" > "$OUT/c.out" 2>/dev/null
        HPJBIG_FIXED_DATETIME=20260101000000 "$S/rastertohpjbig" 1 t t 1 "hpjbig-protocol=$p" "$ras" > "$OUT/s.out" 2>/dev/null
        cmp -s "$OUT/c.out" "$OUT/s.out" && pass || fail "filter, hpjbig-protocol=$p $(basename "$ras")"
    done
done

# Bad input: both must fail and write no pages.
head -c 20000 "$R/pattern-Letter.ras" > "$OUT/short.ras"
printf 'not a raster' > "$OUT/junk.ras"
for bad in short junk; do
    "$B/rastertohpjbig" 1 t t 1 "" "$OUT/$bad.ras" > /dev/null 2>&1; c=$?
    "$S/rastertohpjbig" 1 t t 1 "" "$OUT/$bad.ras" > /dev/null 2>&1; s=$?
    [ "$c" = "$s" ] && pass || fail "filter exit on $bad input: C $c, Swift $s"
done
[ "$("$S/rastertohpjbig" --version)" != "" ] && pass || fail "filter --version"

# ------------------------------------------------------------ arm2hpdl
A=$OUT/arm; mkdir -p "$A"
$PY - "$A" <<'PYEOF'
import os, random, sys
d = sys.argv[1]
random.seed(7)
def rnd(n): return bytes(random.getrandbits(8) for _ in range(n))
open(os.path.join(d, "elf.img"), "wb").write(b"\x7fELF" + rnd(200000))
open(os.path.join(d, "elf-small.img"), "wb").write(b"\x7fELF" + rnd(2))
open(os.path.join(d, "elf-odd.img"), "wb").write(b"\x7fELF" + rnd(201))
open(os.path.join(d, "acl.acl"), "wb").write(b"20" + rnd(5000))
open(os.path.join(d, "hp.dl"), "wb").write(b"\xbe\xefAB" + rnd(3000))
open(os.path.join(d, "junk.bin"), "wb").write(b"junk" + rnd(100))
open(os.path.join(d, "tiny.bin"), "wb").write(b"\x7fE")
PYEOF
for f in "$A"/*; do
    "$B/arm2hpdl" "$f" > "$OUT/c.dl" 2>/dev/null; c=$?
    "$S/arm2hpdl" "$f" > "$OUT/s.dl" 2>/dev/null; s=$?
    if [ "$c" != "$s" ]; then fail "arm2hpdl exit on $(basename "$f"): C $c, Swift $s"
    elif [ "$c" = 0 ] && ! cmp -s "$OUT/c.dl" "$OUT/s.dl"; then fail "arm2hpdl output on $(basename "$f")"
    else pass; fi
done

# ------------------------------------------------------------ hpjbig-wifi
if WIFI_BIN=$S/hpjbig-wifi PORT=18181 ./tests/wifi-test.sh > "$OUT/wifi.txt" 2>&1; then
    pass
else
    fail "Wi-Fi tests against the Swift hpjbig-wifi"; cat "$OUT/wifi.txt"
fi
"$B/hpjbig-wifi" list > "$OUT/c.list" 2>&1; c=$?
"$S/hpjbig-wifi" list > "$OUT/s.list" 2>&1; s=$?
{ [ "$c" = "$s" ] && cmp -s "$OUT/c.list" "$OUT/s.list"; } && pass || fail "hpjbig-wifi list: C $c, Swift $s"
"$B/hpjbig-wifi" frob > /dev/null 2>&1; c=$?
"$S/hpjbig-wifi" frob > /dev/null 2>&1; s=$?
[ "$c" = "$s" ] && pass || fail "hpjbig-wifi usage exit: C $c, Swift $s"

# ------------------------------------------------------------ hpjbig-firmwared
"$B/hpjbig-firmwared" --scan 2>&1 | sed 's/^[0-9-]* [0-9:]* //' > "$OUT/c.fw"
"$S/hpjbig-firmwared" --scan 2>&1 | sed 's/^[0-9-]* [0-9:]* //' > "$OUT/s.fw"
cmp -s "$OUT/c.fw" "$OUT/s.fw" && pass || { fail "hpjbig-firmwared --scan"; cat "$OUT/c.fw" "$OUT/s.fw"; }
"$S/hpjbig-firmwared" --bogus > /dev/null 2>&1; [ $? = 2 ] && pass || fail "hpjbig-firmwared usage exit"

echo "== $PASSES passed, $FAILS failed"
[ "$FAILS" = 0 ]
