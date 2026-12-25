# v1 plan: HP's original drivers on Apple silicon

v0 (on `master`) is our own rewrite for 55 host-based LaserJets.  v1 aims at
everything Apple's last "HP Printer Drivers" package (5.1.1, 2021) supported,
by running HP's own Intel programs with as little of our code around them as
possible.  This file records what we found and what we plan; it changes as
the work does.

## What is in HP's package

Measured on CI by `v1/probe/hp-package-probe.sh` (macOS 15.8 and 26.7 on
Apple silicon, macOS 15 on Intel).

- 654 printer files (PPDs).  By the program that turns a page into printer
  data:
  - 175 PostScript printers (155 through HP's `hpPostProcessing`, 20 with no
    HP program at all)
  - about 250 inkjets (`Inkjet`..`Inkjet9`, `Deskjet`, `Officejet`,
    `Photosmart`, `CompactPhotosmart`, `PhotosmartPro`)
  - 92 fax queues (`rastertofax` and the `hpFaxbackend` backend)
  - 80 Designjets (`Designjet1Raster`, `Designjet1PS`)
  - 20 ZjStream LaserJets (`rasterToHPZJS`, `rastertozjs`), which v0 covers
    as 55 models
  - 11 Color LaserJet CP1020 (`hpcp1020`), 8 LaserJet 1010-1160 and Color
    LaserJet 3500-3600 (`Laserjet.driver`), 4 PCLm MFPs M125-M177
    (`raster2pclm`), 2 Photosmart A5xx-A6xx (`hprastertojpeg`)
- 421 programs, plug-ins and libraries.  Every one is Intel (x86_64, some
  also 32-bit Intel); none has Apple silicon code.  Built for macOS 10.5 to
  10.8, signed by HP's Developer ID.
- HP Utility 5.37.1 with its plug-ins, the two LaserJet Professional
  Utilities (P1100 and M1130/M1210), scanner modules for Image Capture,
  five print dialog plug-ins (PDEs), and a code-less kernel extension that
  only matches USB printers.
- What the 34 programs CUPS runs need besides themselves:
  - 2 need only the C/C++ and CUPS libraries (the P1100 and M1130
    `rastertozjs`, both already replaced by v0)
  - 12 use Objective-C (Foundation, AppKit), including the P1005-family
    `rasterToHPZJS`
  - 20 use HP's own frameworks (HPDM, HPDriverCore and others) on top of
    Objective-C: every inkjet, Designjet, PCLm and PostScript program

## What the probe showed

- Rosetta is installed on GitHub's Apple silicon Macs, and HP's filters run
  under it.  The P1102w and P1005 filters, translated by Rosetta on macOS 15
  and 26, print every dot exactly as v0 does, and v0 prints every dot as
  HP's filters do on an Intel Mac.  So Rosetta reproduces HP's output.
- macOS still lets an installer write `/usr/libexec/cups` (it is an
  exception in System Integrity Protection's list), so HP's fax backend can
  be installed where CUPS looks for it.
- The print dialog's own plug-in host has an Intel half, but an Apple
  silicon app cannot load an Intel plug-in into itself, so HP's PDEs only
  appear in apps that run under Rosetta.
- Inside cupsd, the way macOS really prints: one queue per kind of HP
  driver (13 kinds: P1102w, P1005, M1132, Color LaserJet 2600, CP1025,
  M125, LaserJet 1010, a PostScript MFP, Deskjet, Officejet, Photosmart,
  Designjet, fax), each made from HP's own printer file, printing a 2-page
  PDF to a fake network printer.  On macOS 26 under Rosetta every one ran
  inside the CUPS sandbox and sent the same number of bytes as on an Intel
  Mac (one byte apart for the M125's PCLm).  The P1102w, M1132, CP1025 and
  Deskjet jobs then waited for the printer to answer, on Intel too: HP's
  filters wait for a real printer's status, which the fake one never sends.

## Rosetta's time limit

Apple says macOS 27 is the last release in which Intel apps run on Apple
silicon; macOS 27 removes Rosetta during the upgrade and lets the user put
it back.  From macOS 28 (expected fall 2027) Rosetta stays only for older
games.  So "run HP's code under Rosetta" works on macOS 26 and 27, roughly
one more year, and needs a plan for after.

## Plan

1. **Installer** (ours, Apple silicon, Apache-2.0): downloads Apple's package at
   install time, refuses it unless Apple signed it, and installs HP's files
   the way Apple's package did, minus the kernel extension.  If Rosetta is
   missing it asks the user to install it (Apple's licence is theirs to
   accept).  Nothing of HP's or Apple's is in our repository or our package.
2. **One small launcher in front of each HP program**: printer files point
   at our launcher, which starts HP's program unchanged when Rosetta is
   there.  It is the only place that has to change when Rosetta goes away,
   and the place for fixes where HP's code meets newer macOS (we fix those
   around HP's program, never inside it).
3. **After Rosetta** (macOS 28, or a Mac without it), the launcher starts
   HP's same program in our emulator, `hpv1-x86` (see "Emulation").  v0's
   native filter stays as the last resort for the ZjStream LaserJets.
4. **HP Utility, the Professional Utilities, the PDEs and the scanner
   modules** are Intel apps and plug-ins: they work under Rosetta until it
   goes.  v0's Printer Utility already covers the P1100 and M1130 families.

## The installer (built)

`hpv1-VERSION.pkg` (built and tested by `.github/workflows/v1-pkg.yml`)
installs `/Library/Printers/hpv1`: the emulator `libexec/hpv1-x86`, the
launcher `libexec/hpv1-run`, and `bin/hpv1-setup`, `bin/hpv1-engine`,
`bin/hpv1-uninstall`.  Its postinstall runs `hpv1-setup`, which:

- downloads Apple's HP Printer Drivers 5.1.1 from Apple and refuses it
  unless Apple signed it;
- copies HP's files where Apple's package put them (`/Library/Printers/hp`,
  HP's printer files, the Image Capture modules, the fax backend), not the
  kernel extension, and lists them in `etc/hp-files.txt` for uninstalling;
- puts `hpv1-run` in front of each of HP's Intel-only programs outside apps
  (47 of them): HP's program becomes `NAME.intel` beside it (or, for CUPS's
  backend folder, where every file is a backend, moves to
  `/Library/Printers/hpv1/intel/usr/libexec/cups/backend`).  Printer files
  and queues keep their paths.

`hpv1-run` execs HP's program, which the kernel hands to Rosetta; when the
kernel refuses it as an unknown CPU type (no Rosetta), it runs it in
`hpv1-x86`, passing CUPS's argv[0] (the queue name) on.
`etc/engine` (`sudo hpv1-engine auto|rosetta|emulator`) can force either;
`etc/trace` makes emulated programs write down their system calls in
CUPS's temporary folder.

## Emulation (no Rosetta)

Pedro's decision (2026-12-14): build an emulator, the way Rosetta does it.
`v1/emu/x86emu.c` builds `hpv1-x86`, an arm64 program that runs an Intel
macOS program:

- **Processor:** Unicorn 2.1.4 (QEMU's x86_64 translator as a library, GPL
  v2), as a Nehalem-class CPU with SSE up to 4.2 (no AVX, which Unicorn
  can't run).  Intel code sees the same memory addresses we do.
- **Libraries:** nothing of Apple's or HP's is copied.  `hpv1-x86` loads the
  Mac's own Intel `/usr/lib/dyld` and tells it to map the Mac's own Intel
  library cache (`DYLD_SHARED_REGION=private`); dyld then loads libSystem,
  Objective-C, Foundation and the rest exactly as on an Intel Mac.  Both are
  on every Mac with macOS 15 and 26, Rosetta installed or not, and readable
  inside CUPS's sandbox (checked on CI with `v1/emu/envcheck.c`).
- **Kernel:** Intel system calls go to the arm64 kernel unchanged where they
  mean the same thing (most of them).  The emulator steps in for memory
  (4 KB Intel pages on 16 KB Apple pages, no executable host memory),
  the Intel commpage, CPU questions (`sysctl hw.*`), signals,
  and the few Mach calls the arm64 kernel refuses.
- **Old programs:** HP's filters are not position independent and must sit
  at 0x100000000, which arm64 processes can't use; `hpv1-x86` keeps their
  copy elsewhere and shows it to the Intel code at its own address.
- **Code signing:** the Mac never runs Intel code itself, so no Intel code
  needs signing; only `hpv1-x86` is signed (with the JIT entitlement if the
  installed CUPS sandbox wants it).
- **Licences:** HP's programs run inside our emulator process, the way
  QEMU or Wine run other people's programs: they keep their own licence,
  and neither is linked into the other. Our files are Apache-2.0, except
  `x86emu.c` and the Unicorn patch: hpv1-x86 links Unicorn, which is
  GPL-2.0, so the binary is GPL-2.0 (whether `x86emu.c` itself can stay
  Apache-2.0 is an open question).
- **Threads:** each Intel thread has its own Unicorn engine, and one lock
  lets one of them run at a time (switched every 10 ms).  libdispatch's
  plain pool threads are ours.  Its kevent and workloop threads come from
  the kernel itself: the kernel calls `hpv1-x86`'s own pool callbacks, and
  each such thread runs the Intel libpthread's pool entry with the events,
  handing the changes back to the kernel.  So the kernel keeps doing all
  of the workloop bookkeeping, as it does for Rosetta.
- **Crashes:** when the Intel code crashes, `hpv1-x86` ends with the same
  signal, so CUPS sees a crashed filter as it would on an Intel Mac.
- **Signals:** a signal the Intel program handles is caught on the Mac's
  side and delivered before that thread's next Intel instruction, with the
  frame the kernel would build; `sigreturn` puts the registers back, and an
  interrupted call starts again when the handler asked for `SA_RESTART`.
- **Other programs:** `fork` uses the Mac's `fork()`; `execve` and
  `posix_spawn` go to the kernel, and an Intel-only program that the kernel
  refuses (no Rosetta) starts in `hpv1-x86`.
- **After macOS 27:** if Apple stops shipping the Intel library cache, the
  next step is thunks (Intel calls into native arm64 libraries, as box64 and
  FEX do), starting with the few libraries HP's filters use.

Progress is checked on CI (`.github/workflows/v1-emu.yml`) with small Intel
test programs and HP's own filters from Apple's package, compared byte for
byte with Rosetta.  As of 2026-12-14, on macOS 15 and 26:

- an Intel C test and a Foundation (Objective-C) test pass;
- the P1102w's `rastertozjs`, run on a CUPS raster page, gives the same
  bytes as under Rosetta (3 to 4 s against Rosetta's 1 to 2 s);
- the P1005's `rasterToHPZJS`, run by `cupsfilter` from HP's printer file,
  gives the same bytes as under Rosetta (6 to 7 s against 1 s).

Speed so far came from three changes to Unicorn, kept as a patch
(`v1/emu/unicorn-fast-writes.patch`, applied when CI builds Unicorn):
written pages go back to the fast path once no translated code comes from
them, a fault hook no longer keeps every page on the slow path, and there
is no exit check after every load and store (a failed store stops from its
own slow path, as loads already did).  Together they took a page from 20 to
30 s down to the figures above.  Starting up (about 2 s, mostly dyld and
libSystem setting up) is now the largest part of a short job.

## Testing

- CI (public repository only): for each kind of HP driver, a real CUPS
  queue from HP's printer file prints test pages to a fake network printer
  on Apple silicon (macOS 15, 26, and 27 when GitHub offers it) and on
  Intel; the data each sends must match byte for byte, apart from dates.
  For the ZjStream LaserJets it must also match v0 dot for dot.
- The launcher's no-Rosetta path is tested by forcing it on the same Macs.
- On a real printer: Pedro's P1102w through v1, HP's LaserJet Professional
  Utility under Rosetta, and the Wi-Fi setup.
- Not testable without the hardware: fax, scanning, Designjets.
