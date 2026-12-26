#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Conformance test against HP's own drivers.
#
# Runs on an Intel Mac (GitHub's macos-15-intel runner), where HP's original
# x86_64 CUPS filters from Apple's last "HP Printer Drivers" package (5.1.1)
# still run natively.  For each of our printer files that has an HP
# counterpart, the same test pages are turned into a CUPS raster with HP's
# printer file (as macOS would for HP's driver), then printed to a file by
# HP's filter and by ours.  Both streams are decoded and compared by
# tests/oracle-compare.py: the settings each page carries, the page geometry,
# and the printed dots.
#
# HP's package is downloaded from Apple at run time, checked for Apple's
# signature and copied into /Library/Printers/hp on the (throwaway) runner.
# Nothing from it is committed or uploaded; only text reports are kept.
#
# Usage: tests/hp-oracle.sh [MODEL...]     (default: every printer file)
# Env:   HP_DMG=path  use an already downloaded package
#        OUT=dir      where reports go (default build/oracle)
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
B=$ROOT/build
OUT=${OUT:-$B/oracle}
rm -rf "$OUT"; mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
WORK=$(mktemp -d /tmp/hp-oracle.XXXXXX)
MNT=$WORK/mnt
trap 'hdiutil detach -quiet "$MNT" 2>/dev/null || true; rm -rf "$WORK"' EXIT
PY="python3 -I"
log() { echo "== $*"; }

[ "$(uname -m)" = x86_64 ] || log "warning: not an Intel Mac ($(uname -m)); HP's filters need Intel or Rosetta"
make all decoders swift SWIFT_ARCHS= >/dev/null || exit 1
FILTER=${FILTER:-$B/swift/rastertohpjbig}
export HPJBIG_LIBEXEC=$B HPJBIG_MARGINS=$B/foo2zjs-margins.txt

# ------------------------------------------------------------ HP's package
URL=$(sed -n 's/^DMG_URL="\(.*\)"$/\1/p' scripts/hpjbig-get-firmware)
DMG=${HP_DMG:-$WORK/hp.dmg}
if [ ! -f "$DMG" ]; then
    log "downloading $URL"
    curl -fL --retry 3 -sS -o "$DMG" "$URL" || exit 1
fi
mkdir -p "$MNT"
hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$DMG" || exit 1
PKG=$(find "$MNT" -maxdepth 2 -name '*.pkg' | head -1)
if ! pkgutil --check-signature "$PKG" 2>&1 | grep -q "Status: signed Apple Software"; then
    echo "HP package is not signed by Apple; stopping"; exit 1
fi
# The unpacked package can be kept between runs (HP_EXPANDED=dir).
X=${HP_EXPANDED:-$WORK/x}
if [ ! -d "$X" ]; then
    pkgutil --expand-full "$PKG" "$X" >/dev/null || exit 1
fi
hdiutil detach -quiet "$MNT"

# Copy HP's printer folder into place (what the installer would put in
# /Library/Printers/hp), so the filters find their resources.
HPDIR=$(find "$X" -type d -path '*/Payload/Library/Printers/hp' | head -1)
[ -n "$HPDIR" ] || { echo "no Library/Printers/hp in the package"; exit 1; }
if [ ! -f /Library/Printers/hp/.hp-oracle ]; then
    sudo mkdir -p /Library/Printers/hp
    sudo ditto "$HPDIR" /Library/Printers/hp
    sudo touch /Library/Printers/hp/.hp-oracle
fi
log "HP filters:"; ls -l /Library/Printers/hp/filter 2>/dev/null | head -20

# HP's laser printer files, with the products each covers.
: > "$WORK/hp-ppds.tsv"
find "$X" -type f -path '*PPDs*' -print0 | while IFS= read -r -d '' p; do
    txt=$({ gzip -dc "$p" 2>/dev/null || cat "$p"; })
    flt=$(sed -n 's/^\*cupsFilter2\{0,1\}: *"application\/vnd.cups-raster [0-9]* \([^"]*\)".*/\1/p' <<<"$txt" | head -1)
    case "$flt" in *rastertozjs*|*rasterToHPZJS*) ;; *) continue ;; esac
    plain=$WORK/ppd/$(basename "$p" .gz)
    mkdir -p "$WORK/ppd"
    printf '%s\n' "$txt" > "$plain"
    sed -n 's/^\*Product: *"(\(.*\))".*/\1/p' <<<"$txt" | while IFS= read -r prod; do
        printf '%s\t%s\t%s\n' "$prod" "$plain" "$flt" >> "$WORK/hp-ppds.tsv"
    done
done
log "HP laser printer files: $(cut -f2 "$WORK/hp-ppds.tsv" | sort -u | wc -l | tr -d ' ')"

# ------------------------------------------------------------ test pages
$PY tests/make-oracle-pdf.py 612 792 "$WORK/oracle-letter.pdf"
$PY tests/make-oracle-pdf.py 595 842 "$WORK/oracle-a4.pdf"
# name  pdf  media  extra filter options
# ORACLE_CASES picks some of them (default: all three).
: > "$WORK/cases.txt"
for c in ${ORACLE_CASES:-letter a4 testpage}; do
    case $c in
    letter) echo "letter $WORK/oracle-letter.pdf Letter" ;;
    a4) echo "a4 $WORK/oracle-a4.pdf A4" ;;
    testpage) echo "testpage $ROOT/tests/testpage.pdf Letter" ;;
    # A page of flat grays, one patch per ink level (tests/make-probe-raster.py),
    # to measure each driver's tone curve and halftone pattern.
    probe) echo "probe $WORK/oracle-letter.pdf Letter" ;;
    esac >> "$WORK/cases.txt"
done

models=("$@")
if [ ${#models[@]} = 0 ]; then
    for p in ppd/*.ppd; do models+=("$(basename "$p" .ppd)"); done
fi

SUMMARY=$OUT/summary.txt
: > "$SUMMARY"

pdf_pages() {   # number of pages in a PDF we made or ship
    $PY - "$1" <<'PYEOF'
import re, sys
d = open(sys.argv[1], "rb").read()
print(len(re.findall(rb"/Type\s*/Page(?![a-zA-Z])", d)) or 1)
PYEOF
}

page_done() {   # has the stream in $1 finished its first page?
    local dd; dd=$(mktemp -d "$WORK/pd.XXXXXX")
    if LC_ALL=C grep -a -q ',XQX' "$1"; then
        (cd "$dd" && perl -e 'alarm shift; exec @ARGV' 10 "$B/xqxdecode" -d "$dd/x" < "$1" 2>/dev/null) | grep -q 'XQX_END_PAGE'
    else
        (cd "$dd" && perl -e 'alarm shift; exec @ARGV' 10 "$B/zjsdecode" -d "$dd/x" < "$1" 2>/dev/null) | grep -q 'ZJT_END_PAGE'
    fi
    local r=$?
    rm -r "${dd:?}"
    return $r
}

# One model: writes its report lines to $OUT/$model/log.txt and its summary
# lines to $OUT/$model/summary.txt.  Each model has its own work folder, so
# several can run at once.
run_model() {
    local model=$1 W=$WORK/m-$1
    mkdir -p "$W" "$OUT/$model"
    local ours=ppd/$model.ppd hp_ppd= hp_flt= line prod
    while IFS= read -r prod; do
        line=$(awk -F'\t' -v p="$prod" '$1 == p { print; exit }' "$WORK/hp-ppds.tsv")
        if [ -n "$line" ]; then
            hp_ppd=$(cut -f2 <<<"$line"); hp_flt=$(cut -f3 <<<"$line"); break
        fi
    done < <(sed -n 's/^\*Product: *"(\(.*\))".*/\1/p' "$ours")
    if [ -z "$hp_ppd" ]; then
        echo "$model: no HP printer file names this model"; return
    fi
    case "$hp_flt" in /*) ;; *) hp_flt=/usr/libexec/cups/filter/$hp_flt ;; esac
    if [ ! -x "$hp_flt" ]; then
        echo "$model: HP filter $hp_flt is missing"; return
    fi
    sed "s|/Library/Printers/hpjbig/filter/rastertohpjbig|$FILTER|" "$ours" > "$W/ours.ppd"
    local case pdf media pages p name d t0 who magic wd range hp_pid last still sz limit
    while read -r case pdf media; do
        # HP's rasterToHPZJS (P1005, 1022 and the like) is slow (about a
        # minute a page), then waits for a printer that isn't there, and
        # ends the job cleanly on SIGALRM.  So it gets one page per job,
        # stopped when the page is written or after HP_PAGE_TIMEOUT
        # seconds.  The other filter prints whole documents.
        pages=all
        case "$hp_flt" in *rasterToHPZJS*) pages=$(seq 1 "$(pdf_pages "$pdf")") ;; esac
        if [ "$case" = probe ]; then
            case "$hp_flt" in *rasterToHPZJS*) pages=1 ;; esac
        fi
        for p in $pages; do
            name=$case; [ "$p" = all ] || name=$case-p$p
            d=$OUT/$model/$name; mkdir -p "$d"
            echo "HP printer file: $(basename "$hp_ppd"), filter $hp_flt" > "$d/info.txt"
            range=page-ranges=1-9999; [ "$p" = all ] || range=page-ranges=$p
            if ! cupsfilter -p "$hp_ppd" -m application/vnd.cups-raster -o "media=$media" -o "$range" "$pdf" \
                    < /dev/null > "$W/in.ras" 2> "$d/raster.log"; then
                echo "$model $name: could not make a raster with HP's printer file"; continue
            fi
            if [ "$case" = probe ]; then
                $PY tests/make-probe-raster.py "$W/in.ras" "$W/probe.ras" "$W/probe.json" >> "$d/raster.log" 2>&1 \
                    || { echo "$model $name: could not make the probe page: $(tail -1 "$d/raster.log")"; continue; }
                mv "$W/probe.ras" "$W/in.ras"
            fi
            if [ "$p" != all ]; then
                # rasterToHPZJS never finishes the last page of a job when no
                # printer answers (it hangs while sending it), but the pages
                # before it come out.  So repeat the page: the copy is the one
                # that hangs, and the filter is stopped once the real page has
                # ended.  The raster is a 4-byte sync word, then the page.
                cp "$W/in.ras" "$W/hp-in.ras"
                tail -c +5 "$W/in.ras" >> "$W/hp-in.ras"
            else
                cp "$W/in.ras" "$W/hp-in.ras"
            fi
            # HP's filter.  No printer is attached: give it no back channel
            # (fd 3, the CUPS back channel, is closed: with it open, the
            # filter asks for supplies and waits for an answer forever),
            # and a file device so it does not send firmware or ask for status.
            # With one page per job, once its page has ended (the decoder sees
            # the end of the page) and the file has stopped growing for
            # HP_IDLE seconds, the filter is only
            # waiting for a printer, so it gets SIGALRM, which it handles by
            # ending the job cleanly (as a time limit does).
            t0=$(date +%s)
            limit=${HP_TIMEOUT:-900}; [ "$p" = all ] || limit=${HP_PAGE_TIMEOUT:-240}
            perl -e 'alarm shift; exec @ARGV' "$limit" \
            env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin PPD="$hp_ppd" DEVICE_URI=file:///dev/null \
                CONTENT_TYPE=application/vnd.cups-raster FINAL_CONTENT_TYPE=printer/hp \
                PRINTER=oracle TMPDIR="$W" LANG=en_US.UTF-8 \
                "$hp_flt" 1 oracle oracle 1 "media=$media" "$W/hp-in.ras" \
                > "$W/hp.out" 2> "$d/hp-filter.log" < /dev/null 3>&- &
            hp_pid=$!
            if [ "$p" != all ]; then
                last=-1; still=0
                while kill -0 "$hp_pid" 2>/dev/null; do
                    sleep 2
                    sz=$(wc -c < "$W/hp.out" | tr -d ' ')
                    if [ "$sz" = "$last" ] && [ "$sz" -gt 0 ] && page_done "$W/hp.out"; then
                        still=$((still + 2))
                        if [ "$still" -ge "${HP_IDLE:-20}" ]; then
                            echo "oracle: output idle for ${still} s, sending SIGALRM" >> "$d/hp-filter.log"
                            kill -ALRM "$hp_pid" 2>/dev/null; break
                        fi
                    else
                        still=0; last=$sz
                    fi
                done
            fi
            wait "$hp_pid"
            echo "exit $?, $(( $(date +%s) - t0 )) s" >> "$d/hp-filter.log"
            echo "   $(date +%H:%M:%S) $model $name: HP $(tail -1 "$d/hp-filter.log"), $(wc -c < "$W/hp.out" | tr -d ' ') bytes" >&3
            if [ -n "${ORACLE_VERBOSE:-}" ]; then
                echo "-- HP filter log ($model $name):"; head -8 "$d/hp-filter.log"; echo ...; tail -12 "$d/hp-filter.log"
                echo "-- raster log:"; tail -5 "$d/raster.log"
                ls -l "$W/in.ras" "$W/hp.out"
            fi
            HPJBIG_ASSUME_FIRMWARE=1 HPJBIG_FIXED_DATETIME=20260101000000 PPD=$W/ours.ppd \
                "$FILTER" 1 oracle oracle 1 "media=$media" "$W/in.ras" < /dev/null \
                > "$W/ours.out" 2> "$d/ours-filter.log" 3>&-
            rm -rf "$W/dec"; mkdir -p "$W/dec"
            for who in hp ours; do
                # HP may use another language than its filter's name says;
                # pick the decoder from the stream itself.
                magic=$(LC_ALL=C grep -a -o -m1 -E 'JZJZ|,XQX' "$W/$who.out" | head -1)
                wd=zjsdecode; [ "$magic" = ",XQX" ] && wd=xqxdecode
                t1=$(date +%s)
                (cd "$W/dec" && perl -e 'alarm shift; exec @ARGV' 300 "$B/$wd" -d "$W/dec/$who" \
                    < "$W/$who.out" > "$d/$who.decoded.txt" 2>&1) || echo "decoder exit $?" >> "$d/$who.decoded.txt"
                echo "decoder time $(( $(date +%s) - t1 )) s" >> "$d/$who.decoded.txt"
                if [ -n "${ORACLE_VERBOSE:-}" ]; then
                    echo "-- $who stream start ($(wc -c < "$W/$who.out" | tr -d ' ') bytes, magic '$magic'):"
                    xxd -l 320 "$W/$who.out"
                    echo "-- $who decoded ($wd):"; head -60 "$d/$who.decoded.txt"; echo ...
                    tail -25 "$d/$who.decoded.txt"; ls -l "$W/dec"
                fi
                echo "$(wc -c < "$W/$who.out" | tr -d ' ') bytes, $wd" > "$d/$who.size"
            done
            $PY tests/oracle-compare.py "$d" "$W/dec" > "$d/compare.txt" 2>&1
            if [ "$case" = probe ]; then
                set --
                for who in hp ours; do
                    img=$(ls "$W/dec/$who"-01-*.p?m 2>/dev/null | head -1)
                    vb=$(grep -m1 -E 'VIDEO_BPP' "$d/$who.decoded.txt" | sed 's/.*, \([0-9]*\) (0x.*/\1/')
                    [ -n "$img" ] && set -- "$@" "$model-$who" "$img" "${vb:-2}"
                done
                [ $# -gt 0 ] && $PY tests/halftone-probe.py "$W/probe.json" "$@" > "$d/probe.txt" 2>&1
                sed "s/^/    /" "$d/probe.txt" 2>/dev/null
            fi
            echo "$model $name: $(head -1 "$d/compare.txt")"
            echo "    HP filter: $(tail -1 "$d/hp-filter.log"); HP stream $(cat "$d/hp.size"), ours $(cat "$d/ours.size")"
            sed 1d "$d/compare.txt" | sed 's/^/    /'
        done
    done < "$WORK/cases.txt"
}

# ORACLE_JOBS models at a time (HP's slow filter mostly waits, so this is
# much faster than one by one).
exec 3>&2   # progress lines from the models, as they happen
JOBS=${ORACLE_JOBS:-1}
running=0
for model in "${models[@]}"; do
    run_model "$model" > "$OUT/$model.log" 2>&1 &
    running=$((running + 1))
    if [ "$running" -ge "$JOBS" ]; then wait; running=0; fi   # bash 3.2: no wait -n
done
wait
for model in "${models[@]}"; do
    cat "$OUT/$model.log"
    grep -E "^$model[ :]" "$OUT/$model.log" >> "$SUMMARY"
done
log "summary"
cat "$SUMMARY"
