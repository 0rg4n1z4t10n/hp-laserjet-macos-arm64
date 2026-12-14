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

1. **Installer** (ours, Apple silicon, GPL): downloads Apple's package at
   install time, refuses it unless Apple signed it, and installs HP's files
   the way Apple's package did, minus the kernel extension.  If Rosetta is
   missing it asks the user to install it (Apple's licence is theirs to
   accept).  Nothing of HP's or Apple's is in our repository or our package.
2. **One small launcher in front of each HP program**: printer files point
   at our launcher, which starts HP's program unchanged when Rosetta is
   there.  It is the only place that has to change when Rosetta goes away,
   and the place for fixes where HP's code meets newer macOS (we fix those
   around HP's program, never inside it).
3. **After Rosetta** (macOS 28, or a Mac without it), the launcher picks
   the best native program for that printer:
   - ZjStream LaserJets: v0's filter, which already matches HP dot for dot.
   - PostScript printers: macOS prints PostScript itself; only HP's
     finishing extras in `hpPostProcessing` would be lost.
   - Others: a native replacement where a free one exists, or a clear
     "needs Rosetta" message.  See "Emulation" for why an emulator is not
     the general answer.
4. **HP Utility, the Professional Utilities, the PDEs and the scanner
   modules** are Intel apps and plug-ins: they work under Rosetta until it
   goes.  v0's Printer Utility already covers the P1100 and M1130 families.

## Emulation (no Rosetta)

An emulator like Unicorn only runs the processor's instructions.  To run
HP's programs it would also have to supply everything macOS gives an Intel
program: the system libraries (Objective-C, Foundation, AppKit,
CoreGraphics, IOKit, libcups) and the kernel's interface.  Only 2 of HP's 34
CUPS programs avoid Objective-C, and v0 already replaces both.  The rest
would need Apple's own Intel system libraries (today an 880 MB cache that
macOS ships for Rosetta, which we may not redistribute and which may not
ship after Rosetta) plus an emulation of the macOS kernel interface: a
project the size of Rosetta or Darling.  QEMU's user mode, which does this
on Linux, does not exist for macOS.  So the honest fallback is native code
per family (as v0 did), not one emulator for all.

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
