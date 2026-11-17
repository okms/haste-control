import Testing
@testable import HasteKit

// Firmware images are proprietary and never committed, so these tests build a
// synthetic .sfw with the same layout HyperX's FWUpdater.dll expects.

private func ihexRecord(_ type: UInt8, _ addr: UInt16, _ data: [UInt8]) -> String {
    let body = [UInt8(data.count), UInt8(addr >> 8), UInt8(addr & 0xFF), type] + data
    let sum = UInt8(truncatingIfNeeded: 0x100 - Int(body.reduce(0) { $0 &+ $1 }))
    return ":" + (body + [sum]).map { String(format: "%02X", $0) }.joined() + "\r\n"
}

/// A fake dongle app at 0xA000: vector table + a USB device descriptor whose
/// bcdDevice is 0x4107, padded to `size` bytes.
private func fakeApp(size: Int = 150, bcd: UInt16 = 0x4107) -> [UInt8] {
    var app: [UInt8] = [0x08, 0x2F, 0x00, 0x20, 0x51, 0xA0, 0x00, 0x00]  // SP 0x20002F08, reset 0xA051
    app += [0x12, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x40, 0xF0, 0x03, 0x8E, 0x02, UInt8(bcd & 0xFF), UInt8(bcd >> 8)]
    while app.count < size { app.append(UInt8(app.count & 0xFF)) }
    return app
}

private func makeSFW(app: [UInt8], version: [UInt8] = [0x01, 0x07, 0x41, 0x01], chip: UInt8 = 1,
                     gapAfter: Int? = nil) -> [UInt8] {
    var hex = ihexRecord(4, 0, [0x00, 0x00])
    var off = 0
    while off < app.count {
        let n = min(16, app.count - off)
        var addr = 0xA000 + off
        if let g = gapAfter, off >= g { addr += 0x100 }
        hex += ihexRecord(0, UInt16(addr), Array(app[off..<(off + n)]))
        off += n
    }
    hex += ihexRecord(5, 0, [0x00, 0x00, 0xA0, 0xF9]) + ihexRecord(1, 0, [])
    let text = Array(hex.utf8)
    let key = (0..<250).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
    var cfg = [UInt8](repeating: 0, count: 0x53)
    cfg[0...11] = [0xF0, 0x03, 0x8E, 0x02] + version + [0xF0, 0x03, 0x8E, 0x03]
    cfg[0x12] = chip
    var f: [UInt8] = [0x53, 0x46, 0x57, 0x02, 0, 0] + key + cfg
    f += text.enumerated().map { $1 ^ key[$0 % 250] ^ 0x26 }
    let crc = FirmwareImage.crc16(f[6...])
    f[4] = UInt8(crc & 0xFF); f[5] = UInt8(crc >> 8)
    return f
}

@Test func crc16MatchesCCITTFalseCheckValue() {
    #expect(FirmwareImage.crc16(Array("123456789".utf8)) == 0x29B1)
}

@Test func parsesSyntheticPackage() throws {
    let app = fakeApp()
    let img = try FirmwareImage(sfw: makeSFW(app: app))
    #expect(img.applicationVendorID == 0x03F0 && img.applicationProductID == 0x028E)
    #expect(img.bootloaderProductID == 0x038E)
    #expect(img.version == "4.1.0.7")
    #expect(img.startAddress == 0xA000)
    #expect(img.dataLength == 150)
    #expect(img.payload.count == 180 && img.chunkCount == 3)
    #expect(Array(img.payload.prefix(150)) == app)
    // (no `$0` closures inside #expect: the CLT TestingMacros plugin crashes on them)
    let padding = Array(img.payload.suffix(30))
    #expect(padding == [UInt8](repeating: 0xFF, count: 30))
    #expect(img.crc == FirmwareImage.crc16(img.payload))
}

@Test func rejectsCorruptPackages() {
    var bad = makeSFW(app: fakeApp())
    bad[0x200] ^= 1
    #expect(throws: FirmwareImage.ParseError.headerChecksum) { try FirmwareImage(sfw: bad) }
    #expect(throws: FirmwareImage.ParseError.unsupportedChip(2)) { try FirmwareImage(sfw: makeSFW(app: fakeApp(), chip: 2)) }
    #expect(throws: FirmwareImage.ParseError.gap(0xA000 + 64, 0xA000 + 64 + 0x100)) {
        try FirmwareImage(sfw: makeSFW(app: fakeApp(), gapAfter: 64))
    }
    #expect(throws: FirmwareImage.ParseError.versionMismatch("4.1.0.7", "4.1.0.6")) {
        try FirmwareImage(sfw: makeSFW(app: fakeApp(bcd: 0x4106)))
    }
    #expect(throws: FirmwareImage.ParseError.notSFW) { try FirmwareImage(sfw: Array("hello".utf8)) }
}

@Test func versionOrdering() {
    #expect(FirmwareImage.versionString([0xF1, 0x06, 0x41, 0x01]) == "4.1.0.6")
    #expect(FirmwareImage.versionKey([0x01, 0x07, 0x41, 0x01]) > FirmwareImage.versionKey([0xF1, 0x06, 0x41, 0x01]))
}

// MARK: - Packets (byte strings from FWUpdater.dll and the dongle's command table)

@Test func updatePacketsMatchVendorUpdater() throws {
    #expect(FirmwareProtocol.session(true) == pkt("a0ea5aa5"))
    #expect(FirmwareProtocol.session(false) == pkt("a0da5aa5"))
    #expect(FirmwareProtocol.queryVersion == pkt("a210"))
    #expect(FirmwareProtocol.enterBootloader == pkt("a1004bb494109827241000 01"))
    #expect(FirmwareProtocol.erase == pkt("a1030600010302014d04"))
    #expect(FirmwareProtocol.verify(crc: 0xB533) == pkt("a107020033b5"))
    #expect(FirmwareProtocol.activate == pkt("a102699677662233889 9ddcc"))
    let img = try FirmwareImage(sfw: makeSFW(app: fakeApp()))
    let w = FirmwareProtocol.write(chunk: 0x0102, img.chunk(2))
    #expect(w.count == 64)
    #expect(Array(w.prefix(4)) == [0xA1, 0x04, 0x02, 0x01])
    #expect(Array(w.dropFirst(4)) == Array(img.chunk(2)))
}

@Test func parsesUpdateReplies() {
    // Live reply from the dongle (fw 4.1.0.6) on 2026-11-17.
    #expect(FirmwareProtocol.parseVersion(pkt("a2100400f1064101")) == [0xF1, 0x06, 0x41, 0x01])
    #expect(FirmwareProtocol.isAck(pkt("a0ea0300ecac")))
    #expect(!FirmwareProtocol.isAck(pkt("a1030300ecfe")))
    #expect(FirmwareProtocol.errorCode(pkt("a1030300ecfe")) == 0xFE)
    #expect(FirmwareProtocol.verifyMatches(pkt("a10702000000 33b5"), crc: 0xB533))
}
