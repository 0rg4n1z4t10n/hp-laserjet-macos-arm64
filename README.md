# HP LaserJet P1102w and P1005 driver for Apple Silicon Macs

A native driver (`hpjbig`) for HP's small host-based laser printers, built as
a universal binary (arm64 and x86_64) for current macOS, including macOS 26.

HP stopped updating its Mac drivers for these printers, and Apple's last
"HP Printer Drivers" package (version 5.1.1, 2021) was built for Intel Macs.
This project replaces the part that matters, the CUPS filter that turns a
page into the printer's own language, with free software, so no Rosetta and
no HP software is needed.

| Printer | Language | Notes |
| --- | --- | --- |
| HP LaserJet Pro P1102w, P1102 | ZjStream | USB or Wi-Fi (as an "HP Jetdirect – Socket" printer) |
| HP LaserJet P1005, P1006 | XQX | USB; needs HP's firmware each time it's switched on (see below) |

Both families use the same JBIG-compressed bitmaps at 1200x600 dpi, so one
filter handles both. The printer language code follows
[foo2zjs](https://github.com/OpenPrinting/foo2zjs), and the tests check that
our output is byte-for-byte what foo2zjs and foo2xqx produce.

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

### P1005 and P1006 firmware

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

### P1102w Wi-Fi setup

`hpjbig-wifi` sets up the P1102w's Wi-Fi from the Mac over the USB cable,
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

- `src/rastertohpjbig.c`: the CUPS filter. It reads Apple's raster,
  resamples it to 1200x600 dpi, dithers it (Floyd–Steinberg), compresses it
  with JBIG-KIT and wraps it in ZjStream (P1102) or XQX (P1005) with PJL.
  Everything it needs is under `/Library/Printers`, which the CUPS sandbox
  allows; there is no Ghostscript or Homebrew dependency.
- `ppd/`: printer descriptions, generated by `scripts/gen-ppds.py`.
- `src/hpjbig-firmwared.c` and `packaging/hpjbig.firmwared.plist`: the
  firmware helper, started by launchd when a P1005/P1006/P1007/P1008 appears
  on USB. It sends the firmware through the CUPS `usb` backend.
- `scripts/hpjbig-get-firmware`: fetches the firmware from Apple's package.
  HP keeps it there as `HP1005.acl`/`HP1006.acl` (a date, then the ARM
  image), which `arm2hpdl` wraps for sending.
- `src/hpjbig-wifi.c`: the Wi-Fi setup tool (IOKit USB, or TCP with
  `--host`). `tests/fake-ledm.py` is a fake printer for its tests.

## Building and testing

On a Mac with the Xcode command line tools:

```
make all decoders     # universal binaries in build/
make test             # golden and filter-chain tests
make pkg              # unsigned installer in dist/
```

CI runs on GitHub's Apple Silicon macOS runners. Each run builds the
universal binaries, checks the output against foo2zjs/foo2xqx byte for byte,
renders `tests/testpage.pdf` through Apple's own filter chain and checks the
decoded pages region by region, installs the package, prints through a real
`cupsd` queue to a fake network printer, and uninstalls. A separate job
inventories Apple's HP driver package and tests firmware extraction without
keeping any of HP's files.

Real paper still needs a real printer; reports from P1102w, P1102, P1005 and
P1006 owners are welcome.

## Licence

GPL version 2 or later (see `LICENSE`). `third_party/jbigkit` is JBIG-KIT by
Markus Kuhn (GPL), and `third_party/foo2zjs-tools` holds GPL test decoders and
the firmware header tool from foo2zjs by Rick Richardson. HP's firmware is not
included and is not covered by this licence.

This project is not made or supported by HP or Apple.
