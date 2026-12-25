#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# CI only: build hpv1-x86 and run Intel programs with it on Apple silicon:
# small test programs first, then HP's filters from Apple's package.
# Needs sudo (HP's files are installed as macOS would install them).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
B=$ROOT/build/v1-emu
mkdir -p "$B"
"$ROOT/v1/emu/build.sh" || exit 1
otool -l "$B/hpv1-x86" | grep -A4 "segname __PAGEZERO\|segname __TEXT" | grep "segname\|vmaddr\|vmsize" | head -6
cc -arch x86_64 -O1 -o "$B/hello" v1/emu/tests/hello.c || exit 1
cc -arch x86_64 -O1 -fobjc-arc -framework Foundation -o "$B/hello-objc" v1/emu/tests/hello.m || exit 1
cc -arch x86_64 -O1 -o "$B/signals" v1/emu/tests/signals.c || exit 1
cc -arch x86_64 -O1 -o "$B/spawn" v1/emu/tests/spawn.c || exit 1
cc -arch x86_64 -O1 -o "$B/threads" v1/emu/tests/threads.c || exit 1
cc -arch x86_64 -O1 -o "$B/timers" v1/emu/tests/timers.c || exit 1

FAILS=0
# macOS has no timeout(1); an alarm set before exec survives it and kills the program.
limit() { local secs=$1; shift; perl -e 'alarm shift; exec @ARGV or die "exec: $!\n"' "$secs" "$@"; }
run() {     # run NAME TIMEOUT PROGRAM ARGS...: run it under hpv1-x86, keep a trace
    local name=$1 secs=$2; shift 2
    echo "== $name"
    local t0=$SECONDS
    HPV1_X86_STATS=1 limit "$secs" "$B/hpv1-x86" "$@" > "$B/$name.out" 2> "$B/$name.err" < /dev/null
    local rc=$?
    echo "exit $rc in $((SECONDS - t0)) s; stdout:"
    # a traced second run when the first failed (shorter, a trace slows it down a lot)
    : > "$B/$name.trace"
    if [ $rc != 0 ] && [ $rc != 1 ] && [ $rc != 3 ]; then
        local ts=$secs; [ $ts -gt 240 ] && ts=240
        HPV1_X86_TRACE=1 limit "$ts" "$B/hpv1-x86" "$@" > /dev/null 2> "$B/$name.trace" < /dev/null
    fi
    head -c 3000 "$B/$name.out" | LC_ALL=C tr -c '[:print:]\n' '.'; echo
    echo "-- stderr:"; tail -c 3000 "$B/$name.err"; echo
    echo "-- last system calls:"; grep -v "^  " "$B/$name.trace" | tail -25
    if [ $rc -ge 128 ]; then     # the emulator itself crashed: where (macOS's crash report)
        local ips
        ips=$(ls -t "$HOME"/Library/Logs/DiagnosticReports/hpv1-x86*.ips /Library/Logs/DiagnosticReports/hpv1-x86*.ips 2>/dev/null | head -1)
        [ -n "$ips" ] && python3 -I "$ROOT/v1/emu/crash-summary.py" "$ips"
    fi
    echo "-- system calls by name:"; sed -n 's/^hpv1-x86: \([a-z_0-9]*\)(.*/\1/p' "$B/$name.trace" | sort | uniq -c | sort -rn | head -40 | tr '\n' ' '; echo
    return $rc
}

run hello 300 "$B/hello" one two; rc=$?
[ $rc = 3 ] && grep -q "hello from Intel code" "$B/hello.out" && echo "PASS: hello" || { echo "FAIL: hello ($rc)"; FAILS=$((FAILS+1)); }
run hello-objc 300 "$B/hello-objc"; rc=$?
[ $rc = 0 ] && grep -q "item 0" "$B/hello-objc.out" && echo "PASS: hello-objc" || { echo "FAIL: hello-objc ($rc)"; FAILS=$((FAILS+1)); }
limit 60 arch -x86_64 "$B/threads" > "$B/threads-rosetta.txt" 2>&1
run threads 120 "$B/threads"; rc=$?
[ $rc = 0 ] && cmp -s "$B/threads.out" "$B/threads-rosetta.txt" && echo "PASS: threads same as Rosetta" \
    || { echo "FAIL: threads ($rc)"; diff "$B/threads-rosetta.txt" "$B/threads.out"; FAILS=$((FAILS+1)); }
limit 60 arch -x86_64 "$B/timers" > "$B/timers-rosetta.txt" 2>&1
run timers 120 "$B/timers"; rc=$?
[ $rc = 0 ] && cmp -s "$B/timers.out" "$B/timers-rosetta.txt" && echo "PASS: timers same as Rosetta" \
    || { echo "FAIL: timers ($rc)"; diff "$B/timers-rosetta.txt" "$B/timers.out"; FAILS=$((FAILS+1))
         echo "-- timer kevents:"; grep -E "  (change|timer|event) " "$B/timers.trace" | head -30; grep -E "  (change|timer|event) " "$B/timers.trace" | tail -10; }
limit 60 arch -x86_64 "$B/signals" > "$B/signals-rosetta.txt" 2>&1; echo "signals under Rosetta:"; cat "$B/signals-rosetta.txt"
run signals 120 "$B/signals"; rc=$?
[ $rc = 0 ] && cmp -s "$B/signals.out" "$B/signals-rosetta.txt" && echo "PASS: signals same as Rosetta" \
    || { echo "FAIL: signals ($rc)"; diff "$B/signals-rosetta.txt" "$B/signals.out"; FAILS=$((FAILS+1)); }
limit 60 arch -x86_64 "$B/spawn" > "$B/spawn-rosetta.txt" 2>&1; echo "spawn under Rosetta:"; cat "$B/spawn-rosetta.txt"
run spawn 120 "$B/spawn"; rc=$?
[ $rc = 0 ] && cmp -s "$B/spawn.out" "$B/spawn-rosetta.txt" && echo "PASS: spawn same as Rosetta" \
    || { echo "FAIL: spawn ($rc)"; diff "$B/spawn-rosetta.txt" "$B/spawn.out"; FAILS=$((FAILS+1)); }
# a SIGTERM (CUPS cancelling a job) ends the emulated program by that signal
"$B/hpv1-x86" /bin/sleep 30 > /dev/null 2>&1 &
spid=$!; sleep 4; kill -TERM $spid; wait $spid; rc=$?
[ $rc = 143 ] && echo "PASS: SIGTERM ends it as signal 15" || { echo "FAIL: SIGTERM gave exit $rc"; FAILS=$((FAILS+1)); }

if [ -n "${HP_DMG:-}" ]; then
    MNT=$B/mnt; X=$B/hp-x
    rm -rf "$X"; mkdir -p "$MNT"
    hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$HP_DMG" || exit 1
    PKG=$(find "$MNT" -maxdepth 2 -name '*.pkg' | head -1)
    pkgutil --check-signature "$PKG" 2>&1 | grep -q "Status: signed Apple Software" || { echo "HP package not signed by Apple"; exit 1; }
    pkgutil --expand-full "$PKG" "$X" > /dev/null || exit 1
    hdiutil detach -quiet "$MNT"
    P=$(find "$X" -maxdepth 2 -type d -name Payload | head -1)
    sudo ditto "$P/Library/Printers/hp" /Library/Printers/hp
    sudo chown -R root:wheel /Library/Printers/hp && sudo chmod -R go-w /Library/Printers/hp
    # HP's printer files for the P1102w and the P1005, to make a page for each filter
    for f in "$P"/Library/Printers/PPDs/Contents/Resources/*.gz; do
        gzip -dc "$f" > "$B/cand.ppd" 2>/dev/null || continue
        if [ ! -f "$B/p1102w.ppd" ] && grep -q 'P1102w' "$B/cand.ppd" && grep -q rastertozjs "$B/cand.ppd"; then
            cp "$B/cand.ppd" "$B/p1102w.ppd"; echo "P1102w printer file: $(basename "$f")"
        fi
        if [ ! -f "$B/p1005.ppd" ] && grep -q 'P1005' "$B/cand.ppd" && grep -q rasterToHPZJS "$B/cand.ppd"; then
            cp "$B/cand.ppd" "$B/p1005.ppd"; echo "P1005 printer file: $(basename "$f")"
        fi
    done
    rm -f "$B/cand.ppd"
    rm -rf "$B/ppds"; mkdir -p "$B/ppds"; cp "$P"/Library/Printers/PPDs/Contents/Resources/* "$B/ppds/"
    rm -rf "$X"; mkdir -p "$MNT"
    hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$HP_DMG" || exit 1
    PKG=$(find "$MNT" -maxdepth 2 -name '*.pkg' | head -1)
    pkgutil --check-signature "$PKG" 2>&1 | grep -q "Status: signed Apple Software" || { echo "HP package not signed by Apple"; exit 1; }
    pkgutil --expand-full "$PKG" "$X" > /dev/null || exit 1
    hdiutil detach -quiet "$MNT"
    P=$(find "$X" -maxdepth 2 -type d -name Payload | head -1)
    sudo ditto "$P/Library/Printers/hp" /Library/Printers/hp
    sudo chown -R root:wheel /Library/Printers/hp && sudo chmod -R go-w /Library/Printers/hp
    # HP's printer file for the P1102w, to make a page for its filter
    for f in "$P"/Library/Printers/PPDs/Contents/Resources/*.gz; do
        if gzip -dc "$f" | grep -q 'P1102w' && gzip -dc "$f" | grep -q rastertozjs; then
            gzip -dc "$f" > "$B/p1102w.ppd"; echo "P1102w printer file: $(basename "$f")"; break
        fi
    done
    rm -rf "$X"
    ZJS=/Library/Printers/hp/laserjet/hplaserjetzjs.bundle/Contents/MacOS/rasterToHPZJS
    P1100=/Library/Printers/hp/laserjet/p1100_1560_1600series/hpRaster.bundle/Contents/MacOS/rastertozjs
    for f in "$ZJS" "$P1100"; do
        otool -hv -arch x86_64 "$f" | tail -1
        otool -l -arch x86_64 "$f" | grep -A11 -E "cmd LC_DYLD_(INFO|CHAINED)" | grep -E "cmd |rebase_size|bind_size"
        xcrun dyld_info -arch x86_64 -fixups "$f" 2>/dev/null | head -8
    done
    run hp-rasterToHPZJS-usage 300 "$ZJS"
    run hp-rastertozjs-usage 300 "$P1100"

    # A real page for each printer: HP's filter under Rosetta, then in hpv1-x86; the printer
    # data must be the same byte for byte.
    page_test() {   # name filter
        local n=$1 f=$2
        [ -f "$B/$n.ppd" ] || { echo "FAIL: no printer file for $n"; FAILS=$((FAILS+1)); return; }
        cupsfilter -p "$B/$n.ppd" -m application/vnd.cups-raster -o media=Letter -o page-ranges=1 \
            tests/testpage.pdf > "$B/$n.ras" 2> "$B/$n-raster.log" < /dev/null
        ls -l "$B/$n.ras"
        export PPD=$B/$n.ppd DEVICE_URI=file:///dev/null CONTENT_TYPE=application/vnd.cups-raster \
            FINAL_CONTENT_TYPE=printer/hp PRINTER=test
        local t0=$SECONDS
        limit 600 arch -x86_64 "$f" 1 test test 1 media=Letter "$B/$n.ras" \
            > "$B/$n-rosetta.prn" 2> "$B/$n-rosetta.err" < /dev/null 3>&-
        echo "Rosetta: exit $? in $((SECONDS - t0)) s, $(wc -c < "$B/$n-rosetta.prn") bytes"
        run "hp-$n-page" 600 "$f" 1 test test 1 media=Letter "$B/$n.ras"; local rc=$?
        local a b
        a=$(shasum -a 256 < "$B/$n-rosetta.prn"); b=$(shasum -a 256 < "$B/hp-$n-page.out")
        echo "Rosetta $a"; echo "hpv1-x86 $b ($(wc -c < "$B/hp-$n-page.out") bytes)"
        if [ $rc = 0 ] && [ "$a" = "$b" ] && [ -s "$B/$n-rosetta.prn" ]; then echo "PASS: $n page same as Rosetta"
        else
            echo "FAIL: $n page ($rc)"; FAILS=$((FAILS+1))
            cmp "$B/$n-rosetta.prn" "$B/hp-$n-page.out" | head -3
        fi
        unset PPD DEVICE_URI CONTENT_TYPE FINAL_CONTENT_TYPE PRINTER
    }
    page_test p1102w "$P1100"

    # Where an emulated page spends its time on the Mac's side: sample(1) a few seconds in.
    (
        export PPD=$B/p1102w.ppd DEVICE_URI=file:///dev/null CONTENT_TYPE=application/vnd.cups-raster \
            FINAL_CONTENT_TYPE=printer/hp PRINTER=test
        limit 300 "$B/hpv1-x86" "$P1100" 1 test test 1 media=Letter "$B/p1102w.ras" > /dev/null 2>&1 < /dev/null &
        pid=$!
        sleep 6
        kid=$(pgrep -P "$pid" | head -1); [ -n "$kid" ] && pid=$kid
        sample "$pid" 8 -file "$B/p1102w-sample.txt" > /dev/null 2>&1
        wait "$pid"
    )
    echo "-- sample, top of stack:"
    sed -n '/Sort by top of stack/,/Binary Images/p' "$B/p1102w-sample.txt" | head -45

    # The same through CUPS's own filter chain (cupsfilter), the way a print job runs: HP's printer
    # file as is (macOS runs the Intel filter with Rosetta), then with the filter line pointing to a
    # script that runs it in hpv1-x86.
    cups_test() {   # name filter
        local n=$1 f=$2 d=/Library/Printers/hpv1test
        [ -f "$B/$n.ppd" ] || { echo "FAIL: no printer file for $n"; FAILS=$((FAILS+1)); return; }
        sudo mkdir -p "$d"
        sudo install -m 755 "$B/hpv1-x86" "$d/hpv1-x86"
        printf '#!/bin/sh\nHPV1_X86_STATS=1; HPV1_X86_LOG=/tmp/hpv1-x86-errors.log; export HPV1_X86_STATS HPV1_X86_LOG\nexec %s/hpv1-x86 %s "$@"\n' "$d" "$f" | sudo tee "$d/$n-filter" > /dev/null
        sudo chmod 755 "$d/$n-filter"; sudo chown -R root:wheel "$d"
        sed "s#$f#$d/$n-filter#g" "$B/$n.ppd" > "$B/$n-emu.ppd"
        grep -n "cupsFilter" "$B/$n-emu.ppd"
        local w t0
        for w in rosetta emu; do
            local ppd=$B/$n.ppd; [ $w = emu ] && ppd=$B/$n-emu.ppd
            t0=$SECONDS
            limit 700 cupsfilter -e -p "$ppd" -m printer/foo -o media=Letter -o page-ranges=1 tests/testpage.pdf \
                > "$B/$n-cups-$w.prn" 2> "$B/$n-cups-$w.log" < /dev/null
            echo "cupsfilter $n $w: exit $? in $((SECONDS - t0)) s, $(wc -c < "$B/$n-cups-$w.prn") bytes"
            grep -v "^DEBUG2\|^DEBUG: \(width\|height\|bytes\|pageNumber\|dm\|CUPS\|tray\|halftone\|number\|planes\|horizontal\|vertical\|working\|destination\)" \
                "$B/$n-cups-$w.log" | tail -25
        done
        local a b
        a=$(shasum -a 256 < "$B/$n-cups-rosetta.prn"); b=$(shasum -a 256 < "$B/$n-cups-emu.prn")
        echo "Rosetta $a"; echo "hpv1-x86 $b"
        local ran=yes
        grep -q "$(basename "$f")" "$B/$n-cups-rosetta.log" || { echo "HP's filter did not run under Rosetta"; ran=no; }
        grep -q "$n-filter" "$B/$n-cups-emu.log" || { echo "HP's filter did not run in hpv1-x86"; ran=no; }
        if [ $ran = yes ] && [ "$a" = "$b" ] && [ "$(wc -c < "$B/$n-cups-rosetta.prn")" -gt 10000 ]; then echo "PASS: $n page through CUPS same as Rosetta"
        else echo "FAIL: $n page through CUPS"; FAILS=$((FAILS+1)); cmp "$B/$n-cups-rosetta.prn" "$B/$n-cups-emu.prn" | head -3
             echo "-- emulator errors:"; cat /tmp/hpv1-x86-errors.log 2>/dev/null
             echo "-- system log about it:"
             log show --last 3m --style compact --predicate 'eventMessage CONTAINS[c] "hpv1" OR process CONTAINS[c] "hpv1" OR process == "cupsfilter" OR process == "sandboxd" OR process == "kernel" AND eventMessage CONTAINS[c] "deny"' 2>/dev/null | tail -40
             echo "-- the wrapper by hand, 5 times:"
             for i in 1 2 3 4 5; do "$d/$n-filter" > /dev/null 2> "$B/$n-hand.err" < /dev/null; echo "exit $?: $(grep -v '^DEBUG' "$B/$n-hand.err" | head -2 | tr '\n' ' ')"; done
             echo "-- cupsfilter once more:"
             limit 700 cupsfilter -e -p "$B/$n-emu.ppd" -m printer/foo -o media=Letter -o page-ranges=1 tests/testpage.pdf \
                 > "$B/$n-cups-emu2.prn" 2> "$B/$n-cups-emu2.log"
             echo "exit $?, $(wc -c < "$B/$n-cups-emu2.prn") bytes, same as Rosetta: $(cmp -s "$B/$n-cups-rosetta.prn" "$B/$n-cups-emu2.prn" && echo yes || echo no)"
             grep -v '^DEBUG' "$B/$n-cups-emu2.log" | head -8
        fi
    }
    cups_test p1005 "$ZJS"

    # Every kind of HP driver (one printer each, as in v1/probe): the same page through cupsfilter
    # under Rosetta and with each of HP's Intel-only filters run in hpv1-x86.  Not counted as
    # failures yet; this shows how far the emulator gets.
    kinds_test() {
        local d=/Library/Printers/hpv1test summary="" p
        # decompressed once (a grep that stops early would break a gzip pipe, and pipefail is on)
        rm -rf "$B/ppdtxt"; mkdir -p "$B/ppdtxt"
        for p in "$B"/ppds/*; do
            gzip -dc "$p" > "$B/ppdtxt/$(basename "$p" .gz)" 2>/dev/null || cp "$p" "$B/ppdtxt/$(basename "$p" .gz)"
        done
        echo "-- $(ls "$B/ppdtxt" | wc -l | tr -d ' ') HP printer files"
        sudo mkdir -p "$d"; sudo install -m 755 "$B/hpv1-x86" "$d/hpv1-x86"
        while IFS=$'\t' read -r name nick; do
            local ppd
            ppd=$(LC_ALL=C grep -a -l -F "$nick" "$B"/ppdtxt/* 2>/dev/null | head -1)
            [ -n "$ppd" ] || { summary+="$name: no printer file"$'\n'; continue; }
            cp "$ppd" "$B/k-$name.ppd"
            cp "$B/k-$name.ppd" "$B/k-$name-emu.ppd"
            local wrapped="" prog
            for prog in $(sed -n 's/^\*cupsFilter2\{0,1\}: *"\([^"]*\)".*/\1/p' "$B/k-$name.ppd" | awk '{print $NF}' | sort -u); do
                case $prog in /Library/Printers/hp/*) ;; *) continue ;; esac
                [ -f "$prog" ] || continue
                lipo -archs "$prog" 2>/dev/null | grep -qw arm64 && continue
                local w=$d/k-$name-$(basename "$prog")
                printf '#!/bin/sh\nHPV1_X86_LOG=/tmp/hpv1-x86-errors.log; export HPV1_X86_LOG\n[ -f /tmp/hpv1-trace ] && { HPV1_X86_TRACE=1; export HPV1_X86_TRACE; }\nexec %s/hpv1-x86 %s "$@"\n' "$d" "$prog" | sudo tee "$w" > /dev/null
                sudo chmod 755 "$w"
                sed -i '' "s#$prog#$w#g" "$B/k-$name-emu.ppd"
                wrapped+="$(basename "$prog") "
            done
            sudo chown -R root:wheel "$d"
            [ -n "$wrapped" ] || { summary+="$name: no Intel-only HP filter"$'\n'; continue; }
            local t0 r rc e
            for r in rosetta emu; do
                local pp=$B/k-$name.ppd; [ $r = emu ] && pp=$B/k-$name-emu.ppd
                t0=$SECONDS
                limit 150 cupsfilter -e -p "$pp" -m printer/foo -o media=Letter -o page-ranges=1 tests/testpage.pdf \
                    > "$B/k-$name-$r.prn" 2> "$B/k-$name-$r.log" < /dev/null
                rc=$?; e=$((SECONDS - t0))
                eval "rc_$r=\$rc; t_$r=\$e"
            done
            local ra=$(wc -c < "$B/k-$name-rosetta.prn" | tr -d ' ') ea=$(wc -c < "$B/k-$name-emu.prn" | tr -d ' ') same=no
            cmp -s "$B/k-$name-rosetta.prn" "$B/k-$name-emu.prn" && same=yes
            summary+="$name ($wrapped): Rosetta exit $rc_rosetta, $ra bytes, ${t_rosetta} s; hpv1-x86 exit $rc_emu, $ea bytes, ${t_emu} s; same: $same"$'\n'
            if [ $same = no ]; then
                echo "-- $name in hpv1-x86, messages:"
                grep -v '^DEBUG' "$B/k-$name-emu.log" | grep -v '^cupsfilter: File' | head -16
                grep -h -A2 "^  r12\|  code:" "$B/k-$name-emu.log" | head -6
                [ $rc_emu = 0 ] && cmp "$B/k-$name-rosetta.prn" "$B/k-$name-emu.prn" | head -2
                if [ $rc_emu != 0 ]; then
                    # once more with every system call written down
                    touch /tmp/hpv1-trace
                    limit 150 cupsfilter -e -p "$B/k-$name-emu.ppd" -m printer/foo -o media=Letter -o page-ranges=1 \
                        tests/testpage.pdf > /dev/null 2> "$B/k-$name-trace.log" < /dev/null
                    rm -f /tmp/hpv1-trace
                    local tl=$B/k-$name-trace.log
                    echo "-- $name traced: $(grep -c '^hpv1-x86: ' "$tl") lines; mach calls that failed:"
                    grep '^hpv1-x86: mach ' "$tl" | grep -v ') = 0$' | sed -E 's/\(.*\) = / = /' | sort | uniq -c | sort -rn | head -12
                    echo "-- $name: system calls that failed (by call):"
                    grep -E '^hpv1-x86: [a-z_0-9]+\(.*\) = (-|err)' "$tl" | sed -E 's/^hpv1-x86: ([a-z_0-9]+)\(.*\) = (.*)/\1 \2/' \
                        | sort | uniq -c | sort -rn | head -15
                    echo "-- $name: calls refused for permission (EACCES, EPERM), with their paths:"
                    grep -aE 'error 0x(d|1)$' "$tl" | grep -a '"' | sort | uniq -c | sort -rn | head -10
                    echo "-- $name: the last calls:"
                    grep -a '^hpv1-x86: ' "$tl" | grep -av 'bad memory access\|^hpv1-x86: the Intel' | tail -40
                fi
            fi
        done <<'KINDS'
P1102w	NickName: "HP LaserJet Professional P1100w
P1005	NickName: "HP LaserJet P1005,
M1132	NickName: "HP LaserJet Professional M1130 MFP
CLJ2600	NickName: "HP Color LaserJet 2600
CP1025	NickName: "HP LaserJet CP1025,
M125	NickName: "HP LaserJet Pro MFP M125-M126
LJ1010	NickName: "hp LaserJet 1010
PostScript	hpPostProcessing
Deskjet	Deskjet.driver
Inkjet4	Inkjet4.driver
Photosmart	Photosmart.driver
Designjet	Designjet1Raster
Fax	rastertofax
KINDS
        echo "-- every kind of HP driver:"; printf '%s' "$summary"
        echo "-- emulator errors:"; cat /tmp/hpv1-x86-errors.log 2>/dev/null | tail -20
    }
    kinds_test

    # The same printer files in real print queues, the way a Mac prints: cupsd runs the filters
    # in its sandbox, as its own user, and sends the job to a stand-in network printer.
    queue_test() {
        local port=9300 summary="" name r
        sudo cupsctl --debug-logging || true
        # the ones Rosetta prints in a queue (the run of Dec 14)
        for name in P1102w P1005 M1132 CLJ2600 M125 LJ1010 PostScript Inkjet4 Photosmart Designjet; do
            [ -f "$B/k-$name-emu.ppd" ] || continue
            cmp -s "$B/k-$name.ppd" "$B/k-$name-emu.ppd" && continue      # nothing of HP's to emulate
            local line="$name:"
            for r in rosetta emu; do
                local pp=$B/k-$name.ppd; [ $r = emu ] && pp=$B/k-$name-emu.ppd
                local q=hpv1q_${name}_$r cap=$B/q-$name-$r.cap
                : > "$cap"
                python3 -I tests/listen.py "$port" "$cap" 50 &
                local lpid=$!
                sleep 1
                if ! sudo lpadmin -p "$q" -E -v "socket://127.0.0.1:$port" -P "$pp" 2> "$B/lpadmin.err"; then
                    line+=" $r: lpadmin failed;"; kill $lpid; port=$((port + 1)); continue
                fi
                sudo cupsenable "$q"
                local t0=$SECONDS i job
                job=$(lp -d "$q" -t "hpv1 $name" -o page-ranges=1 tests/testpage.pdf | sed -n 's/.*-\([0-9][0-9]*\) .*/\1/p')
                for i in $(seq 1 80); do
                    [ -z "$(lpstat -o "$q" 2>/dev/null)" ] && break
                    lpstat -p "$q" 2>/dev/null | grep -q 'disabled' && break      # a filter failed and stopped the queue
                    sleep 0.5
                done
                local left=$(lpstat -o "$q" 2>/dev/null | wc -l | tr -d ' ') stuck=""
                if [ "$left" != 0 ]; then
                    stuck=" (job stuck)"
                    if [ $r = emu ]; then
                        local pid
                        for pid in $(pgrep -f 'hpv1test/hpv1-x86'); do
                            echo "-- $name in a queue: hpv1-x86 pid $pid still running; where it waits:"
                            sudo sample "$pid" 1 -mayDie -file "$B/q-$name-$pid-sample.txt" > /dev/null 2>&1
                            sed -n '/^Call graph:/,/^Total number/p' "$B/q-$name-$pid-sample.txt" 2>/dev/null | cut -c1-150 | head -40
                            sudo kill -TERM "$pid"         # makes it list its threads in the job's log
                        done
                        sleep 2
                    fi
                    cancel -a "$q" 2>/dev/null
                fi
                sleep 2; kill $lpid 2>/dev/null; wait $lpid 2>/dev/null
                line+=" $r $(wc -c < "$cap" | tr -d ' ') bytes in $((SECONDS - t0)) s$stuck;"
                if [ $r = emu ] && [ -n "$job" ]; then
                    sudo grep -F "[Job $job]" /var/log/cups/error_log > "$B/q-$name-job.log" 2>/dev/null
                    echo "-- $name in a queue, job $job, what cupsd logged about the filters:"
                    grep -E 'hpv1-x86|thread 0x|lock holder|stats|ERROR|crash|stopped|exited|signal|Sandbox|PID' "$B/q-$name-job.log" \
                        | grep -v 'hpv1-x86: [a-z_0-9]*(' | sed -E 's/^[A-Z] \[[^]]*\] \[Job [0-9]+\] //' | cut -c1-200 | head -30
                fi
                sudo lpadmin -x "$q"
                port=$((port + 1))
            done
            if [ -s "$B/q-$name-rosetta.cap" ] && cmp -s "$B/q-$name-rosetta.cap" "$B/q-$name-emu.cap"; then line+=" same"
            else line+=" differ: $(cmp "$B/q-$name-rosetta.cap" "$B/q-$name-emu.cap" 2>&1 | head -1 | sed 's#.*/##')"; fi
            summary+="$line"$'\n'
        done
        echo "-- every kind of HP driver in a real print queue:"; printf '%s' "$summary"
        echo "-- sandbox denials for HP's filters and the emulator:"
        sudo log show --last 30m --style compact --predicate 'eventMessage CONTAINS[c] "deny("' 2>/dev/null \
            | grep -iE 'hpv1|rasterTo|raster2|hpPost|Inkjet|Designjet|Laserjet|usbink|commandto' | cut -c1-220 | sort -u | head -30
    }
    queue_test
    # (not the P1102w: cupsfilter gives no DEVICE_URI, and HP's filter crashes without one, under
    # Rosetta as in hpv1-x86; the page above, with DEVICE_URI set, covers it)
fi
echo "-- where the time went:"; grep -h "hpv1-x86 stats" "$B"/*.err "$B"/*-cups-emu.log 2>/dev/null
echo "failures: $FAILS"
exit $FAILS
