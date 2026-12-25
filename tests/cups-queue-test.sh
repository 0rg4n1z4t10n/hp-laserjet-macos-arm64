#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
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
sudo cupsctl MaxLogSize=0 || true   # keep the whole log: the checks below read it

while read -r model proto ulx uly printer expect; do
    q=hpjbig_${model//-/_}
    cap=$OUT/$model.cap
    : > "$cap"
    python3 -I tests/listen.py 9100 "$cap" 240 $printer &
    lpid=$!
    sleep 1
    gzip -dc "$PPDDIR/hpjbig-$model.ppd.gz" > "$OUT/$model.ppd"
    sudo lpadmin -p "$q" -E -v socket://127.0.0.1:9100 -P "$OUT/$model.ppd"
    sudo cupsenable "$q"
    req=$(lp -d "$q" -t "hpjbig test" tests/testpage.pdf); echo "$req"
    job=${req##*-}; job=${job%% *}
    # wait for the job to leave the queue, noting the alerts CUPS shows
    # for the printer meanwhile (what Print Center shows)
    : > "$OUT/$model.alerts"
    for i in $(seq 1 360); do
        [ -z "$(lpstat -o "$q" 2>/dev/null)" ] && break
        lpstat -l -p "$q" 2>/dev/null | grep -E "Alerts:|^\s+[A-Z]" >> "$OUT/$model.alerts" || true
        sleep 0.5
    done
    sleep 3
    kill $lpid 2>/dev/null || true
    wait $lpid 2>/dev/null || true
    lpstat -l -p "$q" || true
    size=$(wc -c < "$cap" | tr -d ' ')
    echo "== $model: printer received $size bytes"
    rm -f "$OUT/$model-dec"*
    dec=zjsdecode; [ "$proto" = xqx ] && dec=xqxdecode
    "$B/$dec" -d "$OUT/$model-dec" < "$cap" > "$OUT/$model.decoded.txt" 2>&1 || true
    pages=( $(ls "$OUT/$model-dec"* 2>/dev/null | sort) )
    ok=1
    if [ "${#pages[@]}" -ne 2 ]; then
        echo "expected 2 pages, decoded ${#pages[@]}"; ok=0
    else
        for i in 1 2; do
            python3 -I tests/check-page.py "${pages[$((i-1))]}" "$i" "$ulx" "$uly" || ok=0
        done
    fi
    if [ "$printer" = states ]; then
        # The fake printer reported out of paper, cover open, a jam and
        # manual feed before it printed: each must reach CUPS as HP's
        # driver for that model reported it (the reasons in the list
        # below), and be cleared when the printer is ready.
        sort -u "$OUT/$model.alerts" | sed 's/^/   seen: /'
        # this job's lines only (cupsd may have rotated the log meanwhile)
        log=$(sudo cat /var/log/cups/error_log.O /var/log/cups/error_log 2>/dev/null | grep -F "[Job $job]" | grep -E "STATE: [+-]|INFO: " | grep -vE "firmware|Printer: " | tail -40 || true)
        echo "$log"
        for r in ${expect//,/ }; do
            if grep -q "STATE: +$r" <<<"$log" && grep -q "$r" "$OUT/$model.alerts"; then
                echo "PASS: $model showed $r"
            else
                echo "FAIL: $model did not show $r"; ok=0
            fi
        done
        if grep -q "STATE: -.*-error" <<<"$log" && ! lpstat -l -p "$q" | grep -qE "Alerts:.*-error"; then
            echo "PASS: $model cleared the alerts once the printer was ready"
        else
            echo "FAIL: $model left an alert"; lpstat -l -p "$q"; ok=0
        fi
    fi
    if [ $ok = 1 ]; then
        echo "PASS: $model printed through cupsd"
    else
        echo "FAIL: $model through cupsd"; FAILS=$((FAILS + 1))
        sudo grep -E "hpjbig|rastertohpjbig|\\[Job" /var/log/cups/error_log | tail -80 || true
    fi
    sudo lpadmin -x "$q"
done <<'LIST'
HP-LaserJet-Pro-P1102w zjs 192 96 states media-empty-error,cover-open-error,media-jam-error,media-needed-error
HP-LaserJet-P2035 zjs1 192 96
HP-LaserJet-P1005 xqx 176 84 states media-empty-error,cover-open-error,media-jam-error
LIST

exit $FAILS
