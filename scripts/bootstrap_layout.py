"""Locate the bootstrap archive inside libtermux-bootstrap.so for any ABI.

Termux embeds its bootstrap zip as a C array inside a tiny shared library:

    unsigned char blob[]       = { ... };   // the zip, at .rodata
    unsigned int  blob_size    = 26515599;  // its length
    JNIEXPORT jbyteArray JNICALL Java_com_termux_app_TermuxInstaller_getZip(...)

The two offsets are NOT the same across ABIs -- they depend on the ELF class, the section
layout and the size of the aligned .rodata. Measured for Termux 0.118.3:

    arm64-v8a    ELF64  blob@1328   blob_size@29390231
    armeabi-v7a  ELF32  blob@996    blob_size@26515599
    x86          ELF32  blob@1004   blob@1004 -> blob_size@28647101
    x86_64       ELF64  blob@1384   blob_size@29473866

Hard-coding those numbers (as the first version of this project did) silently breaks every
ABI but one. Instead, read the ELF section headers, walk .dynsym, and take the values of the
exported `blob` and `blob_size` symbols. The blob symbol points at the start of the zip, and
the blob_size symbol points at the 4-byte little-endian word holding its length.
"""

import struct
import zipfile

SH_DYNSYM = 11


class BootstrapLayout:
    """Where the embedded zip lives inside one libtermux-bootstrap.so."""

    def __init__(self, blob_off, size_field_off, zip_len):
        self.blob_off = blob_off
        self.size_field_off = size_field_off
        self.zip_len = zip_len

    def __repr__(self):
        return (f"BootstrapLayout(blob_off={self.blob_off}, "
                f"size_field_off={self.size_field_off}, zip_len={self.zip_len})")


def _sections(so):
    """Parse ELF section headers for ELF32 or ELF64. Returns a list of dicts."""
    if so[:4] != b"\x7fELF":
        raise ValueError("not an ELF file")
    is64 = so[4] == 2
    if is64:
        e_shoff, = struct.unpack_from("<Q", so, 0x28)
        e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", so, 0x3A)
        fmt = "<IIQQQQIIQQ"          # name type flags addr off size link info align entsize
    else:
        e_shoff, = struct.unpack_from("<I", so, 0x20)
        e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", so, 0x2E)
        fmt = "<IIIIIIIIII"

    secs = []
    for i in range(e_shnum):
        v = struct.unpack_from(fmt, so, e_shoff + i * e_shentsize)
        secs.append(dict(name=v[0], type=v[1], flags=v[2], addr=v[3],
                         off=v[4], size=v[5], link=v[6]))
    return is64, secs, e_shstrndx


def _symbol_offset(is64, secs, so, wanted):
    """Return {name: st_value} for the requested symbols in .dynsym."""
    dynsym = next((s for s in secs if s["type"] == SH_DYNSYM), None)
    if dynsym is None:
        raise ValueError("no .dynsym section found")
    dynstr = secs[dynsym["link"]]
    ent = 24 if is64 else 16
    found = {}
    for i in range(dynsym["size"] // ent):
        b = dynsym["off"] + i * ent
        if is64:
            nm, _info, _other, _shndx, value, _sz = struct.unpack_from("<IBBHQQ", so, b)
        else:
            nm, value, _sz, _info, _other, _shndx = struct.unpack_from("<IIIBBH", so, b)
        p = dynstr["off"] + nm
        end = so.find(b"\0", p)
        if end < 0:
            continue
        name = so[p:end].decode("utf-8", "replace")
        if name in wanted:
            found[name] = value
    return found


def find_layout(so, expected_zip_len=None):
    """Resolve bootstrap offsets from the ELF symbol table.

    `so` is the bytes of libtermux-bootstrap.so. Raises ValueError when the symbols are
    missing or the archive does not parse, so a caller can never silently make a broken APK.
    """
    is64, secs, _ = _sections(so)
    syms = _symbol_offset(is64, secs, so, {"blob", "blob_size"})
    if "blob" not in syms or "blob_size" not in syms:
        raise ValueError(f"missing blob/blob_size symbols; got {sorted(syms)}")

    blob_off = syms["blob"]
    size_field_off = syms["blob_size"]
    if size_field_off + 4 > len(so):
        raise ValueError("blob_size symbol lies outside the file")

    zip_len, = struct.unpack_from("<I", so, size_field_off)
    if expected_zip_len is not None and zip_len != expected_zip_len:
        raise ValueError(f"blob_size reads {zip_len}, expected {expected_zip_len}")
    if blob_off + zip_len > len(so):
        raise ValueError(f"archive {zip_len} bytes at {blob_off} exceeds file {len(so)}")

    # the payload must really be a zip, otherwise the offsets are wrong
    if so[blob_off:blob_off + 4] != b"PK\x03\x04":
        raise ValueError(f"no zip signature at blob offset {blob_off}")

    return BootstrapLayout(blob_off, size_field_off, zip_len)


def bootstrap_entry_name(apk_path):
    """Find the libtermux-bootstrap.so entry for whichever ABI this APK ships."""
    with zipfile.ZipFile(apk_path) as z:
        hits = [n for n in z.namelist() if n.endswith("libtermux-bootstrap.so")]
        if len(hits) != 1:
            raise ValueError(f"expected exactly one libtermux-bootstrap.so, found {hits}")
        return hits[0]


def abi_of(entry_name):
    """'lib/arm64-v8a/libtermux-bootstrap.so' -> 'arm64-v8a'."""
    parts = entry_name.split("/")
    return parts[1] if len(parts) >= 3 else "unknown"


def read_bootstrap(so, layout):
    return so[layout.blob_off:layout.blob_off + layout.zip_len]


def write_bootstrap(so, layout, new_zip):
    """Return a copy of `so` with the archive replaced. Length must not change.

    The replacement is padded to the original length by the caller, so every offset in the
    ELF -- including blob_size itself -- stays valid and nothing has to be relocated.
    """
    if len(new_zip) != layout.zip_len:
        raise ValueError(f"replacement is {len(new_zip)} bytes, need exactly {layout.zip_len}")
    out = bytearray(so)
    out[layout.blob_off:layout.blob_off + layout.zip_len] = new_zip
    return bytes(out)


if __name__ == "__main__":
    import sys

    for path in sys.argv[1:]:
        with zipfile.ZipFile(path) as zf:
            ent = bootstrap_entry_name(path)
            so = zf.read(ent)
        lay = find_layout(so)
        print(f"{path}: abi={abi_of(ent)} {lay}")
