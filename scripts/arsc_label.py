"""Rewrite one string in resources.arsc and rebuild the table.

The Android resource string pool is length-prefixed and its offsets are stored in a
separate array, so changing a string's length requires rebuilding the pool chunk and
every offset in it. Package chunks that follow are copied verbatim: their internal
offsets are relative to the package chunk itself, so they stay valid.

usage: arsc_set_string.py <in.apk> <out.apk> <string-index-or-None> <old> <new>
"""
import struct
import sys
import zipfile


def read_pool(data, off):
    typ, hsz, size, count, style_count, flags, strings_start, styles_start = struct.unpack_from(
        "<HHIIIIII", data, off)
    assert typ == 0x0001, hex(typ)
    utf8 = bool(flags & 0x100)
    offsets = list(struct.unpack_from("<%dI" % count, data, off + hsz))
    strings = []
    for o in offsets:
        p = off + strings_start + o
        if utf8:
            n = data[p]
            p += 1
            if n & 0x80:
                n = ((n & 0x7F) << 8) | data[p]
                p += 1
            m = data[p]
            p += 1
            if m & 0x80:
                m = ((m & 0x7F) << 8) | data[p]
                p += 1
            strings.append(data[p:p + m].decode("utf-8", "replace"))
        else:
            n = struct.unpack_from("<H", data, p)[0]
            p += 2
            if n & 0x8000:
                n = ((n & 0x7FFF) << 16) | struct.unpack_from("<H", data, p)[0]
                p += 2
            strings.append(data[p:p + n * 2].decode("utf-16-le", "replace"))
    return dict(off=off, hsz=hsz, size=size, count=count, style_count=style_count,
                flags=flags, utf8=utf8, offsets=offsets, strings=strings)


def uleb_len(n):
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def build_pool(pool, strings):
    utf8 = pool["utf8"]
    data = bytearray()
    offsets = []
    for s in strings:
        offsets.append(len(data))
        if utf8:
            raw = s.encode("utf-8")
            # utf8 pools store: uleb(utf16 length), uleb(byte length), bytes, NUL
            data += uleb_len(len(s.encode("utf-16-le")) // 2)
            data += uleb_len(len(raw))
            data += raw
            data += b"\x00"
        else:
            raw = s.encode("utf-16-le")
            n = len(raw) // 2
            if n > 0x7FFF:
                data += struct.pack("<H", (n >> 16) | 0x8000)
                data += struct.pack("<H", n & 0xFFFF)
            else:
                data += struct.pack("<H", n)
            data += raw
            data += b"\x00\x00"
    while len(data) % 4:
        data += b"\x00"
    hsz = 28
    pool_hdr = struct.pack("<HHIIIIII", 0x0001, hsz, hsz + 4 * len(strings) + len(data),
                           len(strings), pool.get("style_count", 0), pool["flags"],
                           hsz + 4 * len(strings), 0)
    offs = struct.pack("<%dI" % len(strings), *offsets)
    return bytearray(pool_hdr) + bytearray(offs) + data


def patch(apk_in, apk_out, index, new_value):
    zin = zipfile.ZipFile(apk_in)
    arsc = zin.read("resources.arsc")

    typ, hsz, size = struct.unpack_from("<HHI", arsc, 0)
    assert typ == 0x0002, hex(typ)
    pool_off = hsz
    pool = read_pool(arsc, pool_off)

    old = pool["strings"][index]
    pool["strings"][index] = new_value
    print("index %d: %r -> %r" % (index, old, new_value))

    new_pool = build_pool(pool, pool["strings"])

    # everything after the old pool is copied verbatim
    tail_start = pool_off + pool["size"]
    tail = arsc[tail_start:]
    body = bytearray(new_pool) + bytearray(tail)
    # ResTable_header is 12 bytes: type(2) headerSize(2) size(4) packageCount(4)
    pkg_count = struct.unpack_from("<I", arsc, 8)[0]
    root = struct.pack("<HHII", 0x0002, 12, 12 + len(body), pkg_count)
    out = root + bytes(body)
    with zipfile.ZipFile(apk_out, "w") as zout:
        for info in zin.infolist():
            data = out if info.filename == "resources.arsc" else zin.read(info.filename)
            zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
            zi.compress_type = info.compress_type
            zi.external_attr = info.external_attr
            zi.create_system = info.create_system
            zout.writestr(zi, data)
    print("arsc %d -> %d bytes, apk -> %s" % (len(arsc), len(out), apk_out))


if __name__ == "__main__":
    patch(sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4])
