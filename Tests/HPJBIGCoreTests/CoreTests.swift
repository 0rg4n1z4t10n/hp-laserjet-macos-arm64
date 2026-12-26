// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import HPJBIGCore

final class CoreTests: XCTestCase {
    func testFirmwareChoice() {
        XCTAssertEqual(FirmwareModels.firmware(forDeviceID: "MFG:Hewlett-Packard;MDL:HP LaserJet P1005;"), "sihpP1005.dl")
        XCTAssertEqual(FirmwareModels.firmware(forDeviceID: "MFG:HP;MDL:HP LaserJet P1009;CLS:PRINTER;"), "sihpP1006.dl")
        XCTAssertNil(FirmwareModels.firmware(forDeviceID: "MFG:HP;MDL:HP LaserJet P1505n;"))
        XCTAssertEqual(FirmwareModels.firmware(forDeviceID: "MDL:HP LaserJet P1505;"), "sihpP1505.dl")
        XCTAssertNil(FirmwareModels.firmware(forDeviceID: "MFG:HP;MDL:HP LaserJet Professional P1102w;"))
        // a model name outside the MDL field does not count
        XCTAssertNil(FirmwareModels.firmware(forDeviceID: "MDL:Other;DES:P1005;"))
    }

    func testBackendLine() {
        let d = BackendDevice(line: "direct usb://HP/LaserJet%20P1005?serial=X \"HP LaserJet P1005\" \"HP LaserJet P1005 USB X\" \"MFG:HP;MDL:HP LaserJet P1005;\" \"\"")
        XCTAssertEqual(d?.uri, "usb://HP/LaserJet%20P1005?serial=X")
        XCTAssertEqual(d?.deviceID, "MFG:HP;MDL:HP LaserJet P1005;")
        XCTAssertNil(BackendDevice(line: "network socket \"Unknown\" \"AppSocket\""))
    }

    func testHexAndWords() {
        XCTAssertEqual(tohex("Hi!"), "486921")
        XCTAssertEqual(unhex("486f6d65"), "Home")
        XCTAssertEqual(unhex("Home"), "Home")
        XCTAssertEqual(unhex("0a41"), "?A")
        XCTAssertEqual(wordOnly("wpa2\"><x>"), "wpa2")
    }

    func testJoinSpellings() {
        func pairs(_ c: [(encryption: String, auth: String)]) -> [String] { c.map { "\($0.encryption)/\($0.auth)" } }
        XCTAssertEqual(pairs(joinCandidates(scanned: "WPA2", saved: ("wpa", "wpa"))), ["WPA2/WPA2", "wpa/wpa", "wpa2/wpa2"])
        XCTAssertEqual(pairs(joinCandidates(scanned: "WPA_PSK", saved: ("WPA2", "wpa2Psk"))),
                       ["WPA_PSK/WPA_PSK", "WPA2/wpa2Psk", "wpa/wpa", "wpa2/wpa2"])
        XCTAssertEqual(pairs(joinCandidates(scanned: "wpa", saved: nil)), ["wpa/wpa", "wpa2/wpa2"])
        XCTAssertEqual(pairs(joinCandidates(scanned: "none", saved: ("wpa", "wpa"))), ["none/open"])
        XCTAssertEqual(pairs(joinCandidates(scanned: "WEP", saved: ("wpa", "wpa"))), ["WEP/WEP", "wep/wep"])
        XCTAssertEqual(securityKind("Open"), .open)
        XCTAssertEqual(redactSecrets("<a><wifi:PassPhrase>6162</wifi:PassPhrase><b:WepKey/><c:Ssid>41</c:Ssid></a>"),
                       "<a><wifi:PassPhrase>(hidden)</wifi:PassPhrase><b:WepKey/><c:Ssid>41</c:Ssid></a>")
        XCTAssertEqual(replyReason(Array("<html><body><h1>400 Bad\r\nRequest</h1><p>bad EncryptionType</p></body></html>".utf8)),
                       "400 Bad Request bad EncryptionType")
    }

    func testQueues() {
        let o = QueueParsing.parseOptions("copies=1 device-uri=usb://HP/P%201102w?serial=X1 "
            + "printer-info='HP LaserJet P 1102w' printer-make-and-model='HP LaserJet Professional P1102w, hpjbig 0.2.9' "
            + "printer-location=Desk\\ 2 printer-type=4180\n")
        XCTAssertEqual(o["device-uri"], "usb://HP/P%201102w?serial=X1")
        XCTAssertEqual(o["printer-info"], "HP LaserJet P 1102w")
        XCTAssertEqual(o["printer-make-and-model"], "HP LaserJet Professional P1102w, hpjbig 0.2.9")
        XCTAssertEqual(o["printer-location"], "Desk 2")
        XCTAssertEqual(o["printer-type"], "4180")
        let a = PrinterQueue(name: "HP_P1102w", info: "HP P1102w", model: o["printer-make-and-model"]!, uri: "usb://x")
        let b = PrinterQueue(name: "P1005", info: "", model: "HP LaserJet P1005, hpjbig 0.2.9", uri: "usb://y")
        XCTAssertTrue(a.hasWifi)
        XCTAssertFalse(b.hasWifi)
        XCTAssertTrue(PrinterQueue(name: "m", info: "", model: "HP LaserJet Professional M1217nfw MFP, hpjbig", uri: "").hasWifi)
        XCTAssertEqual(QueueParsing.named(["ipp://localhost/printers/P1005"], in: [a, b])?.name, "P1005")
        XCTAssertEqual(QueueParsing.named(["/private/etc/cups/ppd/HP_P1102w.ppd"], in: [a, b])?.name, "HP_P1102w")
        XCTAssertEqual(QueueParsing.named(["HP P1102w"], in: [a, b])?.name, "HP_P1102w")
        XCTAssertNil(QueueParsing.named(["something else"], in: [a, b]))
    }

    func testXML() {
        let b = Array("<a:List><a:Item><n:Name> Wifi0 </n:Name></a:Item><a:Item><n:Name>Eth</n:Name><e/></a:Item></a:List>".utf8)
        var p = 0
        var names: [String] = []
        while let (c, next) = xmlElement(b, p, b.count, "Item") {
            names.append(xmlText(b, c.start, c.end, "Name") ?? "-")
            p = next
        }
        XCTAssertEqual(names, ["Wifi0", "Eth"])
        XCTAssertNotNil(xmlElement(b, 0, b.count, "e"))
    }

    func testReplyComplete() {
        XCTAssertFalse(replyComplete(Array("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc".utf8)))
        XCTAssertTrue(replyComplete(Array("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabcde".utf8)))
        XCTAssertTrue(replyComplete(Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n".utf8)))
        XCTAssertTrue(replyComplete(Array("HTTP/1.1 204 No Content\r\n\r\n".utf8)))
    }

    func testFoo2zjsCommand() {
        let t = MarginTable(text: "zjs 1 192 96 192 96\nxqx 1 177 84 177 84\nnonsense\n")
        XCTAssertEqual(t.margins(.zjs1, paperCode: 1), Margins(ulx: 192, uly: 96, lrx: 192, lry: 96))
        XCTAssertEqual(t.margins(.xqx, paperCode: 1), Margins(ulx: 177, uly: 84, lrx: 177, lry: 84))
        XCTAssertNil(t.margins(.xqx, paperCode: 9))
        var s = JobSettings()
        s.economode = true
        let z = foo2zjsCommand(s, paperCode: 1, width: 10200, height: 6600, margins: t.margins(.zjs, paperCode: 1)!)
        XCTAssertEqual(z.program, "foo2zjs")
        XCTAssertEqual(z.arguments, ["-r1200x600", "-g10200x6600", "-p1", "-m1", "-n1", "-d1", "-s7",
                                     "-z2", "-P", "-L0", "-u192x96", "-l192x96", "-T3", "-t"])
        s.language = .xqx
        s.economode = false
        let x = foo2zjsCommand(s, paperCode: 1, width: 10200, height: 6600, margins: t.margins(.xqx, paperCode: 1)!)
        XCTAssertEqual(x.program, "foo2xqx")
        XCTAssertEqual(x.arguments, ["-r1200x600", "-g10200x6600", "-p1", "-m1", "-n1", "-d1", "-s7",
                                     "-u177x84", "-l177x84", "-T3"])
    }

    func testPaper() {
        XCTAssertEqual(findPaper(name: "A4", widthPt: 0, heightPt: 0).paper.code, 9)
        XCTAssertEqual(findPaper(name: nil, widthPt: 612, heightPt: 1008).paper.code, 5)
        XCTAssertFalse(findPaper(name: nil, widthPt: 300, heightPt: 300).exact)
    }
}

final class StatusTests: XCTestCase {
    func testPJLOutOfPaperAndBack() {
        var split = PJLReplySplitter()
        var tr = PJLStateTracker()
        let paperOut = Array("@PJL USTATUS DEVICE\r\nCODE=41101\r\nDISPLAY=\"Load paper\"\r\nONLINE=FALSE\r\n\u{0c}".utf8)
        // Arrives in two pieces.
        XCTAssertEqual(split.feed(Array(paperOut[0..<10])), [])
        let msgs = split.feed(Array(paperOut[10...]))
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0].code, 41101)
        XCTAssertEqual(msgs[0].display, "Load paper")
        // HP's driver called 411xx "manual feed" and set media-needed.
        XCTAssertEqual(tr.handle(msgs[0]), ["INFO: Manual feed: load paper in the manual feed tray and press the Go button.", "STATE: +media-needed-error"])
        XCTAssertTrue(tr.stopped)
        // Out of paper next: HP cleared the old reason and set the new one.
        let out = split.feed(Array("@PJL USTATUS DEVICE\r\nCODE=41002\r\n\u{0c}".utf8))
        XCTAssertEqual(tr.handle(out[0]), ["INFO: Out of paper or misfeed: add or reload paper and press the Go button.", "STATE: -media-needed-error", "STATE: +media-empty-error"])
        XCTAssertEqual(tr.handle(out[0]), [])
        let ready = split.feed(Array("@PJL USTATUS DEVICE\r\nCODE=10023\r\nDISPLAY=\"Printing\"\r\nONLINE=TRUE\r\n\u{0c}".utf8))
        XCTAssertEqual(tr.handle(ready[0]), ["INFO: Printer ready", "STATE: -media-empty-error"])
        XCTAssertFalse(tr.stopped)
        let end = split.feed(Array("@PJL USTATUS JOB\r\nEND\r\nNAME=\"\"\r\nPAGES=1\r\n\u{0c}".utf8))
        XCTAssertEqual(tr.handle(end[0]), [])
        XCTAssertTrue(tr.jobEnded)
        XCTAssertEqual(tr.clearAll(), [])
    }

    func testPJLJamAndClear() {
        var tr = PJLStateTracker()
        var split = PJLReplySplitter()
        let m = split.feed(Array("garbage@PJL INFO STATUS\nCODE=42000\nONLINE=FALSE\n\u{0c}".utf8))
        XCTAssertEqual(tr.handle(m[0]), ["INFO: Paper jam where the paper goes in: remove the jammed paper and close the print cartridge door.", "STATE: +media-jam-error"])
        XCTAssertEqual(tr.clearAll(), ["STATE: -media-jam-error"])
        XCTAssertEqual(pjlCondition(10001), .ready)
        // HP's table, code by code.
        XCTAssertEqual(pjlCondition(40021), .error("cover-open"))
        XCTAssertEqual(pjlCondition(42005), .error("cover-open"))
        XCTAssertEqual(pjlCondition(42003), .error("media-jam"))
        XCTAssertEqual(pjlCondition(40600), .error("toner-empty"))
        XCTAssertEqual(pjlCondition(40121), .error("media-needed"))
        XCTAssertEqual(pjlCondition(41150), .error("media-needed"))
        XCTAssertEqual(pjlCondition(41003), .error("media-empty"))
        XCTAssertEqual(pjlCondition(50007), .error("connecting-to-device"))
        XCTAssertEqual(pjlCondition(10006), .warning("toner-low"))
        for (_, c) in hpStatusTable where c != "PrinterReady" {
            XCTAssertNotNil(hpStateReasons[c], c)
            XCTAssertEqual(hpConditionMessages[c] == nil, c == "DoorOpen", c)
        }
    }

    func testHPZJSReasons() {
        // rasterToHPZJS's printerStateReasonsForCode:, code by code.
        XCTAssertEqual(hpzjsReasons(10006), ["toner-low-warning"])
        XCTAssertEqual(hpzjsReasons(10200), ["toner-low-warning"])
        XCTAssertEqual(hpzjsReasons(10212), ["toner-low-warning"])
        XCTAssertEqual(hpzjsReasons(10204), ["other", "com.hp.10204"])
        XCTAssertEqual(hpzjsReasons(10309), ["toner-empty-error"])
        XCTAssertEqual(hpzjsReasons(40021), ["cover-open-error"])
        XCTAssertEqual(hpzjsReasons(40022), ["media-jam-error"])
        XCTAssertEqual(hpzjsReasons(40038), ["toner-empty-error"])
        XCTAssertEqual(hpzjsReasons(40203), ["toner-low-warning"])
        XCTAssertEqual(hpzjsReasons(40310), ["toner-empty-error"])
        XCTAssertEqual(hpzjsReasons(40807), ["toner-low-warning"])
        XCTAssertEqual(hpzjsReasons(40900), ["toner-empty-error"])
        XCTAssertEqual(hpzjsReasons(40600), ["other-error", "com.hp.40600-error"])
        XCTAssertEqual(hpzjsReasons(41002), ["media-empty-error"])
        XCTAssertEqual(hpzjsReasons(41101), ["media-empty-error"])
        XCTAssertEqual(hpzjsReasons(42000), ["media-jam-error"])
        XCTAssertEqual(hpzjsReasons(44005), ["media-jam-error"])
        XCTAssertEqual(hpzjsReasons(25000), ["other-warning", "com.hp.25000-warning"])
        XCTAssertEqual(hpzjsReasons(50007), ["other", "com.hp.50007"])
    }

    func testHPZJSTracker() {
        var tr = PJLStateTracker(style: .hpzjs)
        var split = PJLReplySplitter()
        func dev(_ code: Int) -> PJLMessage {
            split.feed(Array("@PJL USTATUS DEVICE\r\nCODE=\(code)\r\n\u{0c}".utf8))[0]
        }
        // Reasons add up: HP didn't clear one when the next came.
        XCTAssertEqual(tr.handle(dev(10006)), ["STATE: +toner-low-warning"])
        XCTAssertFalse(tr.stopped)
        XCTAssertEqual(tr.handle(dev(41002)), ["STATE: +media-empty-error"])
        XCTAssertTrue(tr.stopped)
        XCTAssertEqual(tr.handle(dev(40021)), ["STATE: +cover-open-error"])
        XCTAssertEqual(tr.handle(dev(41101)), [])
        // Ready clears the errors, not the warning.
        XCTAssertEqual(tr.handle(dev(10023)), ["STATE: -cover-open-error,media-empty-error"])
        XCTAssertFalse(tr.stopped)
        XCTAssertEqual(tr.handle(dev(10002)), ["STATE: +com.hp.10002,other"])
        // The end of the job clears everything.
        XCTAssertEqual(tr.clearAll(), ["STATE: -com.hp.10002,other,toner-low-warning"])
        XCTAssertEqual(HPStatusStyle.forProtocol(.xqx), .hpzjs)
        XCTAssertEqual(HPStatusStyle.forProtocol(.zjs), .p1100)
    }

    func testSupplies() {
        let xml = Array("""
        <?xml version="1.0"?><ccdyn:ConsumableConfigDyn xmlns:ccdyn="x" xmlns:dd="y">
        <ccdyn:ConsumableInfo><dd:ConsumableLabelCode>K</dd:ConsumableLabelCode>
        <dd:ConsumablePercentageLevelRemaining>63</dd:ConsumablePercentageLevelRemaining>
        <ccdyn:ConsumableLifeState><dd:ConsumableState>ok</dd:ConsumableState>
        <dd:MeasuredQuantityState>positive</dd:MeasuredQuantityState></ccdyn:ConsumableLifeState>
        <dd:ConsumableTypeEnum>toner</dd:ConsumableTypeEnum><dd:MarkerColor>Black</dd:MarkerColor>
        <dd:ProductNumber>CE285A</dd:ProductNumber></ccdyn:ConsumableInfo></ccdyn:ConsumableConfigDyn>
        """.utf8)
        let s = parseSupplies(xml)
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s[0].level, 63)
        XCTAssertEqual(s[0].productNumber, "CE285A")
        XCTAssertEqual(markerLines(s).first,
                       "ATTR: marker-colors=#000000 marker-levels=63 marker-low-levels=10 marker-high-levels=100 marker-names=Black marker-types=toner")
        // A level the printer can't measure is unknown, not empty.
        var t = s[0]; t.level = 0; t.quantityState = "unknown"; t.state = "ok"
        XCTAssertTrue(markerLines([t])[0].contains("marker-levels=-3"))
        XCTAssertEqual(markerLines([]), [])
    }
}
