#!/bin/bash
# End-to-end test on a Mac with the installer applied: add a real CUPS
# queue for each PPD that prints to a fake network printer on
# 127.0.0.1:9100, print tests/testpage.pdf, and check what arrived.
# This runs our filter exactly as macOS does: launched by cupsd, inside
# the CUPS sandbox, after Apple's own PDF-to-raster filter.
# Needs sudo.  Used by CI; not meant for your own Mac.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
B=$ROOT/build
OUT=${OUT:-$B/queue-out}
rm -rf "$OUT"; mkdir -p "$OUT"
PPDDIR=/Library/Printers/PPDs/Contents/Resources
FAILS=0
sudo cupsctl --debug-logging || true

while read -r model proto ulx uly; do
    q=hpjbig_${model//-/_}
    cap=$OUT/$model.cap
    : > "$cap"
    python3 -I tests/listen.py 9100 "$cap" 240 &
    lpid=$!
    sleep 1
    gzip -dc "$PPDDIR/hpjbig-$model.ppd.gz" > "$OUT/$model.ppd"
    # cupsfilter with the installed, root-owned filter: the whole macOS
    # chain from PDF to printer data, without cupsd.
    full=$OUT/$model.full.$proto
    if HPJBIG_ASSUME_FIRMWARE=1 cupsfilter -p "$OUT/$model.ppd" -m printer/foo tests/testpage.pdf \
            > "$full" 2> "$full.log" && [ "$(head -c 9 "$full" | tail -c 8)" = "%-12345X" ]; then
        rm -f "$OUT/$model-full"*
        "$B/${proto}decode" -d "$OUT/$model-full" < "$full" > /dev/null 2>&1 || true
        if python3 -I tests/check-page.py "$(ls "$OUT/$model-full"* | sort | head -1)" 1 "$ulx" "$uly"; then
            echo "PASS: $model full cupsfilter chain ($(wc -c < "$full" | tr -d ' ') bytes)"
        else
            echo "FAIL: $model full cupsfilter chain output check"; FAILS=$((FAILS + 1))
        fi
    else
        echo "FAIL: $model full cupsfilter chain"; FAILS=$((FAILS + 1))
        cupsfilter --list-filters -p "$OUT/$model.ppd" -m printer/foo tests/testpage.pdf 2>&1 | sed 's/^/  filters: /' || true
        grep -vE '^DEBUG2' "$full.log" | head -30 || true
    fi
    sudo lpadmin -p "$q" -E -v socket://127.0.0.1:9100 -P "$OUT/$model.ppd"
    sudo cupsenable "$q"
    lp -d "$q" -t "hpjbig test" tests/testpage.pdf
    # wait for the job to leave the queue
    for i in $(seq 1 180); do
        [ -z "$(lpstat -o "$q" 2>/dev/null)" ] && break
        sleep 1
    done
    sleep 3
    kill $lpid 2>/dev/null || true
    wait $lpid 2>/dev/null || true
    lpstat -l -p "$q" || true
    size=$(wc -c < "$cap" | tr -d ' ')
    echo "== $model: printer received $size bytes"
    rm -f "$OUT/$model-dec"*
    "$B/${proto}decode" -d "$OUT/$model-dec" < "$cap" > "$OUT/$model.decoded.txt" 2>&1 || true
    pages=( $(ls "$OUT/$model-dec"* 2>/dev/null | sort) )
    ok=1
    if [ "${#pages[@]}" -ne 2 ]; then
        echo "expected 2 pages, decoded ${#pages[@]}"; ok=0
    else
        for i in 1 2; do
            python3 -I tests/check-page.py "${pages[$((i-1))]}" "$i" "$ulx" "$uly" || ok=0
        done
    fi
    if [ $ok = 1 ]; then
        echo "PASS: $model printed through cupsd"
    else
        echo "FAIL: $model through cupsd"; FAILS=$((FAILS + 1))
        sudo grep -E "hpjbig|rastertohpjbig|\\[Job" /var/log/cups/error_log | tail -80 || true
    fi
    sudo lpadmin -x "$q"
done <<'LIST'
HP-LaserJet-Pro-P1102w zjs 192 96
HP-LaserJet-P1005 xqx 176 84
LIST

exit $FAILS
