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

    func testDownloadWrap() throws {
        let elf: [UInt8] = [0x7f, 0x45, 0x4c, 0x46, 1, 2, 3, 4]
        let out = try HPDownload.wrap(elf)
        XCTAssertEqual(Array(out.prefix(2)), [0xbe, 0xef])
        XCTAssertEqual(out.count, 17 + 12 + elf.count + 4)
        XCTAssertThrowsError(try HPDownload.wrap([0x7f, 0x45, 0x4c, 0x46, 1]))
        XCTAssertThrowsError(try HPDownload.wrap(Array("junk".utf8)))
    }

    func testHexAndWords() {
        XCTAssertEqual(tohex("Hi!"), "486921")
        XCTAssertEqual(unhex("486f6d65"), "Home")
        XCTAssertEqual(unhex("Home"), "Home")
        XCTAssertEqual(unhex("0a41"), "?A")
        XCTAssertEqual(wordOnly("wpa2\"><x>"), "wpa2")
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

    func testJBIGBlankPage() {
        // An all-white page: the header says 128 lines per stripe and the
        // data ends with the end-of-stripe marker.
        var bitmap = [UInt8](repeating: 0, count: 256 / 8 * 300)
        let (bih, data) = JBIG.encode(bitmap: &bitmap, width: 256, height: 300, linesPerStripe: 128)
        XCTAssertEqual(bih.count, 20)
        XCTAssertEqual(bih[18], 0x03)
        XCTAssertEqual(bih[19], 0x5c)
        XCTAssertEqual(Array(data.suffix(2)), [0xff, 0x02])
    }

    func testPaper() {
        XCTAssertEqual(findPaper(name: "A4", widthPt: 0, heightPt: 0).paper.code, 9)
        XCTAssertEqual(findPaper(name: nil, widthPt: 612, heightPt: 1008).paper.code, 5)
        XCTAssertFalse(findPaper(name: nil, widthPt: 300, heightPt: 300).exact)
    }
}
