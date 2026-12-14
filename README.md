# HP LaserJet P1102w and P1005 driver for Apple Silicon Macs

(and the other host-based mono LaserJets that Apple's old HP package covered)

A native driver (`hpjbig`) for HP's small host-based laser printers, built as
a universal binary (arm64 and x86_64) for current macOS, including macOS 26.

HP stopped updating its Mac drivers for these printers, and Apple's last
"HP Printer Drivers" package (version 5.1.1, 2021) was built for Intel Macs.
This project replaces the part that matters, the CUPS filter that turns a
page into the printer's own language, with free software, so no Rosetta and
no HP software is needed.

| Printer | Language | Notes |
| --- | --- | --- |
| **HP LaserJet Pro P1102w**, P1102 | ZjStream | Tested by the author. USB or Wi-Fi (as an "HP Jetdirect – Socket" printer) |
| **HP LaserJet P1005** | XQX | Tested by the author. USB; needs HP's firmware each time it's switched on (see below) |
| LaserJet Pro P1104, P1106, P1107, P1108, P1109 and their "w" models | ZjStream | Same printer as the P1102 |
| LaserJet Pro P1566, P1567, P1568, P1569, P1606dn, P1607dn, P1608dn, P1609dn | ZjStream | Prints one-sided only for now |
| LaserJet 1022, 1022n, 1022nw, 1022 nxi, M1319f MFP, P2035, P2035n | ZjStream (older dialect, foo2zjs `-z1`) | Printing only; the M1319f's scanner and fax aren't covered |
| LaserJet P1006, P1007, P1008, P1009, P1505 | XQX | Need HP's firmware each time they're switched on (see below) |
| LaserJet P1505n | XQX | Keeps its firmware; HP's driver sent it none |
| LaserJet M1005 MFP, M1120 MFP, M1120n MFP, P2014, P2014n | XQX | Printing only for the MFPs |
| LaserJet Pro M1132, M1134, M1136, M1137, M1138, M1139 MFP | XQX | Printing only |
| LaserJet Pro M1212nf, M1213nf, M1214nfh, M1216nfh, M1217nfw, M1218nf, M1218nfs, M1218nfg, M1219nf, M1219nfs, M1219nfg MFP | XQX | Printing only |

All of these use the same JBIG-compressed bitmaps at 1200x600 dpi, so one
filter handles them all. The printer language code follows
[foo2zjs](https://github.com/OpenPrinting/foo2zjs), and the tests check that
our output is byte-for-byte what foo2zjs (`-z1` and `-z2`) and foo2xqx
produce. Only the P1102w and P1005 have been tried on real printers; the
others send exactly what foo2zjs sends to them, which is how they're
supported on Linux, but nobody has printed on them with this driver yet.
If you have one, a report in the issues helps.

### What Apple's old HP package had, and what this covers

Apple's last "HP Printer Drivers" package (5.1.1) has 654 printer
descriptions and every program in it is Intel-only. This project covers
the host-based monochrome LaserJets above, plus the Wi-Fi setup that HP's
utility did for the P1100w series. The rest is left out:

- **PostScript and PCL LaserJets** (155 models through HP's PostScript
  filter, 20 plain PostScript models): they understand PostScript or PCL
  themselves, so macOS's built-in "Generic PostScript Printer" driver or
  AirPrint works without HP's software.
- **Inkjets, Photosmarts, Officejets and Deskjets** (about 300 models):
  most work over AirPrint on current macOS; the rest need HP's own inkjet
  rendering, which is a separate, much larger project (HPLIP's `hpcups`).
- **Colour LaserJets** (Color LaserJet 2600, LaserJet Pro CP1020 series):
  a different, four-colour version of these languages. Possible later, but
  not something to ship untested.
- **LaserJet 1010, 1012, 1015, 1150, 1160, Color LaserJet 3500/3550/3600**:
  these used HP's "Laserjet" filter for other languages; the 1010 family
  and 1150/1160 accept PCL, which Gutenprint or a generic PCL driver covers.
- **LaserJet Pro MFP M125–M128, Color M176/M177**: PCLm printers; their
  network models do AirPrint.
- **Scanners, fax, Designjet plotters, HP Utility's supply and status
  panes**: not drivers for printing; macOS's Image Capture handles many HP
  scanners over the network, and the printers' own web pages show status.

## Install

1. Download `hpjbig-<version>.pkg` from the latest
   [release](../../releases) (or from the `hpjbig-installer` artifact of a CI run).
2. The installer isn't signed by an Apple developer account, so macOS 26
   blocks a double-click. Either install it from Terminal:

   ```
   sudo installer -pkg ~/Downloads/hpjbig-0.1.0.pkg -target /
   ```

   or double-click it, then open **System Settings > Privacy & Security**,
   scroll down and click **Open Anyway** next to the message about the
   installer, and run it again.
3. Add the printer in **System Settings > Printers & Scanners > Add Printer**:
   - **USB:** pick the printer in the list.
   - **P1102w over Wi-Fi:** choose the **IP** tab, enter the printer's IP
     address, and set **Protocol** to **HP Jetdirect – Socket**.

   Then, under **Use**, choose **Select Software…** and pick the entry that
   ends in **hpjbig** (for example "HP LaserJet Professional P1102w, hpjbig
   0.1.0"). If macOS picked another driver by itself, remove the printer and
   add it again this way.
4. Print a test page.

### Firmware for the P1005, P1006, P1007, P1008, P1009 and P1505

These printers forget their firmware when switched off, and the computer has
to send it each time they're switched on. The firmware belongs to HP and
isn't part of this project. The driver gets it from Apple's own copy of the
HP drivers: on first use it downloads Apple's package (about 600 MB) from
Apple's servers, checks that Apple signed it, and copies out only the
firmware. To do this once right after installing:

```
sudo /Library/Printers/hpjbig/bin/hpjbig-get-firmware
```

After that a small background helper sends the firmware whenever the
printer is plugged in or switched on; its log is
`/Library/Logs/hpjbig-firmwared.log`. If the helper misses it, the filter
also sends the firmware at the start of a job when the printer reports that
it has none (printer option **Send Firmware When Needed: Automatic**).

If you already have the firmware or Apple's package, use it instead of a
download: `sudo /Library/Printers/hpjbig/bin/hpjbig-get-firmware --from FILE`
(a `.dmg`, `.pkg`, `.dl` or `.img`).

### Wi-Fi setup (P1102w and the other P1100w models)

`hpjbig-wifi` sets up the P1102w's Wi-Fi (and that of the P1104w, P1106w,
P1107w, P1108w, P1109w, M1217nfw and M1218nfs, which HP set up the same way) from the Mac over the USB cable,
like HP's old setup tools did. Connect the printer with USB, then in
Terminal:

```
/Library/Printers/hpjbig/bin/hpjbig-wifi scan                 # networks the printer can see
/Library/Printers/hpjbig/bin/hpjbig-wifi join "Network name"  # asks for the password
/Library/Printers/hpjbig/bin/hpjbig-wifi status               # network and IP address
```

The printer only sees 2.4 GHz networks. Once it has an address, unplug USB
and add it over Wi-Fi as in step 3 above. The printer's Wireless button also
joins a router that supports WPS push-button setup.

It talks to the printer's settings service (HP's "LEDM", HTTP and XML) on a
vendor-specific USB interface, with the requests HPLIP uses on Linux. If the
printer is already on a network, `--host ADDRESS` uses its web server
instead of USB. `hpjbig-wifi list` shows the HP printers on USB and their
interfaces, which helps if something doesn't work.

## Printer options

Paper size (Letter, Legal, A4, A5, B5, Executive, envelopes), media type,
paper source, print density 1–5, EconoMode (toner saving) and halftoning
(error diffusion, or plain threshold for text-only jobs).

## Remove

```
sudo /Library/Printers/hpjbig/bin/hpjbig-uninstall
```

Then delete the printer in System Settings.

## Troubleshooting

- Turn on detailed CUPS logging with `sudo cupsctl --debug-logging`, print
  again, and look at `/var/log/cups/error_log` for lines with `hpjbig`.
- A P1005 that does nothing after a job is usually missing its firmware:
  check `/Library/Logs/hpjbig-firmwared.log` and run
  `sudo /Library/Printers/hpjbig/bin/hpjbig-get-firmware`, then switch the
  printer off and on.

## How it works

```
PDF ──► cgpdftoraster (Apple) ──► rastertohpjbig ──► usb / socket backend ──► printer
         8-bit gray raster          dither, JBIG,
                                    ZjStream or XQX
```

The programs the installer puts on your Mac are written in Swift, so the
code that parses print jobs, printer replies and firmware files is
memory-safe. They live in `Sources/`:

- `rastertohpjbig`: the CUPS filter. It reads Apple's raster, resamples it
  to 1200x600 dpi, dithers it (Floyd–Steinberg), compresses it with JBIG
  (a Swift port of the parts of JBIG-KIT these printers use) and wraps it in
  ZjStream (P1102) or XQX (P1005) with PJL. Everything it needs is under
  `/Library/Printers`, which the CUPS sandbox allows; there is no
  Ghostscript or Homebrew dependency.
- `hpjbig-firmwared` and `packaging/hpjbig.firmwared.plist`: the firmware
  helper, started by launchd when a P1005/P1006/P1007/P1008 appears on USB.
  It sends the firmware through the CUPS `usb` backend.
- `arm2hpdl`: wraps the firmware for sending. `scripts/hpjbig-get-firmware`
  fetches it from Apple's package, where HP keeps it as
  `HP1005.acl`/`HP1006.acl` (a date, then the ARM image).
- `hpjbig-wifi`: the Wi-Fi setup tool (IOKit USB, or TCP with `--host`).
- `HPJBIGCore`: the shared, pure Swift part (JBIG, ZjStream/XQX, paper
  sizes, dithering, firmware wrapping, the printer's web-service replies),
  with unit tests in `Tests/`.

The Swift code calls C only through Apple's system libraries: libcups for
the raster, PPD options and the backend side channel (`Sources/CCups`; the
PPD calls are looked up by name because Apple's SDK hides them from Swift),
IOKit for USB in `hpjbig-wifi`, and posix_spawn and XPC in the firmware
helper.

`src/` and `third_party/` hold the first version in C. It is no longer
installed; the tests use it as the reference that the Swift programs must
match byte for byte. `ppd/` holds the printer descriptions, generated by
`scripts/gen-ppds.py`.

## Building and testing

On a Mac with Xcode or the command line tools:

```
make swift            # the Swift programs, universal, in build/swift/
make pkg              # unsigned installer in dist/
make all decoders     # the C reference and the test decoders in build/
make test             # golden and filter-chain tests (C reference)
swift test            # Swift unit tests
tests/swift-vs-c.sh   # Swift against C, byte for byte
```

CI runs on GitHub's macOS runners. Each run:

- builds both versions, checks the C output against foo2zjs/foo2xqx byte
  for byte, and checks that the Swift programs write exactly the same bytes
  as the C ones for every printer file, test page and option set;
- renders `tests/testpage.pdf` through Apple's own filter chain and checks
  the decoded pages region by region;
- installs the package, prints through a real `cupsd` queue to a fake
  network printer, and uninstalls;
- compares the output with HP's own drivers (`tests/hp-oracle.sh`): on an
  Intel runner, it downloads Apple's last HP driver package, runs HP's
  original filters on the same test pages and compares the job settings,
  page geometry and printed dots with ours. HP's files are never kept or
  uploaded; only text reports are.

Real paper still needs a real printer; reports from P1102w, P1102, P1005 and
P1006 owners are welcome.

## Licence

GPL version 2 or later (see `LICENSE`). The Swift JBIG encoder is a port of
JBIG-KIT by Markus Kuhn (GPL), which is also in `third_party/jbigkit`;
`third_party/foo2zjs-tools` holds GPL test decoders and the firmware header
tool from foo2zjs by Rick Richardson, which the Swift tools follow. HP's
firmware is not included and is not covered by this licence.

This project is not made or supported by HP or Apple.
