import Foundation
import IOKit.hid

/// Flashes a `FirmwareImage` using the Primax update protocol, mirroring
/// HyperX's FWUpdater.dll (see docs/FIRMWARE-UPDATE.md).
///
/// Uses its own IOHIDManager (independent of `HIDTransport`) and talks only to
/// the interface with 64-byte output reports — the same selection rule as the
/// Windows updater. Main-actor; the caller must spin `RunLoop.main`.
@MainActor
public final class FirmwareUpdater {
    public enum Stage: Equatable {
        case arming, enteringBootloader, waitingForBootloader, erasing
        case writing(done: Int, total: Int)
        case verifying, activating, waitingForApplication, done
    }

    public enum UpdateError: Error, LocalizedError {
        case noDevice, wrongDevice(String), timeout(String), rejected(String, [UInt8]),
             crcMismatch(expected: UInt16, reply: [UInt8]), io(String, Int32), versionCheck(String)

        public var errorDescription: String? {
            switch self {
            case .noDevice: "No dongle (application or bootloader) found."
            case .wrongDevice(let s): s
            case .timeout(let s): "Timed out: \(s)."
            case .rejected(let s, let r): "Device rejected \(s): \(r.hexTrimmed)"
            case .crcMismatch(let e, let r): String(format: "CRC mismatch (expected %04X): ", e) + r.hexTrimmed
            case .io(let s, let c): String(format: "USB error 0x%08X during %@", UInt32(bitPattern: c), s)
            case .versionCheck(let s): s
            }
        }
    }

    public enum Presence: Equatable { case application, bootloader, absent }

    public var log: ((String) -> Void)?
    public var trace: ((String) -> Void)?

    private let vendorID: Int
    private let appPID: Int
    private let bootPID: Int
    private let manager: IOHIDManager
    private var devices: [Int: IOHIDDevice] = [:]
    private var active: IOHIDDevice?
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var inbox: [[UInt8]] = []

    public init(vendorID: UInt16, applicationPID: UInt16, bootloaderPID: UInt16) {
        self.vendorID = Int(vendorID); appPID = Int(applicationPID); bootPID = Int(bootloaderPID)
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches = [appPID, bootPID].map {
            [kIOHIDVendorIDKey: self.vendorID, kIOHIDProductIDKey: $0] as CFDictionary
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            let me = Unmanaged<FirmwareUpdater>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.added(device) }
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            let me = Unmanaged<FirmwareUpdater>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.removed(device) }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    deinit {
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        buffer.deallocate()
    }

    public convenience init(image: FirmwareImage) {
        self.init(vendorID: image.applicationVendorID, applicationPID: image.applicationProductID,
                  bootloaderPID: image.bootloaderProductID)
    }

    // MARK: Devices

    private func prop(_ d: IOHIDDevice, _ key: String) -> Int { (IOHIDDeviceGetProperty(d, key as CFString) as? Int) ?? 0 }

    private func added(_ d: IOHIDDevice) {
        // FWUpdater.dll picks the interface whose OutputReportByteLength is 0x41 (64 + report ID).
        guard prop(d, kIOHIDMaxOutputReportSizeKey) == 64 else { return }
        let pid = prop(d, kIOHIDProductIDKey)
        trace?(String(format: "attach %04X:%04X (usage page %04X)", vendorID, pid, prop(d, kIOHIDPrimaryUsagePageKey)))
        devices[pid] = d
    }

    private func removed(_ d: IOHIDDevice) {
        for (k, v) in devices where v === d { devices[k] = nil; trace?(String(format: "detach %04X", k)) }
        if active === d { active = nil }
    }

    public var presence: Presence {
        devices[bootPID] != nil ? .bootloader : devices[appPID] != nil ? .application : .absent
    }

    /// Wait up to `timeout` for a device to enumerate.
    public func waitFor(_ p: Presence, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if presence == p { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return presence == p
    }

    private func use(_ pid: Int) throws {
        guard let d = devices[pid] else { throw UpdateError.noDevice }
        if active === d { return }
        active = d
        inbox.removeAll()
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(d, buffer, 64, { ctx, _, _, _, _, report, length in
            let me = Unmanaged<FirmwareUpdater>.fromOpaque(ctx!).takeUnretainedValue()
            let bytes = Array(UnsafeBufferPointer(start: report, count: length))
            MainActor.assumeIsolated { me.trace?("<- " + bytes.hexTrimmed); me.inbox.append(bytes) }
        }, ctx)
    }

    // MARK: I/O

    private func send(_ p: [UInt8], what: String) throws {
        guard let d = active else { throw UpdateError.noDevice }
        trace?("-> " + p.hexTrimmed)
        let r = p.withUnsafeBufferPointer { IOHIDDeviceSetReport(d, kIOHIDReportTypeOutput, 0, $0.baseAddress!, $0.count) }
        if r != kIOReturnSuccess { throw UpdateError.io(what, r) }
    }

    /// Clear stale input, send, and return the first report accepted by `match`.
    private func exchange(_ p: [UInt8], what: String, timeout: TimeInterval,
                          match: ([UInt8]) -> Bool) async throws -> [UInt8] {
        inbox.removeAll()
        try send(p, what: what)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            while !inbox.isEmpty {
                let r = inbox.removeFirst()
                if match(r) { return r }
            }
            if active == nil { throw UpdateError.timeout("\(what) (device disappeared)") }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        throw UpdateError.timeout(what)
    }

    /// Application replies echo the request's first two bytes (unsolicited
    /// `ff 03` pushes from the mouse are skipped).
    private func echo(_ p: [UInt8]) -> ([UInt8]) -> Bool { { r in r.count > 1 && r[0] == p[0] && r[1] == p[1] } }

    /// Read-only: ask the application for its version bytes (`a2 10`).
    public func applicationVersion() async throws -> [UInt8] {
        try use(appPID)
        let r = try await exchange(FirmwareProtocol.queryVersion, what: "version query", timeout: 2, match: echo(FirmwareProtocol.queryVersion))
        guard let v = FirmwareProtocol.parseVersion(r) else { throw UpdateError.rejected("version query", r) }
        return v
    }

    /// Arm then immediately disarm the update session on the application.
    /// RAM-only and reversible; proves the update channel answers.
    public func handshake() async throws -> (armed: [UInt8], disarmed: [UInt8]) {
        try use(appPID)
        let on = FirmwareProtocol.session(true), off = FirmwareProtocol.session(false)
        let a = try await exchange(on, what: "arm", timeout: 5, match: echo(on))
        let b = try await exchange(off, what: "disarm", timeout: 5, match: echo(off))
        guard FirmwareProtocol.isAck(a) else { throw UpdateError.rejected("arm", a) }
        guard FirmwareProtocol.isAck(b) else { throw UpdateError.rejected("disarm", b) }
        return (a, b)
    }

    // MARK: Update

    /// Run the full update. If the bootloader is already present (an earlier
    /// attempt was interrupted) it resumes from the erase step, like FWUpdater.dll.
    public func update(_ image: FirmwareImage, progress: (Stage) -> Void) async throws {
        if presence == .application {
            try use(appPID)
            progress(.arming)
            let on = FirmwareProtocol.session(true)
            let a = try await exchange(on, what: "arm", timeout: 5, match: echo(on))
            guard FirmwareProtocol.isAck(a) else { throw UpdateError.rejected("arm", a) }
            progress(.enteringBootloader)
            // The application resets inside the handler, so no reply is expected.
            try send(FirmwareProtocol.enterBootloader, what: "enter bootloader")
            active = nil
            progress(.waitingForBootloader)
            guard await waitFor(.bootloader, timeout: 30) else {
                throw UpdateError.timeout(String(format: "bootloader %04X:%04X did not appear", vendorID, bootPID))
            }
        }
        guard presence == .bootloader else { throw UpdateError.noDevice }
        try use(bootPID)

        // FWUpdater drains input for 1 s, then arms the bootloader session.
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        progress(.arming)
        let armReply = try await exchange(FirmwareProtocol.session(true), what: "bootloader arm", timeout: 5) { _ in true }
        log?("bootloader arm reply: \(armReply.hexTrimmed)")

        progress(.erasing)
        let e = try await exchange(FirmwareProtocol.erase, what: "erase", timeout: 20) { _ in true }
        guard FirmwareProtocol.isAck(e) else { throw UpdateError.rejected("erase", e) }

        let total = image.chunkCount
        for i in 0..<total {
            let w = try await exchange(FirmwareProtocol.write(chunk: i, image.chunk(i)),
                                       what: "write chunk \(i)", timeout: 5) { _ in true }
            guard FirmwareProtocol.isAck(w) else { throw UpdateError.rejected("chunk \(i)", w) }
            if i % 20 == 0 || i == total - 1 { progress(.writing(done: i + 1, total: total)) }
        }

        progress(.verifying)
        let v = try await exchange(FirmwareProtocol.verify(crc: image.crc), what: "verify", timeout: 5) { _ in true }
        guard FirmwareProtocol.verifyMatches(v, crc: image.crc) else { throw UpdateError.crcMismatch(expected: image.crc, reply: v) }

        progress(.activating)
        let act = try await exchange(FirmwareProtocol.activate, what: "activate", timeout: 5) { _ in true }
        guard FirmwareProtocol.isAck(act) else { throw UpdateError.rejected("activate", act) }
        active = nil

        progress(.waitingForApplication)
        guard await waitFor(.application, timeout: 30) else {
            throw UpdateError.timeout("the updated application did not come back (unplug and replug the dongle)")
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        let now = try await applicationVersion()
        guard now == image.versionBytes else {
            throw UpdateError.versionCheck("device reports \(FirmwareImage.versionString(now)) after update, expected \(image.version)")
        }
        progress(.done)
    }
}
