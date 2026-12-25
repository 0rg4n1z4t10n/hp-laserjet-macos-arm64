# HP LaserJet P1102w and P1005 driver for Apple Silicon Macs

(and the other host-based mono LaserJets that Apple's old HP package covered)

A native driver (`hpjbig`) for HP's small host-based laser printers, built as
a universal binary (arm64 and x86_64) for current macOS, including macOS 26.

HP stopped updating its Mac drivers for these printers, and Apple's last
"HP Printer Drivers" package (version 5.1.1, 2021) was built for Intel Macs.
This project replaces the part that matters, the CUPS filter that turns a
page into the printer's own language, with free software, so no Rosetta and
no HP software is needed.

> [!WARNING]
> **Use this at your own risk.** This is unofficial free software, provided
> "as is", without warranty of any kind, as the licences say (sections 7
> and 8 of the Apache License 2.0 in [`LICENSE`](LICENSE), sections 15 and
> 16 of the GNU GPL version 3 in [`LICENSES/`](LICENSES)). The author and contributors
> are not responsible for any damage or loss that comes from using it,
> including a printer that stops working ("bricked") or is damaged, wasted
> paper or toner, lost work, or a printer setting you can't undo.
>
> Two things this project does change the printer itself, so take more care
> with them:
>
> - **Sending firmware** to the P1005, P1006, P1007, P1008, P1009 and P1505,
>   which lose their firmware at every power-off and need it sent again.
>   The firmware goes into the printer's memory, not its permanent storage,
>   but it is still code sent by software HP didn't write. Don't switch the
>   printer off or unplug it while it's being sent. The firmware is HP's,
>   downloaded on your own Mac from Apple's copy of HP's driver package; it
>   is not part of this project and is never redistributed by it.
> - **Changing the Wi-Fi settings** with `hpjbig-wifi`. A wrong setting can
>   leave the printer off your network until you reset its network
>   settings or connect it by USB again.
>
> HP, LaserJet and Apple are trademarks of their owners. This project is
> not made, endorsed or supported by HP or Apple. If you aren't comfortable
> with these risks, use HP's or Apple's supported options instead. This
> notice is a plain-language summary, not legal advice; the licences (see
> [Licence](#licence)) are what applies.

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
   sudo installer -pkg ~/Downloads/hpjbig-<version>.pkg -target /
   ```

   or double-click it, then open **System Settings > Privacy & Security**,
   scroll down and click **Open Anyway** next to the message about the
   installer, and run it again.
3. Add the printer in **System Settings > Printers & Scanners > Add Printer**:
   - **USB:** pick the printer in the list.
   - **P1102w over Wi-Fi:** choose the **IP** tab, enter the printer's IP
     address, and set **Protocol** to **HP Jetdirect – Socket**. (Many P1102w
     printers also do AirPrint on their own, with no driver.)

   Then, under **Use**, choose **Select Software…** and pick the entry that
   ends in **hpjbig** (for example "HP LaserJet Professional P1102w, hpjbig
   0.0.1-dev.52"). If macOS picked another driver by itself, remove the printer and
   add it again this way.
4. Print a test page.

### Updating

Install the newer `.pkg` the same way. Printers that already use an hpjbig
driver are moved to the new version by the installer, keeping their
settings (paper size, density and so on); nothing needs to be removed or
added again. To check, open the printer's queue, click the **i** button and
look at **Driver Version**: each build has its own number (a release such
as `0.0.1`, or `0.0.1-dev.N` for build N of the next one). The same update
can be run by hand, or previewed with `-n`:

```
sudo /Library/Printers/hpjbig/bin/hpjbig-update-queues -n
```

### Firmware for the P1005, P1006, P1007, P1008, P1009 and P1505

These printers forget their firmware when switched off, and the computer has
to send it each time they're switched on. The firmware belongs to HP and
isn't part of this project. The driver gets it from Apple's own copy of the
HP drivers: while it installs, the installer downloads Apple's package
(about 600 MB) from Apple's servers, checks that Apple signed it, copies out
only the firmware and deletes the rest, so the installer takes a few
minutes longer the first time. It only downloads when the firmware is
missing or damaged, so reinstalling or updating the driver doesn't download
it again. Its log is `/Library/Logs/hpjbig-get-firmware.log`.

If the Mac was offline, the driver still installs and the log says so.
Nothing retries in the background; once the Mac is online, run:

```
sudo /Library/Printers/hpjbig/bin/hpjbig-get-firmware
```

A small background helper sends the firmware whenever the printer is
plugged in or switched on; its log is `/Library/Logs/hpjbig-firmwared.log`.
If the firmware is still missing when such a printer is plugged in, the
helper tries that download once by itself. If the helper misses it, the filter
also sends the firmware at the start of a job when the printer reports that
it has none (printer option **Send Firmware When Needed: Automatic**).

If you already have the firmware or Apple's package, use it instead of a
download: `sudo /Library/Printers/hpjbig/bin/hpjbig-get-firmware --from FILE`
(a `.dmg`, `.pkg`, `.dl` or `.img`).

### Wi-Fi setup (P1102w and the other P1100w models)

The driver sets up the P1102w's Wi-Fi (and that of the P1104w, P1106w,
P1107w, P1108w, P1109w, M1217nfw and M1218nfs, which HP set up the same
way) from the Mac over the USB cable, like HP's old setup tools did.

**In a window:** connect the printer with USB, then open **hpjbig Printer
Utility**. For a printer added with this driver, it's in System Settings >
Printers & Scanners > the printer > **Options & Supplies** > **Utility** >
**Open Printer Utility**, where HP's utility used to be. It's also in
`/Library/Printers/hpjbig/`. Opened from a printer's Utility tab, it goes
straight to that printer and shows the networks it can see; opened by
itself, it picks the hpjbig printer with Wi-Fi, or lets you choose one in
the **Printer** menu (or any HP printer on USB, or one at a network
address). Pick your network, press **Join** and type the password. When the printer has joined, the window
shows its address. A printer added with an older version of the driver
gets the Utility tab when the new version is installed.

It opens as its own window from the printer's options because that is the
only place macOS offers a driver's own utility: the Utility tab shows just
the button, with no way for a driver to put its own controls inside it
(HP's utility opened the same way). The framework third-party System
Settings panes use (PreferencePanes) is deprecated by Apple.

**In Terminal:**

```
/Library/Printers/hpjbig/bin/hpjbig-wifi scan                 # networks the printer can see
/Library/Printers/hpjbig/bin/hpjbig-wifi join "Network name"  # asks for the password
/Library/Printers/hpjbig/bin/hpjbig-wifi status               # network and IP address
```

The printer only sees 2.4 GHz networks, and can take up to 2 minutes to
connect. If it saves the network but doesn't connect, `status` shows the
printer's own reason (for example a password that doesn't match, or a
network it can't find). Once it has an address, unplug USB
and add it over Wi-Fi as in step 3 above. The printer's Wireless button also
joins a router that supports WPS push-button setup.

It talks to the printer's settings service (HP's "LEDM", HTTP and XML) on a
vendor-specific USB interface, with the requests HPLIP uses on Linux. If the
printer is already on a network, `--host ADDRESS` uses its web server
instead of USB. `hpjbig-wifi list` shows the HP printers on USB and their
interfaces, and `hpjbig-wifi list --all` every USB device, which helps if
something doesn't work.

Printers differ in how they want the network's security spelled: the
P1102w's own scan calls a network "WPA2", for example. `join` sends what
the printer's scan said, as HP's tools do; if the printer turns that down,
it tries the spelling of the printer's saved network, then "wpa" and
"wpa2". If none is taken, it shows what the printer said about each.
`-vv` shows every request and reply, with passwords hidden.

## Printer options

Paper size (Letter, Legal, A4, A5, B5, Executive, envelopes), media type,
paper source, print density 1–5, EconoMode (toner saving) and halftoning:

- **Standard (like the HP driver)**, the default: the same halftone
  pattern and gray levels as HP's own driver for that printer, so grays
  come out as light as they did with HP's software;
- **Smooth**: error diffusion, which gives finer, somewhat darker grays;
- **Sharp**: a plain threshold, for text-only jobs.

## Printer status and supply levels

- **Out of paper, paper jam, door open, toner:** while a job prints, the
  driver reads the status the printer sends back and sets the same printer
  states HP's driver set for that model, so Print Center shows the same
  alerts, for example "Out of paper". HP had two sets of rules, and the
  driver follows the one HP used for each model:
  - P1100, P1560, P1600 series and the M1130/M1210 MFPs: out of paper,
    manual feed or manual duplex (load paper), cover open or cartridge
    missing, paper jam, and internal engine errors, each with HP's message.
    A new state replaces the one before it.
  - P1005 to P1009, P1505, M1005, M1120, P2014, 1022, M1319f, P2035: out
    of paper, paper jam, cover open, toner low and toner out, plus HP's
    "other" alerts for codes it didn't name. States add up until the
    printer says it's ready again.

  The job carries on by itself once you fix the problem. The driver waits
  for the printer to say the job is done, so a problem on the last page
  shows up too. These states were checked in CI against a simulated
  printer that reports them; see `tests/listen.py`.
- **Toner level:** for the P1100, P1560 and P1600 series and the
  M1130/M1210 MFPs, Printers & Scanners > the printer > Options & Supplies >
  Supply Levels shows the toner left, read from the printer the way HP's
  driver did. Many third-party cartridges don't report a level; macOS then
  shows it as unknown. To see what the printer says, run
  `/Library/Printers/hpjbig/filter/commandtohpjbig --report -v` with the
  printer on USB.
- The P1005 family and the other models don't report supply levels yet.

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
  Its two transports are in `Sources/HPJBIGWifi/`, shared with
  `hpjbig Printer Utility` (`Sources/hpjbig-utility/`, SwiftUI), the same
  setup in a window.
- `HPJBIGCore`: the shared, pure Swift part (job settings, dithering, which
  printers need firmware, HTTP and the printer's web-service replies,
  printer status), with unit tests in `Tests/`.
- `HPJBIGGPL`: the Swift code that comes from foo2zjs, JBIG-KIT and HPLIP
  (ZjStream/XQX, paper sizes and page geometry, JBIG, firmware wrapping,
  the LEDM Wi-Fi requests), kept apart because it is GPL (see Licence).

The Swift code calls C only through Apple's system libraries: libcups for
the raster, PPD options and the backend side channel (`Sources/CCups`; the
PPD calls are looked up by name because Apple's SDK hides them from Swift),
IOKit for USB in `hpjbig-wifi`, and posix_spawn and XPC in the firmware
helper.

`src/` holds the first version in C. It is no longer installed; the tests
use it as the reference that the Swift programs must match byte for byte.
The C build downloads foo2zjs (with JBIG-KIT) at a pinned commit and checks
its checksum (`third_party/fetch-foo2zjs.sh`), then applies our changes in
`third_party/foo2zjs.patch`. `ppd/` holds the printer descriptions, generated by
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

## Credits

This driver stands on the work of these projects. Everything taken from
them stays under their licences (see Licence).

- **foo2zjs and foo2xqx** by Rick Richardson and contributors,
  https://github.com/OpenPrinting/foo2zjs (originally
  http://foo2zjs.rkkda.com/), GNU GPL version 2 or later. foo2zjs is how
  these printers have worked on Linux for years, and it is the reference
  for their printer languages. From it come:
  - the ZjStream (`-z1` and `-z2`) and XQX stream layouts, the PJL job
    header, the paper and media codes and the page clipping, in
    `src/rastertohpjbig.c` and their Swift port in
    `Sources/HPJBIGGPL/Stream.swift` and `Sources/HPJBIGGPL/Page.swift`;
  - `arm2hpdl`, which adds HP's download header to bare firmware images:
    the original, built from the downloaded foo2zjs, and its Swift port in
    `Sources/arm2hpdl/` and `Sources/HPJBIGGPL/Firmware.swift`;
  - the test decoders `zjsdecode` and `xqxdecode`, built from the
    downloaded foo2zjs with two small changes (`third_party/foo2zjs.patch`);
  - the golden tests, which check our output byte for byte against foo2zjs
    and foo2xqx built from that repository.
- **JBIG-KIT** by Markus Kuhn, https://www.cl.cam.ac.uk/~mgk25/jbigkit/,
  GNU GPL version 2 or later. Every page these printers get is
  JBIG-compressed with it. The C version and the decoders use it unchanged,
  from the copy in the downloaded foo2zjs; `Sources/HPJBIGGPL/JBIG.swift`
  is a Swift port of the parts of
  JBIG-KIT's encoder these printers use, and gives the same bytes.
- **HPLIP**, HP's Linux Imaging and Printing project, (c) HP Development
  Company, L.P., https://developers.hp.com/hp-linux-imaging-and-printing.
  The Wi-Fi setup's LEDM requests (`src/ledm.c`, and its Swift port in
  `Sources/HPJBIGGPL/LEDM.swift`) follow the requests and XML of HPLIP's
  `base/LedmWifi.py` (by Shunmugaraj K., GNU GPL version 2 or later), and
  the USB interfaces it tries are the
  ones HPLIP's `hpmud` uses. HPLIP's model list (`models.dat`) told us which
  printers have Wi-Fi and which need firmware sent to them.
- **CUPS** (Apple and OpenPrinting, Apache License 2.0) is the printing
  system macOS uses; the filter is a CUPS filter and uses macOS's own
  libcups. Nothing from CUPS is copied here.
- **HP's original macOS drivers** (Apple's "HP Printer Drivers" 5.1.1) are
  only used by the tests, as a reference to compare against, and as the
  source of the firmware that `hpjbig-get-firmware` downloads from Apple
  on your Mac. None of HP's files are in this repository or the installer.
  The default halftone reproduces the patterns HP's filters print: the
  tables in `data/hp-halftone.txt` were measured from their output by the
  tests (`tests/halftone-probe.py`), not copied from HP's files.

## Licence

The project is under the Apache License 2.0 ([`LICENSE`](LICENSE)), except
the files that come from GPL projects (see Credits), which keep their GNU
GPL version 2 or later ([`LICENSES/GPL-2.0-or-later.txt`](LICENSES/GPL-2.0-or-later.txt)).
Each file says which in its `SPDX-License-Identifier` line. The GPL files are:

- `Sources/HPJBIGGPL/` (all of it) and `Sources/arm2hpdl/main.swift`;
- `src/rastertohpjbig.c` and `src/ledm.c`;
- `third_party/foo2zjs.patch`, and the foo2zjs and JBIG-KIT sources the C
  build downloads.

Everything else, including the PPDs, scripts, tests and documentation, is
Apache-2.0.

A program that contains GPL code as well as Apache-2.0 code can only be
shipped under the GNU GPL version 3 or later
([`LICENSES/GPL-3.0-or-later.txt`](LICENSES/GPL-3.0-or-later.txt)), because
the Apache License 2.0 works with version 3 of the GPL but not version 2,
and the GPL parts allow "version 2 or later". So in the installer:

| Program | Licence |
| --- | --- |
| `rastertohpjbig` (the filter) | GPL-3.0-or-later |
| `arm2hpdl` | GPL-3.0-or-later |
| `hpjbig-wifi` | GPL-3.0-or-later |
| `hpjbig Printer Utility` | GPL-3.0-or-later |
| `commandtohpjbig` (supply levels) | Apache-2.0 |
| `hpjbig-firmwared` | Apache-2.0 |
| scripts and PPDs | Apache-2.0 |

The installer package as a whole is a collection of these programs, each
under its own licence; it installs `LICENSE.txt` and `LICENSES/` next to
them. The C reference programs built from `src/` follow the same rule:
`rastertohpjbig` and `hpjbig-wifi` are GPL-3.0-or-later, and
`hpjbig-firmwared` is Apache-2.0; `arm2hpdl` and the test decoders built
from foo2zjs are GPL-2.0-or-later. The source of every release is the
matching tag in this repository.

HP's firmware is not included and is not covered by these licences.

This project is not made or supported by HP or Apple.
