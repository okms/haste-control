# Firmware update protocol (PF002 dongle / mouse)

How HyperX's Windows updaters flash the Nordic nRF52833 parts of the
Pulsefire Haste Wireless, reimplemented natively in
`Sources/HasteKit/FirmwareImage.swift`, `FirmwareUpdater.swift` and `hastectl fw`.

Provenance markers follow [PROTOCOL.md](PROTOCOL.md): ✅ verified on hardware,
🔬 read out of a binary (FWUpdater.dll and/or the dongle firmware).

Sources analysed:

* `HyperX_Pulsefire_Haste_Wireless_Dongle_Firmware_Update_4107.exe`, from the
  official support centre. Its `RAR/140` resource holds the `.sfw`, Primax's
  `FWUpdater.dll` (exports `FWU_Update`, `FWU_GetFileInfo`, …) and the Sonix
  `SnxHidLib.dll`. The Sonix library is only used for Sonix MCUs
  (`cfg[0x12] == 2`), not for this device.
* The decrypted dongle application 4.1.0.6. Its command handler at `0xE4D4`
  contains the update commands.

## 1. `.sfw` package 🔬

| Offset | Size | Content |
|---|---|---|
| `0x000` | 4 | `53 46 57 02` ("SFW", v2) |
| `0x004` | 2 | CRC-16/CCITT-FALSE (LE) of bytes `0x006…end` |
| `0x006` | 250 | XOR key |
| `0x100` | 0x53 | config, see below |
| `0x153` | … | payload: `plain[i] = b[i] ^ key[i % 250] ^ 0x26` → Intel HEX text |

Config block (`cfg`):

| cfg | Dongle 4107 | Mouse 1106 | Meaning |
|---|---|---|---|
| 0–3 | `f0 03 8e 02` | `f0 03 8e 04` | application VID/PID (LE) |
| 4–7 | `01 07 41 01` | `01 06 11 01` | version bytes, the same 4 bytes `a2 10` returns. 4.1.0.7 = nibbles of byte 6 then byte 5. Byte 4 is `01` in the standalone updaters and `F1` in NGENUITY's images. |
| 8–11 | `f0 03 8e 03` | `f0 03 8e 05` | bootloader VID/PID |
| 12–15 | `00…` | `ff ff ff ff` | ? |
| 0x12 | `01` | `01` | chip family: 1 = Nordic path (this doc), 2 = Sonix ISP |

`FWUpdater.dll` concatenates the data bytes of the type-00 records in file
order, ignoring addresses. `FirmwareImage` instead requires the records to be
contiguous and refuses anything else. All known images are contiguous:
dongle `0xA000…`, mouse `0x39000…`. The buffer is padded with `0xFF` to a
multiple of **60** bytes, and the bootloader checks a CRC-16/CCITT-FALSE
(poly `0x1021`, init `0xFFFF`) over the padded buffer.

## 2. Transport

The update uses the same vendor interface as configuration: 64-byte output
reports with no report ID. FWUpdater picks the HID interface whose
`OutputReportByteLength == 0x41` (64 + ID byte) 🔬. Replies are 64-byte input
reports with this layout:

```
[0] [1]   echo of the request's first two bytes (application side ✅)
[2]       N = payload length
[3]       0
[4…]      payload; status replies are  ec ac = OK,  ec fe / ec fa xx = error
```

FWUpdater uses 5 s timeouts (20 s for erase and enter-bootloader) and checks
the status at `[4..5]` 🔬.

## 3. Commands

| Packet | Side | Meaning |
|---|---|---|
| `a2 10` | app | version → `a2 10 04 00 f1 06 41 01` (4.1.0.6) ✅ |
| `a0 ea 5a a5` | app, BL | arm the update session (RAM flag) → app `a0 ea 03 00 ec ac`, bootloader `a0 ea 02 00 ec ac` ✅ |
| `a0 da 5a a5` | app, BL | disarm → `a0 da 03 00 ec ac` ✅ |
| `a0 e3 5a a5 02` | ? | query used by FWUpdater (`0x10001260`), not needed 🔬 |
| `a1 00 4b b4 94 10 98 27 24 10 00 01` | app | **enter bootloader**, only while armed. The app copies the 28-byte settings record at flash `0x1000`, sets word `+0x10` to `0xFFFFFFFF`, erases and rewrites that page, then resets (`AIRCR`). No reply. 🔬 (app `0xD0BC`) |
| `a1 03 06 00 01 03 02 01 4d 04` | BL | erase application → `a1 03 02 00 ec ac` ✅ |
| `a1 04 <i lo> <i hi> <60 bytes>` | BL | program chunk *i* → `a1 04 04 00 ec ac <i lo> <i hi>` ✅ |
| `a1 07 02 00 <crc lo> <crc hi>` | BL | verify → `a1 07 04 00 ec ac <crc lo> <crc hi>` ✅ |
| `a1 02 69 96 77 66 22 33 88 99 dd cc` | BL | mark the app valid and start it → `a1 02 02 00 ec ac`, then it re-enumerates as the app ✅ |

The application's command table at `0x1349C` also contains `a2 13 01`,
`a2 13 02` (FICR device ID) and `a1 13`. The update doesn't need them.

## 4. Sequence (FWUpdater.dll `FWU_Update`, Nordic branch) 🔬

1. Decode the package and compute the CRC.
2. Open the application (`03F0:028E`). If it isn't there but the bootloader
   (`03F0:038E`) is, skip to step 4. This is the resume path for an
   interrupted update.
3. Arm, send enter-bootloader, close the handle, and poll for the bootloader
   PID (every ~4 s, up to 30 s).
4. On the bootloader: drain input for 1 s, arm, erase, write every chunk,
   verify the CRC, activate.
5. The application re-enumerates. `hastectl` then re-reads `a2 10` and
   checks it against the package version.

**Point of no return:** step 3. Once the settings flag is set, the
bootloader stays active (no wireless) until an update completes. Recovery:
re-run `hastectl fw flash … --yes` (it resumes from step 4) or HyperX's
Windows updater. The mouse keeps working over its USB-C cable meanwhile.

The bootloader enumerates as `03F0:038E` with its vendor interface on usage
page **`0xFF13`** (the app uses `0xFF00`) and 64-byte reports ✅. Pairing and the
mouse's settings survive the update ✅.

## 5. Usage

```bash
hastectl fw info  HyperX_Pulsefire_Haste_Wireless_Dongle_Firmware_Update_4107.exe
hastectl fw probe HyperX_Pulsefire_Haste_Wireless_Dongle_Firmware_Update_4107.exe
hastectl fw handshake          # arm + disarm, proves the channel (reversible)
hastectl fw flash HyperX_Pulsefire_Haste_Wireless_Dongle_Firmware_Update_4107.exe --yes
```

`flash` refuses to run while Haste Control/HasteBar, NGENUITY or hxprobe are
running, and refuses a same or older version unless `--allow-downgrade` is
given.

## Verification log

* 2026-11-17: `fw info` decodes every official image (dongle 4106/4107,
  mouse 1106/1107) byte-identically to the independent Python decode
  (4107: 41,484 B, 692 chunks, CRC `B533`). `fw probe` and `fw handshake`
  behave as predicted ✅.
* 2026-11-17: **dongle flashed 4.1.0.6 → 4.1.0.7 from macOS** with
  `hastectl fw flash …4107.exe --yes` in 7 s: enter-BL → `038E` after
  about 1 s, erase, 692 chunks, CRC `B533` echoed, activate, app back with
  `a2 10` = `01 07 41 01` and USB bcdDevice `0x4107`. The mouse re-linked by
  itself and every setting was unchanged ✅.
