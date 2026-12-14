#!/bin/bash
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
WORK=$(mktemp -d /tmp/hp-oracle.XXXXXX)
MNT=$WORK/mnt
trap 'hdiutil detach -quiet "$MNT" 2>/dev/null || true; rm -rf "$WORK"' EXIT
PY="python3 -I"
log() { echo "== $*"; }

[ "$(uname -m)" = x86_64 ] || log "warning: not an Intel Mac ($(uname -m)); HP's filters need Intel or Rosetta"
make all decoders >/dev/null || exit 1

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
    esac >> "$WORK/cases.txt"
done

models=("$@")
if [ ${#models[@]} = 0 ]; then
    for p in ppd/*.ppd; do models+=("$(basename "$p" .ppd)"); done
fi

SUMMARY=$OUT/summary.txt
: > "$SUMMARY"
for model in "${models[@]}"; do
    ours=ppd/$model.ppd
    proto=$(sed -n 's/^\*hpjbigProtocol: *"\(.*\)".*/\1/p' "$ours")
    hp_ppd=; hp_flt=
    while IFS= read -r prod; do
        line=$(awk -F'\t' -v p="$prod" '$1 == p { print; exit }' "$WORK/hp-ppds.tsv")
        if [ -n "$line" ]; then
            hp_ppd=$(cut -f2 <<<"$line"); hp_flt=$(cut -f3 <<<"$line"); break
        fi
    done < <(sed -n 's/^\*Product: *"(\(.*\))".*/\1/p' "$ours")
    if [ -z "$hp_ppd" ]; then
        echo "$model: no HP printer file names this model" | tee -a "$SUMMARY"
        continue
    fi
    case "$hp_flt" in /*) ;; *) hp_flt=/usr/libexec/cups/filter/$hp_flt ;; esac
    if [ ! -x "$hp_flt" ]; then
        echo "$model: HP filter $hp_flt is missing" | tee -a "$SUMMARY"
        continue
    fi
    dec=zjsdecode; [ "$proto" = xqx ] && dec=xqxdecode
    sed "s|/Library/Printers/hpjbig/filter/rastertohpjbig|$B/rastertohpjbig|" "$ours" > "$WORK/ours.ppd"
    while read -r case pdf media; do
        d=$OUT/$model/$case; mkdir -p "$d"
        echo "HP printer file: $(basename "$hp_ppd"), filter $hp_flt" > "$d/info.txt"
        if ! cupsfilter -p "$hp_ppd" -m application/vnd.cups-raster -o "media=$media" "$pdf" < /dev/null \
                > "$WORK/in.ras" 2> "$d/raster.log"; then
            echo "$model $case: could not make a raster with HP's printer file" | tee -a "$SUMMARY"
            continue
        fi
        # HP's filter.  No printer is attached: give it no back channel, and a
        # file device so it does not try to send firmware or ask for status.
        t0=$(date +%s)
        perl -e 'alarm shift; exec @ARGV' ${HP_TIMEOUT:-60} \
        env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin PPD="$hp_ppd" DEVICE_URI=file:///dev/null \
            CONTENT_TYPE=application/vnd.cups-raster FINAL_CONTENT_TYPE=printer/hp \
            PRINTER=oracle TMPDIR="$WORK" LANG=en_US.UTF-8 \
            "$hp_flt" 1 oracle oracle 1 "media=$media" "$WORK/in.ras" \
            > "$WORK/hp.out" 2> "$d/hp-filter.log" < /dev/null
        echo "exit $?, $(( $(date +%s) - t0 )) s" >> "$d/hp-filter.log"
        if [ -n "${ORACLE_VERBOSE:-}" ]; then
            echo "-- HP filter log ($model $case):"; head -8 "$d/hp-filter.log"; echo ...; tail -12 "$d/hp-filter.log"
            echo "-- raster log:"; tail -5 "$d/raster.log"
            ls -l "$WORK/in.ras" "$WORK/hp.out"
        fi
        HPJBIG_ASSUME_FIRMWARE=1 HPJBIG_FIXED_DATETIME=20260101000000 PPD=$WORK/ours.ppd \
            "$B/rastertohpjbig" 1 oracle oracle 1 "media=$media" "$WORK/in.ras" < /dev/null \
            > "$WORK/ours.out" 2> "$d/ours-filter.log"
        rm -rf "$WORK/dec"; mkdir -p "$WORK/dec"
        for who in hp ours; do
            # HP may use the other language than the PPD's family name says;
            # pick the decoder from the stream itself.
            magic=$(LC_ALL=C grep -a -o -m1 -E 'JZJZ|,XQX' "$WORK/$who.out" | head -1)
            wd=zjsdecode; [ "$magic" = ",XQX" ] && wd=xqxdecode
            perl -e 'alarm shift; exec @ARGV' 60 "$B/$wd" -d "$WORK/dec/$who" \
                < "$WORK/$who.out" > "$d/$who.decoded.txt" 2>&1 || echo "decoder exit $?" >> "$d/$who.decoded.txt"
            if [ -n "${ORACLE_VERBOSE:-}" ]; then
                echo "-- $who stream start ($(wc -c < "$WORK/$who.out" | tr -d ' ') bytes, magic '$magic'):"
                xxd -l 320 "$WORK/$who.out"
                echo "-- $who decoded ($wd):"; head -45 "$d/$who.decoded.txt"
            fi
            echo "$(wc -c < "$WORK/$who.out" | tr -d ' ') bytes, $wd" > "$d/$who.size"
        done
        $PY tests/oracle-compare.py "$d" "$WORK/dec" > "$d/compare.txt" 2>&1
        echo "$model $case: $(head -1 "$d/compare.txt")" | tee -a "$SUMMARY"
        sed 1d "$d/compare.txt" | sed 's/^/    /' 
    done < "$WORK/cases.txt"
done
log "summary"
cat "$SUMMARY"
