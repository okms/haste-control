"""Pull Pulsefire Haste Wireless .sfw images out of HyperX Windows packages
and report the firmware version each one carries.

usage: python3 -I sfwextract.py <installer-or-updater.exe | .sfw> ... [-o outdir]

Handles
  * NGENUITY (Legacy) installers: a .NET exe with embedded MSIX/zip packages;
    the images live at Assets/Firmware/03F0048E.sfw (mouse) and
    Assets/Firmware/03F0028EMCU.sfw (dongle).
  * Standalone "HyperX_Pulsefire_Haste_Wireless_*_Firmware_Update*.exe"
    updaters: PE resource RAR/140 = 6×u32 header (sfw length, 0, 0, …) + one
    zlib stream whose first <sfw length> bytes are the .sfw.
  * a bare .sfw file.

Version: decrypt (XOR-250, see xordec.py), parse Intel HEX, find the USB
device descriptor `12 01 00 02 … f0 03 <pid>` and read bcdDevice; its four
nibbles are the version the device reports in `50`/`50 05` (0x4106 → 4.1.0.6).
"""
import sys, os, re, io, zlib, struct, zipfile, hashlib, collections

NAMES = {b'03F0048E': 'mouse', b'03F0028E': 'dongle'}


def sfw_version(sfw):
    K = 250
    key = bytes(collections.Counter(sfw[p::K]).most_common(1)[0][0] ^ 0x30 for p in range(K))
    txt = bytes(b ^ key[i % K] for i, b in enumerate(sfw))
    mem, base = {}, 0
    for l in re.findall(rb':[0-9A-F]{10,}', txt):
        b = bytes.fromhex(l[1:].decode())
        n, addr, t = b[0], (b[1] << 8) | b[2], b[3]
        if len(b) < n + 5 or sum(b[:n + 5]) & 0xFF:
            continue
        if t == 4:
            base = int.from_bytes(b[4:4 + n], 'big') << 16
        elif t == 0:
            for i, x in enumerate(b[4:4 + n]):
                mem[base + addr + i] = x
    if not mem:
        return None, None
    lo = min(mem)
    img = bytearray(b'\xff' * (max(mem) - lo + 1))
    for a, v in mem.items():
        img[a - lo] = v
    m = re.search(rb'\x12\x01\x00\x02\x00\x00\x00\x40\xf0\x03(..)(..)', bytes(img), re.S)
    if not m:
        return None, None
    pid = struct.unpack('<H', m.group(1))[0]
    bcd = struct.unpack('<H', m.group(2))[0]
    return pid, '.'.join(str((bcd >> s) & 0xF) for s in (12, 8, 4, 0))


def from_zips(buf, found, depth=0):
    for x in re.finditer(rb'PK\x05\x06', buf):
        e = x.start()
        if e + 22 > len(buf):
            continue
        cdsize, cdoff = struct.unpack('<II', buf[e + 12:e + 20])
        if 0xFFFFFFFF in (cdsize, cdoff):
            r = buf.rfind(b'PK\x06\x06', max(0, e - 200), e)
            if r < 0:
                continue
            cdsize, cdoff = struct.unpack('<QQ', buf[r + 40:r + 56])
            start = r - cdsize - cdoff
        else:
            start = e - cdsize - cdoff
        try:
            z = zipfile.ZipFile(io.BytesIO(buf[start:e + 22]))
        except Exception:
            continue
        for n in z.namelist():
            base = os.path.basename(n).encode()
            if base.endswith(b'.sfw') and base[:8].upper() in NAMES:
                found.setdefault(z.read(n), n)
            elif depth < 2 and n.lower().endswith(('.msix', '.appx')):
                from_zips(z.read(n), found, depth + 1)


def from_resource(buf, found):
    for x in re.finditer(rb'\x78\x9c', buf):
        o = x.start()
        if o < 24:
            continue
        n0, z1, z2 = struct.unpack('<III', buf[o - 24:o - 12])
        if z1 or z2 or not 0 < n0 < 1 << 20:
            continue
        try:
            raw = zlib.decompressobj().decompress(buf[o:], n0)
        except zlib.error:
            continue
        if raw[:4] == b'SFW\x02' and len(raw) == n0:
            found.setdefault(raw, 'RAR/140 resource')


def main(argv):
    out = None
    if '-o' in argv:
        i = argv.index('-o'); out = argv[i + 1]; del argv[i:i + 2]
    for path in argv:
        buf = open(path, 'rb').read()
        found = {}
        if buf[:4] == b'SFW\x02':
            found[buf] = os.path.basename(path)
        else:
            from_zips(buf, found)
            if not found:
                from_resource(buf, found)
        print(f'== {os.path.basename(path)}: {len(found)} image(s)')
        for sfw, where in found.items():
            pid, ver = sfw_version(sfw)
            kind = {0x048E: 'mouse', 0x028E: 'dongle'}.get(pid, '?')
            print(f'  {kind:6} PID {pid or 0:04X} fw {ver}  {len(sfw):7d} B  '
                  f'sha256 {hashlib.sha256(sfw).hexdigest()[:16]}…  ({where})')
            if out:
                os.makedirs(out, exist_ok=True)
                fn = os.path.join(out, f'{pid or 0:04X}_{kind}_{ver}.sfw')
                open(fn, 'wb').write(sfw)


if __name__ == '__main__':
    main(sys.argv[1:])
