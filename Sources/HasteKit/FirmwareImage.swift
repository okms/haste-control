import Foundation
import Compression

/// A HyperX/Primax `.sfw` firmware package for the Nordic (nRF52) based
/// PF002 parts, decoded the same way HyperX's `FWUpdater.dll` does it.
/// See docs/FIRMWARE-UPDATE.md for the format and the provenance of every field.
///
///     0x000  "SFW" 02
///     0x004  u16 LE  CRC-16/CCITT-FALSE of bytes 0x006…end
///     0x006  250-byte XOR key
///     0x100  0x53-byte config: app VID/PID, version, bootloader VID/PID, chip family
///     0x153  payload: plain[i] = byte ^ key[i % 250] ^ 0x26  →  Intel HEX text
public struct FirmwareImage: Equatable {
    public enum ParseError: Error, LocalizedError, Equatable {
        case notSFW, headerChecksum, unsupportedChip(UInt8), badHex(Int, String),
             gap(UInt32, UInt32), empty, vectorTable, versionMismatch(String, String)

        public var errorDescription: String? {
            switch self {
            case .notSFW: "Not a HyperX .sfw firmware package."
            case .headerChecksum: "The .sfw checksum does not match (file corrupt or truncated)."
            case .unsupportedChip(let c): "Unsupported chip family \(c) (only the Nordic path, family 1, is implemented)."
            case .badHex(let line, let why): "Firmware HEX record \(line) is invalid: \(why)."
            case .gap(let want, let got): String(format: "Firmware data is not contiguous (expected 0x%X, got 0x%X).", want, got)
            case .empty: "The firmware package contains no data."
            case .vectorTable: "The decoded image does not start with a valid Cortex-M vector table."
            case .versionMismatch(let cfg, let usb): "Header says \(cfg) but the image's USB descriptor says \(usb)."
            }
        }
    }

    public static let chunkSize = 60
    static let keyLength = 250

    public let applicationVendorID: UInt16
    public let applicationProductID: UInt16
    public let bootloaderVendorID: UInt16
    public let bootloaderProductID: UInt16
    /// Config bytes 4…7 — the same four bytes the device returns for `a2 10`.
    public let versionBytes: [UInt8]
    public let chipFamily: UInt8
    /// Flash address of the first byte (0xA000 for the dongle app).
    public let startAddress: UInt32
    /// Application bytes, padded with 0xFF to a multiple of `chunkSize`.
    public let payload: [UInt8]
    /// Length before padding.
    public let dataLength: Int
    /// CRC-16/CCITT-FALSE over `payload` (what the bootloader verifies).
    public let crc: UInt16

    public var chunkCount: Int { payload.count / Self.chunkSize }
    public var version: String { Self.versionString(versionBytes) }
    /// Byte 0 of the version: 0x01 in the standalone updaters, 0xF1 in the
    /// images NGENUITY bundles (meaning unknown; not used for version ordering).
    public var buildFlag: UInt8 { versionBytes[0] }

    /// "4.1.0.7" from `01 07 41 01` (bytes 1 and 2 are BCD-ish nibbles).
    public static func versionString(_ b: [UInt8]) -> String {
        guard b.count >= 3 else { return "?" }
        return "\(b[2] >> 4).\(b[2] & 0xF).\(b[1] >> 4).\(b[1] & 0xF)"
    }

    /// Comparable form of a version (major, minor, patch, build).
    public static func versionKey(_ b: [UInt8]) -> Int {
        guard b.count >= 3 else { return 0 }
        return Int(b[2]) << 8 | Int(b[1])
    }

    public init(sfw d: [UInt8]) throws {
        guard d.count > 0x153, d[0] == 0x53, d[1] == 0x46, d[2] == 0x57, d[3] == 0x02 else { throw ParseError.notSFW }
        guard Self.crc16(d[6...]) == UInt16(d[4]) | UInt16(d[5]) << 8 else { throw ParseError.headerChecksum }
        let cfg = Array(d[0x100..<0x153])
        func le16(_ i: Int) -> UInt16 { UInt16(cfg[i]) | UInt16(cfg[i + 1]) << 8 }
        applicationVendorID = le16(0); applicationProductID = le16(2)
        versionBytes = Array(cfg[4..<8])
        bootloaderVendorID = le16(8); bootloaderProductID = le16(10)
        chipFamily = cfg[0x12]
        guard chipFamily == 1 else { throw ParseError.unsupportedChip(chipFamily) }

        let key = Array(d[6..<(6 + Self.keyLength)])
        var text = [UInt8](repeating: 0, count: d.count - 0x153)
        for i in 0..<text.count { text[i] = d[0x153 + i] ^ key[i % Self.keyLength] ^ 0x26 }

        var data: [UInt8] = []
        var base: UInt32 = 0, start: UInt32? = nil, next: UInt32 = 0
        var sawEOF = false
        let lines = text.split(whereSeparator: { $0 == 0x0A || $0 == 0x0D })
        for (n, raw) in lines.enumerated() where !raw.isEmpty && !sawEOF {
            guard raw.first == UInt8(ascii: ":"), raw.count >= 11, raw.count % 2 == 1,
                  let rec = Self.hexBytes(raw.dropFirst()) else { throw ParseError.badHex(n + 1, "not a HEX record") }
            let len = Int(rec[0])
            guard rec.count == len + 5 else { throw ParseError.badHex(n + 1, "length") }
            guard rec.reduce(0, { $0 &+ $1 }) == 0 else { throw ParseError.badHex(n + 1, "checksum") }
            let addr = UInt32(rec[1]) << 8 | UInt32(rec[2])
            let body = Array(rec[4..<(4 + len)])
            switch rec[3] {
            case 0:
                let abs = base + addr
                if let _ = start { guard abs == next else { throw ParseError.gap(next, abs) } } else { start = abs }
                data += body
                next = abs + UInt32(len)
            case 1: sawEOF = true
            case 4: guard len == 2 else { throw ParseError.badHex(n + 1, "type 4 length") }
                base = (UInt32(body[0]) << 8 | UInt32(body[1])) << 16
            case 5, 3: break  // start address — irrelevant for flashing
            default: throw ParseError.badHex(n + 1, "record type \(rec[3])")
            }
        }
        guard let start, !data.isEmpty, sawEOF else { throw ParseError.empty }

        // Cortex-M sanity: initial SP in RAM, reset vector Thumb and inside the image.
        func le32(_ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(data[i + $1]) << (8 * $1) } }
        let sp = le32(0), reset = le32(4)
        guard data.count >= 8, (0x2000_0000...0x2004_0000).contains(sp), reset & 1 == 1,
              (start..<(start + UInt32(data.count))).contains(reset & ~1) else { throw ParseError.vectorTable }

        // The USB device descriptor's bcdDevice must agree with the header version.
        if let r = Self.find([0x12, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x40, 0xF0, 0x03], in: data), r + 14 <= data.count {
            let bcd = UInt16(data[r + 12]) | UInt16(data[r + 13]) << 8
            let usb = "\(bcd >> 12).\((bcd >> 8) & 0xF).\((bcd >> 4) & 0xF).\(bcd & 0xF)"
            guard usb == Self.versionString(versionBytes) else {
                throw ParseError.versionMismatch(Self.versionString(versionBytes), usb)
            }
        }

        startAddress = start
        dataLength = data.count
        let padded = (data.count + Self.chunkSize - 1) / Self.chunkSize * Self.chunkSize
        payload = data + [UInt8](repeating: 0xFF, count: padded - data.count)
        crc = Self.crc16(payload[...])
    }

    /// Load a `.sfw`, or pull it out of a HyperX standalone updater `.exe`
    /// (PE resource RAR/140: 6×u32 header — sfw length, 0, 0, … — then one zlib
    /// stream whose first <sfw length> bytes are the package).
    public static func load(contentsOf url: URL) throws -> FirmwareImage {
        let bytes = [UInt8](try Data(contentsOf: url))
        if bytes.starts(with: [0x53, 0x46, 0x57, 0x02]) { return try FirmwareImage(sfw: bytes) }
        var i = 24
        while i + 2 < bytes.count {
            defer { i += 1 }
            guard bytes[i] == 0x78, bytes[i + 1] == 0x9C else { continue }
            func u32(_ o: Int) -> Int { (0..<4).reduce(0) { $0 | Int(bytes[o + $1]) << (8 * $1) } }
            let n0 = u32(i - 24), total = n0 + u32(i - 12) + u32(i - 8)
            guard u32(i - 20) == 0, u32(i - 16) == 0, (0x200..<(1 << 20)).contains(n0), total < (1 << 26),
                  let raw = Self.inflate(Array(bytes[(i + 2)...]), capacity: total), raw.count >= n0,
                  raw.starts(with: [0x53, 0x46, 0x57, 0x02]) else { continue }
            return try FirmwareImage(sfw: Array(raw[..<n0]))
        }
        throw ParseError.notSFW
    }

    static func inflate(_ src: [UInt8], capacity: Int) -> [UInt8]? {
        var dst = [UInt8](repeating: 0, count: capacity)
        let n = dst.withUnsafeMutableBufferPointer { d in
            src.withUnsafeBufferPointer { s in
                compression_decode_buffer(d.baseAddress!, capacity, s.baseAddress!, s.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n > 0 ? Array(dst[..<n]) : nil
    }

    public func chunk(_ i: Int) -> ArraySlice<UInt8> {
        payload[(i * Self.chunkSize)..<((i + 1) * Self.chunkSize)]
    }

    /// CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, no reflection) — FWUpdater.dll @0x100018C0.
    public static func crc16<C: Collection>(_ bytes: C) -> UInt16 where C.Element == UInt8 {
        var crc: UInt16 = 0xFFFF
        for b in bytes {
            crc ^= UInt16(b) << 8
            for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
        }
        return crc
    }

    static func hexBytes<C: Collection>(_ s: C) -> [UInt8]? where C.Element == UInt8 {
        func nib(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: c - 0x30
            case 0x41...0x46: c - 0x37
            case 0x61...0x66: c - 0x57
            default: nil
            }
        }
        var out: [UInt8] = [], hi: UInt8? = nil
        for c in s {
            guard let v = nib(c) else { return nil }
            if let h = hi { out.append(h << 4 | v); hi = nil } else { hi = v }
        }
        return hi == nil ? out : nil
    }

    static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i }
        return nil
    }
}

/// Packets of the Primax update protocol (vendor 64-byte output reports, same
/// channel as the configuration protocol). Reverse-engineered from
/// FWUpdater.dll and the dongle firmware's command table.
public enum FirmwareProtocol {
    /// Arm / disarm the update session (`a0 ea|da 5a a5`). Arming is RAM-only.
    public static func session(_ on: Bool) -> [UInt8] { pad([0xA0, on ? 0xEA : 0xDA, 0x5A, 0xA5]) }
    /// Ask the application for its version bytes → `a2 10 04 00 <4 bytes>`.
    public static let queryVersion = pad([0xA2, 0x10])
    /// Reboot the application into the bootloader (only honoured while armed).
    /// Point of no return: the app is marked invalid until a full update completes.
    public static let enterBootloader = pad([0xA1, 0x00, 0x4B, 0xB4, 0x94, 0x10, 0x98, 0x27, 0x24, 0x10, 0x00, 0x01])
    /// Bootloader: erase the application area.
    public static let erase = pad([0xA1, 0x03, 0x06, 0x00, 0x01, 0x03, 0x02, 0x01, 0x4D, 0x04])
    /// Bootloader: program 60-byte chunk `index`.
    public static func write(chunk index: Int, _ data: ArraySlice<UInt8>) -> [UInt8] {
        precondition(data.count == FirmwareImage.chunkSize && (0...0xFFFF).contains(index))
        return [0xA1, 0x04, UInt8(index & 0xFF), UInt8(index >> 8)] + data
    }
    /// Bootloader: compare the CRC of everything written; reply echoes it at [6…7].
    public static func verify(crc: UInt16) -> [UInt8] { pad([0xA1, 0x07, 0x02, 0x00, UInt8(crc & 0xFF), UInt8(crc >> 8)]) }
    /// Bootloader: mark the new application valid and start it.
    public static let activate = pad([0xA1, 0x02, 0x69, 0x96, 0x77, 0x66, 0x22, 0x33, 0x88, 0x99, 0xDD, 0xCC])

    /// `ec ac` at [4…5] = accepted. Any other `ec xx` is an error code.
    public static func isAck(_ r: [UInt8]) -> Bool { r.count > 5 && r[4] == 0xEC && r[5] == 0xAC }
    public static func errorCode(_ r: [UInt8]) -> UInt8? { r.count > 5 && r[4] == 0xEC && r[5] != 0xAC ? r[5] : nil }
    public static func verifyMatches(_ r: [UInt8], crc: UInt16) -> Bool {
        r.count > 7 && r[6] == UInt8(crc & 0xFF) && r[7] == UInt8(crc >> 8)
    }
    public static func parseVersion(_ r: [UInt8]) -> [UInt8]? {
        r.count >= 8 && r[0] == 0xA2 && r[1] == 0x10 && r[2] == 4 ? Array(r[4..<8]) : nil
    }

    static func pad(_ b: [UInt8]) -> [UInt8] { b + [UInt8](repeating: 0, count: 64 - b.count) }
}
