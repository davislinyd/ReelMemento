#!/usr/bin/env python3
"""Moves an ffmpeg-written QuickTime metadata atom from moov/udta/meta to moov/meta.

ffmpeg's `-movflags use_metadata_tags` stores the mdta 'keys'/'ilst' metadata inside
moov/udta/meta, which AVFoundation reads as iTunes-style ('itsk') items. iPhone recordings store
it at moov/meta (QuickTime File Format "Metadata" atom), which AVFoundation exposes as the
`mdta` key space. This script reproduces the iPhone layout so fixtures behave like camera files.

Only safe when moov follows mdat (ffmpeg's default without +faststart): chunk offsets then do not
change when moov is resized. The script refuses other layouts.

Usage: move_qt_meta.py <file.mov>   (rewrites in place)
"""
import struct
import sys


def atoms(buf, start, end):
    pos = start
    while pos + 8 <= end:
        size, typ = struct.unpack(">I4s", buf[pos:pos + 8])
        hdr = 8
        if size == 1:
            size = struct.unpack(">Q", buf[pos + 8:pos + 16])[0]
            hdr = 16
        elif size == 0:
            size = end - pos
        yield pos, size, hdr, typ.decode("latin1")
        pos += size


def main(path):
    data = bytearray(open(path, "rb").read())
    top = list(atoms(data, 0, len(data)))
    order = [t for _, _, _, t in top]
    if "moov" not in order or "mdat" not in order or order.index("moov") < order.index("mdat"):
        sys.exit(f"{path}: expected mdat before moov; refusing to rewrite")
    mpos, msize, mhdr, _ = next(a for a in top if a[3] == "moov")
    if mhdr != 8:
        sys.exit("64-bit moov size not supported")
    moov = data[mpos:mpos + msize]
    children = list(atoms(moov, 8, msize))
    if any(t == "meta" for _, _, _, t in children):
        print(f"{path}: moov/meta already present, nothing to do")
        return
    udta = next((c for c in children if c[3] == "udta"), None)
    if udta is None:
        sys.exit(f"{path}: no moov/udta")
    upos, usize, uhdr, _ = udta
    meta = next((c for c in atoms(moov, upos + uhdr, upos + usize) if c[3] == "meta"), None)
    if meta is None:
        sys.exit(f"{path}: no moov/udta/meta")
    tpos, tsize, _, _ = meta
    meta_bytes = bytes(moov[tpos:tpos + tsize])
    # udta/meta is an ISO full box (4 bytes version/flags before 'hdlr'); the QuickTime moov/meta
    # atom is a plain atom whose first child is 'hdlr'. Drop version/flags when relocating.
    if meta_bytes[8:12] == b"\x00\x00\x00\x00" and meta_bytes[16:20] == b"hdlr":
        payload = meta_bytes[12:]
        meta_bytes = struct.pack(">I4s", 8 + len(payload), b"meta") + payload

    new_udta_payload = bytes(moov[upos + uhdr:tpos]) + bytes(moov[tpos + tsize:upos + usize])
    new_udta = struct.pack(">I4s", 8 + len(new_udta_payload), b"udta") + new_udta_payload if new_udta_payload else b""
    body = bytes(moov[8:upos]) + new_udta + bytes(moov[upos + usize:]) + meta_bytes
    new_moov = struct.pack(">I4s", 8 + len(body), b"moov") + body

    out = bytes(data[:mpos]) + new_moov + bytes(data[mpos + msize:])
    open(path, "wb").write(out)
    print(f"{path}: moved meta to moov/meta ({len(meta_bytes)} bytes)")


if __name__ == "__main__":
    for p in sys.argv[1:]:
        main(p)
