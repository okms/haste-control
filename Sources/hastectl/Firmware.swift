import Foundation
import HasteKit

// `hastectl fw …` — firmware inspection and update (dongle only so far).

let firmwareUsage = """
usage: hastectl fw <command>

  fw info <file>             decode a .sfw or HyperX updater .exe (offline)
  fw probe [file]            find the dongle/bootloader and read its version (read-only)
  fw handshake               arm + disarm the update session (RAM-only, reversible)
  fw flash <file> --yes      update the dongle
       [--allow-downgrade]   permit an older or equal version

The flash puts the dongle into its bootloader. It stays there (no wireless)
until an update completes. Re-running `fw flash` resumes from the bootloader.
"""

private func err(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

private func otherClientsRunning() -> [String] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-lf", "HasteBar|NGenuity|hxprobe"]
    let pipe = Pipe(); p.standardOutput = pipe
    try? p.run(); p.waitUntilExit()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return out.split(separator: "\n").map(String.init).filter { !$0.contains("pgrep") }
}

private func describe(_ img: FirmwareImage) {
    print(String(format: "Target:     %04X:%04X (bootloader %04X:%04X)", img.applicationVendorID, img.applicationProductID,
                 img.bootloaderVendorID, img.bootloaderProductID))
    print("Version:    \(img.version)   bytes \(img.versionBytes.hex)")
    print(String(format: "Image:      0x%X…0x%X, %d bytes → %d chunks of %d, CRC-16 %04X", img.startAddress,
                 img.startAddress + UInt32(img.dataLength), img.dataLength, img.chunkCount, FirmwareImage.chunkSize, img.crc))
}

@MainActor
func firmwareCommand(_ args: [String], trace: Bool) async -> Int32 {
    var args = args
    let yes = args.contains("--yes"), allowDowngrade = args.contains("--allow-downgrade")
    args.removeAll { $0.hasPrefix("--") }
    let cmd = args.first ?? ""
    let file = args.dropFirst().first

    var image: FirmwareImage?
    if let file {
        do { image = try FirmwareImage.load(contentsOf: URL(fileURLWithPath: file)) } catch {
            err("hastectl: \(file): \(error.localizedDescription)"); return 1
        }
    }
    if cmd == "info" {
        guard let image else { err("fw info <file>"); return 64 }
        describe(image); return 0
    }

    // Default to the dongle's IDs when no image is given.
    let up = image.map { FirmwareUpdater(image: $0) }
        ?? FirmwareUpdater(vendorID: 0x03F0, applicationPID: 0x028E, bootloaderPID: 0x038E)
    if trace { up.trace = { err($0) } }
    up.log = { print($0) }
    for _ in 0..<30 where up.presence == .absent { try? await Task.sleep(nanoseconds: 50_000_000) }

    do {
        switch cmd {
        case "probe":
            switch up.presence {
            case .absent: print("No dongle or bootloader found."); return 2
            case .bootloader: print("Bootloader present — a previous update did not finish. Run `hastectl fw flash <file> --yes`.")
            case .application:
                let v = try await up.applicationVersion()
                print("Dongle application \(FirmwareImage.versionString(v))   (a2 10 → \(v.hex))")
                if let image {
                    let cmp = FirmwareImage.versionKey(image.versionBytes) - FirmwareImage.versionKey(v)
                    print("Image \(image.version): " + (cmp > 0 ? "newer — update available" : cmp == 0 ? "same version" : "older"))
                }
            }
        case "handshake":
            guard up.presence == .application else { err("hastectl: dongle application not found"); return 2 }
            let r = try await up.handshake()
            print("arm    → \(r.armed.hexTrimmed)\ndisarm → \(r.disarmed.hexTrimmed)")
        case "flash":
            guard let image else { err("fw flash <file> --yes"); return 64 }
            describe(image)
            let others = otherClientsRunning()
            guard others.isEmpty else {
                err("hastectl: quit these first so nothing else talks to the dongle:\n  " + others.joined(separator: "\n  "))
                return 1
            }
            switch up.presence {
            case .absent: err("hastectl: no dongle or bootloader found"); return 2
            case .bootloader: print("Bootloader already active — resuming the update.")
            case .application:
                let v = try await up.applicationVersion()
                print("Installed:  \(FirmwareImage.versionString(v))")
                if FirmwareImage.versionKey(image.versionBytes) <= FirmwareImage.versionKey(v) && !allowDowngrade {
                    err("hastectl: the dongle already has \(FirmwareImage.versionString(v)); pass --allow-downgrade to flash \(image.version)")
                    return 1
                }
            }
            guard yes else { err("hastectl: add --yes to start the update (do not unplug the dongle while it runs)"); return 1 }
            let start = Date()
            try await up.update(image) { stage in
                switch stage {
                case .arming: print("• arming update session")
                case .enteringBootloader: print("• rebooting into bootloader")
                case .waitingForBootloader: print("• waiting for bootloader")
                case .erasing: print("• erasing")
                case .writing(let d, let t): print(String(format: "• writing %3d/%d (%d%%)", d, t, d * 100 / t))
                case .verifying: print("• verifying CRC")
                case .activating: print("• activating")
                case .waitingForApplication: print("• waiting for the dongle to restart")
                case .done: print(String(format: "✓ updated to %@ in %.0f s", image.version, Date().timeIntervalSince(start)))
                }
            }
        default:
            print(firmwareUsage); return 64
        }
    } catch {
        err("hastectl: \(error.localizedDescription)")
        if cmd == "flash", up.presence == .bootloader {
            err("The dongle is in its bootloader. Re-run the same `fw flash` command to retry, or use HyperX's Windows updater.")
        }
        return 1
    }
    return 0
}
