#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate the PPD files in ppd/ for the hpjbig driver.

Run:  python3 scripts/gen-ppds.py
The generated PPDs are committed, so this only needs re-running after edits.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "ppd")
FILTER = "/Library/Printers/hpjbig/filter/rastertohpjbig"

# One PPD per printer, so macOS can match each printer's USB device ID.
# Every model here was supported by Apple's last "HP Printer Drivers"
# package (v5.1.1) for macOS; the protocol for each follows foo2zjs/foo2xqx.
#   zjs   foo2zjs -z2 (LaserJet Pro P1100, P1560, P1600 series)
#   zjs1  foo2zjs -z1 (LaserJet 1022, M1319f, P2035)
#   xqx   foo2xqx     (LaserJet P1005..P1009, P1505, M1005, M1120, P2014,
#                      Pro M1130 and M1210 MFP series)
# Firmware: as HP's package did for the P1005..P1009 and P1505 (the PPDs'
# HPFirmwareFile).  HP also named hp1020.acl for the 1022, which foo2zjs
# and HPLIP never send; the 1022 keeps its firmware in ROM.

def M(stem, model, proto, firmware=None, mdls=None, cmd="ACL"):
    return (stem, model, mdls or [model], cmd, proto, firmware)

MODELS = [
    # LaserJet Pro P1100 series (P1102w: Pedro's printer)
    M("HP-LaserJet-Pro-P1102w", "HP LaserJet Professional P1102w", "zjs",
      mdls=["HP LaserJet Professional P 1102w", "HP LaserJet Professional P1102w"],
      cmd="ZJS,PJL,ACL,HTTP"),
    M("HP-LaserJet-Pro-P1102", "HP LaserJet Professional P1102", "zjs", cmd="ZJS,PJL,ACL"),
] + [
    M("HP-LaserJet-Pro-P%s" % n, "HP LaserJet Professional P%s" % n, "zjs",
      cmd="ZJS,PJL,ACL,HTTP" if n.endswith("w") else "ZJS,PJL,ACL")
    for n in ["1104", "1104w", "1106", "1106w", "1107", "1107w",
              "1108", "1108w", "1109", "1109w"]
] + [
    M("HP-LaserJet-Pro-P%s" % n, "HP LaserJet Professional P%s" % n, "zjs")
    for n in ["1566", "1567", "1568", "1569",
              "1606dn", "1607dn", "1608dn", "1609dn"]
] + [
    # Older ZjStream
    M("HP-LaserJet-1022", "HP LaserJet 1022", "zjs1",
      mdls=["HP LaserJet 1022", "HP LaserJet 1022 nxi"]),
    M("HP-LaserJet-1022n", "HP LaserJet 1022n", "zjs1"),
    M("HP-LaserJet-1022nw", "HP LaserJet 1022nw", "zjs1"),
    M("HP-LaserJet-M1319f", "HP LaserJet M1319f MFP", "zjs1",
      mdls=["HP LaserJet M1319f MFP", "HP LaserJet M1319"]),
    M("HP-LaserJet-P2035", "HP LaserJet P2035", "zjs1"),
    M("HP-LaserJet-P2035n", "HP LaserJet P2035n", "zjs1"),
    # XQX (P1005: Pedro's printer)
    M("HP-LaserJet-P1005", "HP LaserJet P1005", "xqx", "sihpP1005.dl"),
    M("HP-LaserJet-P1006", "HP LaserJet P1006", "xqx", "sihpP1006.dl"),
    M("HP-LaserJet-P1007", "HP LaserJet P1007", "xqx", "sihpP1005.dl"),
    M("HP-LaserJet-P1008", "HP LaserJet P1008", "xqx", "sihpP1006.dl"),
    # HP's package used HP1006.acl for the P1009, and sent no firmware to
    # the P1505n (only to the P1505).
    M("HP-LaserJet-P1009", "HP LaserJet P1009", "xqx", "sihpP1006.dl"),
    M("HP-LaserJet-P1505", "HP LaserJet P1505", "xqx", "sihpP1505.dl"),
    M("HP-LaserJet-P1505n", "HP LaserJet P1505n", "xqx"),
    M("HP-LaserJet-M1005", "HP LaserJet M1005 MFP", "xqx",
      mdls=["HP LaserJet M1005", "HP LaserJet M1005 MFP"]),
    M("HP-LaserJet-M1120", "HP LaserJet M1120 MFP", "xqx"),
    M("HP-LaserJet-M1120n", "HP LaserJet M1120n MFP", "xqx"),
    M("HP-LaserJet-P2014", "HP LaserJet P2014", "xqx"),
    M("HP-LaserJet-P2014n", "HP LaserJet P2014n", "xqx"),
] + [
    M("HP-LaserJet-Pro-M%s" % n, "HP LaserJet Professional M%s MFP" % n, "xqx")
    for n in ["1132", "1134", "1136", "1137", "1138", "1139",
              "1212nf", "1213nf", "1214nfh", "1216nfh", "1217nfw",
              "1218nf", "1218nfs", "1218nfg", "1219nf", "1219nfs", "1219nfg"]
]

# HP's halftone for each model (a table in data/hp-halftone.txt, measured
# from HP's own filter for that model's family).  First match wins.
HALFTONES = [
    ("HP-LaserJet-Pro-P11", "p1102w"),
    ("HP-LaserJet-Pro-P15", "p1606dn"),
    ("HP-LaserJet-Pro-P16", "p1606dn"),
    ("HP-LaserJet-1022", "1022"),
    ("HP-LaserJet-M1319", "m1319f"),
    ("HP-LaserJet-P2035", "p2035"),
    ("HP-LaserJet-P100", "p1005"),
    ("HP-LaserJet-P1505", "p1505"),
    ("HP-LaserJet-M1005", "m1005"),
    ("HP-LaserJet-M1120", "m1120"),
    ("HP-LaserJet-P2014", "p2014"),
    ("HP-LaserJet-Pro-M11", "p1102w"),
    ("HP-LaserJet-Pro-M12", "p1102w"),
]


def halftone_for(stem):
    for prefix, table in HALFTONES:
        if stem.startswith(prefix):
            return table
    sys.exit("no halftone for %s" % stem)


# name, label, width pt, height pt
PAPERS = [
    ("Letter", "US Letter", 612, 792),
    ("Legal", "US Legal", 612, 1008),
    ("Executive", "Executive", 522, 756),
    ("A4", "A4", 595, 842),
    ("A5", "A5", 420, 595),
    ("B5", "JIS B5", 516, 729),
    ("Env10", "Envelope #10", 297, 684),
    ("EnvDL", "Envelope DL", 312, 624),
    ("EnvC5", "Envelope C5", 459, 649),
    ("EnvISOB5", "Envelope B5", 499, 709),
    ("EnvMonarch", "Envelope Monarch", 279, 540),
]
MARGIN = 12  # points; a little more than the clipped area (~4 mm)

MEDIA = [
    ("Plain", "Plain Paper"), ("Light", "Light Paper"),
    ("Heavy", "Heavy Paper"), ("Cardstock", "Cardstock"),
    ("Rough", "Rough Paper"), ("Recycled", "Recycled Paper"),
    ("Labels", "Labels"), ("Envelope", "Envelope"),
    ("Transparency", "Transparency"), ("Letterhead", "Letterhead"),
    ("Preprinted", "Preprinted"), ("Prepunched", "Prepunched"),
    ("Color", "Colored Paper"), ("Vellum", "Vellum"),
]


UTILITY = "/Library/Printers/hpjbig/hpjbig Printer Utility.app"
COMMAND_FILTER = "/Library/Printers/hpjbig/filter/commandtohpjbig"

def reports_levels(stem):
    """The P1100/P1560/P1600 series and the M1130/M1210 MFPs, whose
    settings interface lists the toner level (HP's PPDs used usbink)."""
    return stem.startswith(("HP-LaserJet-Pro-P1", "HP-LaserJet-Pro-M1"))

def status_style(stem):
    """How HP's filter for the model reported the printer's state: the
    P1100/P1560/P1600 and M1130/M1210 families used rastertozjs and its
    status table, the others rasterToHPZJS (see PrinterStatus.swift)."""
    return "p1100" if stem.startswith(("HP-LaserJet-Pro-P1", "HP-LaserJet-Pro-M1")) else "hpzjs"

def has_wifi(stem, cmd):
    """Models whose Wi-Fi the Printer Utility can set up over USB."""
    return "HTTP" in cmd.split(",") or stem.endswith(("M1217nfw", "M1218nfs"))

def ppd_text(stem, model, mdls, cmd, proto, firmware, version):
    lines = []
    a = lines.append
    a('*PPD-Adobe: "4.3"')
    a('*% Generated by scripts/gen-ppds.py - hp-laserjet-macos-arm64')
    a('*% Copyright (C) 2026 hp-laserjet-macos-arm64 contributors. Apache-2.0.')
    a('*FormatVersion: "4.3"')
    a('*FileVersion: "%s"' % version)
    a('*LanguageVersion: English')
    a('*LanguageEncoding: ISOLatin1')
    a('*PCFileName: "%s.PPD"' % stem.replace("-", "")[-8:].upper())
    a('*Manufacturer: "HP"')
    for m in dict.fromkeys([model] + mdls):
        a('*Product: "(%s)"' % m)
    a('*ModelName: "%s"' % model)
    short = model.replace("Professional", "Pro").replace(" MFP", "")
    assert len(short) <= 31, short
    a('*ShortNickName: "%s"' % short)
    a('*NickName: "%s, hpjbig %s"' % (model, version))
    for mdl in mdls:
        a('*1284DeviceID: "MFG:Hewlett-Packard;MDL:%s;CMD:%s;CLS:PRINTER;DES:%s;"'
          % (mdl, cmd, mdl))
    a('*PSVersion: "(3010.000) 0"')
    a('*LanguageLevel: "3"')
    a('*ColorDevice: False')
    a('*DefaultColorSpace: Gray')
    a('*FileSystem: False')
    a('*Throughput: "18"')
    a('*LandscapeOrientation: Plus90')
    a('*TTRasterizer: Type42')
    a('*cupsVersion: 2.2')
    a('*cupsModelNumber: %d' % {"zjs": 1, "xqx": 2, "zjs1": 3}[proto])
    a('*cupsManualCopies: True')
    a('*cupsFilter: "application/vnd.cups-raster 0 %s"' % FILTER)
    a('*hpjbigProtocol: "%s"' % proto)
    if firmware:
        a('*hpjbigFirmware: "%s"' % firmware)
    a('*hpjbigHalftone: "%s"' % halftone_for(stem))
    a('*hpjbigStatus: "%s"' % status_style(stem))
    if reports_levels(stem):
        # Supply levels, as HP's usbink reported them for these printers.
        a('*cupsFilter: "application/vnd.cups-command 100 %s"' % COMMAND_FILTER)
        a('*cupsCommands: "ReportLevels"')
        a('*cupsMarkerName black/Black: ""')
    if has_wifi(stem, cmd):
        # Printers & Scanners > Options & Supplies > Utility opens this,
        # the way it opened HP's utility for these printers.
        a('*APPrinterUtilityPath: "%s"' % UTILITY)
    a('')
    a('*OpenUI *ColorModel/Color Mode: PickOne')
    a('*OrderDependency: 10 AnySetup *ColorModel')
    a('*DefaultColorModel: Gray')
    a('*ColorModel Gray/Grayscale: "<</cupsColorSpace 0/cupsColorOrder 0'
      '/cupsBitsPerColor 8>>setpagedevice"')
    a('*CloseUI: *ColorModel')
    a('')
    a('*OpenUI *Resolution/Resolution: PickOne')
    a('*OrderDependency: 20 AnySetup *Resolution')
    a('*DefaultResolution: 600dpi')
    a('*Resolution 600dpi/600 dpi (sent as 1200x600): "<</HWResolution[600 600]>>setpagedevice"')
    a('*CloseUI: *Resolution')
    a('')
    a('*OpenUI *PageSize/Media Size: PickOne')
    a('*OrderDependency: 30 AnySetup *PageSize')
    a('*DefaultPageSize: Letter')
    for n, lbl, w, h in PAPERS:
        a('*PageSize %s/%s: "<</PageSize[%d %d]/ImagingBBox null>>setpagedevice"'
          % (n, lbl, w, h))
    a('*CloseUI: *PageSize')
    a('')
    a('*OpenUI *PageRegion/Media Size: PickOne')
    a('*OrderDependency: 30 AnySetup *PageRegion')
    a('*DefaultPageRegion: Letter')
    for n, lbl, w, h in PAPERS:
        a('*PageRegion %s/%s: "<</PageSize[%d %d]/ImagingBBox null>>setpagedevice"'
          % (n, lbl, w, h))
    a('*CloseUI: *PageRegion')
    a('')
    a('*DefaultImageableArea: Letter')
    for n, lbl, w, h in PAPERS:
        a('*ImageableArea %s/%s: "%d %d %d %d"'
          % (n, lbl, MARGIN, MARGIN, w - MARGIN, h - MARGIN))
    a('*DefaultPaperDimension: Letter')
    for n, lbl, w, h in PAPERS:
        a('*PaperDimension %s/%s: "%d %d"' % (n, lbl, w, h))
    a('')
    a('*OpenUI *InputSlot/Paper Source: PickOne')
    a('*OrderDependency: 40 AnySetup *InputSlot')
    a('*DefaultInputSlot: Auto')
    a('*InputSlot Auto/Automatic: ""')
    a('*InputSlot Tray1/Main Tray: ""')
    a('*InputSlot Manual/Manual Feed: ""')
    a('*CloseUI: *InputSlot')
    a('')
    a('*OpenUI *MediaType/Paper Type: PickOne')
    a('*OrderDependency: 50 AnySetup *MediaType')
    a('*DefaultMediaType: Plain')
    for n, lbl in MEDIA:
        a('*MediaType %s/%s: ""' % (n, lbl))
    a('*CloseUI: *MediaType')
    a('')
    a('*OpenUI *HPDensity/Print Density: PickOne')
    a('*OrderDependency: 60 AnySetup *HPDensity')
    a('*DefaultHPDensity: 3')
    for d, lbl in [(1, "1 (Lightest)"), (2, "2"), (3, "3 (Normal)"),
                   (4, "4"), (5, "5 (Darkest)")]:
        a('*HPDensity %d/%s: ""' % (d, lbl))
    a('*CloseUI: *HPDensity')
    a('')
    a('*OpenUI *HPEconoMode/EconoMode (Save Toner): Boolean')
    a('*OrderDependency: 61 AnySetup *HPEconoMode')
    a('*DefaultHPEconoMode: False')
    a('*HPEconoMode False/Off: ""')
    a('*HPEconoMode True/On: ""')
    a('*CloseUI: *HPEconoMode')
    a('')
    a('*OpenUI *HPHalftone/Halftoning: PickOne')
    a('*OrderDependency: 62 AnySetup *HPHalftone')
    a('*DefaultHPHalftone: HP')
    a('*HPHalftone HP/Standard (like the HP driver): ""')
    a('*HPHalftone Diffusion/Smooth (photos and grays): ""')
    a('*HPHalftone Threshold/Sharp (text only): ""')
    a('*CloseUI: *HPHalftone')
    if firmware:
        a('')
        a('*OpenUI *HPFirmwareDownload/Send Firmware When Needed: PickOne')
        a('*OrderDependency: 63 AnySetup *HPFirmwareDownload')
        a('*DefaultHPFirmwareDownload: Auto')
        a('*HPFirmwareDownload Auto/Automatic: ""')
        a('*HPFirmwareDownload Never/Never: ""')
        a('*CloseUI: *HPFirmwareDownload')
    a('')
    a('*DefaultFont: Courier')
    a('*Font Courier: Standard "(002.004S)" Standard ROM')
    a('*%% End of %s.ppd' % stem)
    return "\n".join(lines) + "\n"


def main():
    version = sys.argv[1] if len(sys.argv) > 1 else open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "VERSION")).read().strip()
    out = sys.argv[2] if len(sys.argv) > 2 else OUT
    os.makedirs(out, exist_ok=True)
    stems = [m[0] for m in MODELS]
    assert len(stems) == len(set(stems))
    for stem, model, mdls, cmd, proto, fw in MODELS:
        path = os.path.join(out, stem + ".ppd")
        with open(path, "w", encoding="latin-1") as f:
            f.write(ppd_text(stem, model, mdls, cmd, proto, fw, version))
        print(path)


if __name__ == "__main__":
    main()
