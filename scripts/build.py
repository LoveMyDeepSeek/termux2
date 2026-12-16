"""Build a second, independent Termux (org.termux) from the installed com.termux APK.

Strategy
--------
* dex        : com.termux -> org.termux via dexlib2, then d8-merged into classes.dex/classes2.dex
               (com.termux.terminal.JNI and com.termux.app.TermuxInstaller keep their names because
                their JNI symbols are baked into libtermux.so / libtermux-bootstrap.so)
* manifest   : utf-16le replace (11 -> 11 chars, offsets unchanged)
* resources  : resources.arsc + res/*.xml byte replace (11 -> 11 chars)
* bootstrap  : inner zip entries rewritten /data/data/com.termux -> /data/data/org.termux and then
               padded back to the ORIGINAL size with zip extra-field bytes, so the embedding ELF
               (libtermux-bootstrap.so) needs no relocation at all.
"""
import io
import os
import re
import struct
import subprocess
import sys
import zipfile

import bootstrap_layout as bl

# ROOT is the repository root (one level above this script). In the published layout the
# scripts live in scripts/ and tool output in tool/, so both are handled.
_HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.environ.get("T2_ROOT") or os.path.dirname(_HERE)
WORK = os.environ.get("T2_WORK") or _HERE
# scripts and the compiled rewriter classes live next to build.py; WORK holds generated
# artifacts (dex, merged, am_out.dex) and can be a different directory in CI
SCRIPTS = os.environ.get("T2_SCRIPTS") or _HERE
TOOL_OUT = os.environ.get("T2_TOOL_OUT") or (
    os.path.join(SCRIPTS, "tool", "out") if os.path.isdir(os.path.join(SCRIPTS, "tool", "out"))
    else os.path.join(WORK, "tool", "out"))
# source APK: T2_SRC wins, otherwise out/termux-base.apk next to the repo root
SRC = os.environ.get("T2_SRC") or os.path.join(ROOT, "out", "termux-base.apk")
ABI = os.environ.get("T2_ABI") or ""
# T2_OUT is authoritative when set (make.py passes the ABI-suffixed name); otherwise derive
# the name here so build.py stays runnable on its own.
if os.environ.get("T2_OUT"):
    OUT_APK = os.environ["T2_OUT"]
else:
    OUT_APK = os.path.join(ROOT, "out", f"termux2-unsigned{'-' + ABI if ABI else ''}.apk")
MERGED = os.path.join(WORK, "merged")

OLD, NEW = "com.termux", "org.termux"
OLD_PATH, NEW_PATH = "/data/data/" + OLD, "/data/data/" + NEW
# resolved per source APK via bootstrap_layout.bootstrap_entry_name(); no ABI is baked in
KEEP_DEX = ["classes.dex", "classes2.dex"]

log = lambda *a: print(*a, flush=True)


def patch_bytes(b):
    """Equal-length replacements, utf-8 and utf-16le."""
    if OLD_PATH.encode() in b:
        b = b.replace(OLD_PATH.encode(), NEW_PATH.encode())
    if OLD_PATH.encode("utf-16-le") in b:
        b = b.replace(OLD_PATH.encode("utf-16-le"), NEW_PATH.encode("utf-16-le"))
    if OLD.encode() in b:
        b = b.replace(OLD.encode(), NEW.encode())
    if OLD.encode("utf-16-le") in b:
        b = b.replace(OLD.encode("utf-16-le"), NEW.encode("utf-16-le"))
    return b


def patch_bootstrap_entry(data):
    """Rename the app package inside a bootstrap file.

    Bare ``com.termux`` also has to go: termux-am / termux-setup-storage / termux-wake-lock /
    termux-reload-settings locate the app by package name. The only exception is
    ``com.termux.termuxam``, which is the package of the unchanged bundled am.apk.
    """
    if OLD.encode() not in data:
        return data
    out = data.replace(OLD.encode(), NEW.encode())
    out = out.replace(b"org.termux.termuxam", b"com.termux.termuxam")
    return out


AM_APK_IN = "libexec/termux-am/am.apk"
AM_DEX_PATCHED = os.path.join(WORK, "am_out.dex")
DPKG_WRAPPER = os.environ.get("T2_DPKG_WRAPPER") or os.path.join(SCRIPTS, "dpkg-wrapper.sh")


def ensure_am_dex(src_apk):
    """Extract am.apk's classes.dex and run PatchAm on it (cached in WORK)."""
    if os.path.exists(AM_DEX_PATCHED):
        return AM_DEX_PATCHED
    z = zipfile.ZipFile(src_apk)
    entry = bl.bootstrap_entry_name(src_apk)
    so = z.read(entry)
    layout = bl.find_layout(so)
    bz = zipfile.ZipFile(io.BytesIO(bl.read_bootstrap(so, layout)))
    amp = bz.read(AM_APK_IN)
    dex_in = os.path.join(WORK, "am_in.dex")
    open(dex_in, "wb").write(zipfile.ZipFile(io.BytesIO(amp)).read("classes.dex"))
    run_patch_am(dex_in, AM_DEX_PATCHED)
    return AM_DEX_PATCHED


def run_patch_am(dex_in, dex_out):
    java = os.environ.get("T2_JAVA") or "java"
    ext = os.environ.get("T2_SMALI_LIBS") or ""
    # flat jar directory (CI) or the nested Android-SDK layout (local); see make.py
    jars = [TOOL_OUT]
    if ext and os.path.isdir(ext):
        flat = sorted(os.path.join(ext, n) for n in os.listdir(ext) if n.endswith(".jar"))
        if flat:
            jars += flat
        else:
            for rel in (
                ("com", "android", "tools", "smali", "smali-dexlib2", "3.0.3",
                 "smali-dexlib2-3.0.3.jar"),
                ("com", "android", "tools", "smali", "smali-util", "3.0.3",
                 "smali-util-3.0.3.jar"),
                ("com", "google", "guava", "guava", "32.0.1-jre", "guava-32.0.1-jre.jar"),
                ("com", "google", "guava", "failureaccess", "1.0.1",
                 "failureaccess-1.0.1.jar"),
                ("org", "jetbrains", "annotations", "23.0.0", "annotations-23.0.0.jar"),
                ("com", "google", "code", "findbugs", "jsr305", "3.0.2",
                 "jsr305-3.0.2.jar"),
            ):
                p = os.path.join(ext, *rel)
                if os.path.exists(p):
                    jars.append(p)
    r = subprocess.run([java, "-cp", os.pathsep.join(jars), "PatchAm", dex_in, dex_out],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit("PatchAm failed: " + r.stderr[:600])
    log("  am.dex: " + r.stdout.strip())


def patch_am_apk(amp_bytes):
    """Rebuild the bundled am.apk with classes.dex re-pointed at org.termux."""
    az = zipfile.ZipFile(io.BytesIO(amp_bytes))
    new_dex = open(AM_DEX_PATCHED, "rb").read()
    buf = io.BytesIO()
    zo = zipfile.ZipFile(buf, "w")
    for info in az.infolist():
        data = new_dex if info.filename == "classes.dex" else az.read(info.filename)
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = info.compress_type
        zi.external_attr = info.external_attr
        zi.internal_attr = info.internal_attr
        zi.create_system = info.create_system
        zo.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
    zo.close()
    out = buf.getvalue()
    log(f"  am.apk: {len(amp_bytes)} -> {len(out)} bytes")
    return out


def rebuild_bootstrap(src_so, target_size_zip):
    """Return new .so bytes with the embedded zip patched and padded to the original length.

    The archive offset and its length field are resolved from the ELF symbols, so this works
    for every ABI instead of only the one whose offsets happen to be hard-coded.
    """
    layout = bl.find_layout(src_so, expected_zip_len=target_size_zip)
    log(f"  bootstrap: ABI layout {layout}")
    zin = zipfile.ZipFile(io.BytesIO(bl.read_bootstrap(src_so, layout)))

    entries = []
    changed = 0
    for info in zin.infolist():
        data = zin.read(info.filename)
        if info.filename == AM_APK_IN:
            new = patch_am_apk(data)
        else:
            new = patch_bootstrap_entry(data)
        if new != data:
            changed += 1
        entries.append((info, new))

    # install the dpkg wrapper: real binary -> dpkg.real, wrapper -> dpkg
    # Regenerate the self-restore payload first so the embedded copy always matches the
    # current script (restore_self borrows from it when dpkg.wrapper is missing).
    subprocess.run([sys.executable, os.path.join(SCRIPTS, "embed_payload.py"), DPKG_WRAPPER],
                   check=True, capture_output=True, text=True)
    wrapper = open(DPKG_WRAPPER, "rb").read().replace(b"\r\n", b"\n")
    real_name = "bin/dpkg"
    wrapper_name = "bin/dpkg"
    out_entries = []
    for info, data in entries:
        if info.filename == real_name:
            zi = zipfile.ZipInfo("bin/dpkg.real", date_time=info.date_time)
            zi.compress_type = info.compress_type
            zi.external_attr = info.external_attr
            zi.internal_attr = info.internal_attr
            zi.create_system = info.create_system
            out_entries.append((zi, data))
            zw = zipfile.ZipInfo(wrapper_name, date_time=info.date_time)
            zw.compress_type = zipfile.ZIP_DEFLATED
            zw.external_attr = info.external_attr
            zw.internal_attr = info.internal_attr
            zw.create_system = info.create_system
            out_entries.append((zw, wrapper))
            # keep a spare copy next to it: restore_self() prefers this file and falls back
            # to the payload embedded in the script itself
            zs = zipfile.ZipInfo("bin/dpkg.wrapper", date_time=info.date_time)
            zs.compress_type = zipfile.ZIP_DEFLATED
            zs.external_attr = info.external_attr
            zs.internal_attr = info.internal_attr
            zs.create_system = info.create_system
            out_entries.append((zs, wrapper))
            changed += 1
        else:
            out_entries.append((info, data))
    entries = out_entries

    log(f"  bootstrap: {changed} entries patched, {len(entries)} total, "
        f"zip {layout.zip_len} bytes")

    buf = io.BytesIO()
    zout = zipfile.ZipFile(buf, "w")
    for info, data in entries:
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = info.compress_type
        zi.external_attr = info.external_attr
        zi.internal_attr = info.internal_attr
        zi.create_system = info.create_system
        zout.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
    zout.close()
    body = bytearray(buf.getvalue())
    delta = target_size_zip - len(body)
    log(f"  bootstrap: rebuilt {len(body)} bytes, padding {delta}")
    if delta < 0:
        raise SystemExit("rebuilt zip grew, cannot pad")
    zout = zipfile.ZipFile(io.BytesIO(bytes(body)))
    infos = zout.infolist()
    n = len(infos)
    # pad via per-entry extra fields; python writes them in local header AND central dir
    # -> every extra byte counts twice
    pad = delta
    per = pad // (2 * n)
    rest = pad - per * 2 * n
    # build final archive directly, distributing extra bytes
    buf2 = io.BytesIO()
    z2 = zipfile.ZipFile(buf2, "w")
    budget = pad
    for idx, (info, data) in enumerate(entries):
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = info.compress_type
        zi.external_attr = info.external_attr
        zi.internal_attr = info.internal_attr
        zi.create_system = info.create_system
        take = min(per, budget // 2) if budget > 0 else 0
        take = take - (take % 2)
        if take:
            zi.extra = b"\x00" * take
            budget -= take * 2
        z2.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
    z2.close()
    body2 = bytearray(buf2.getvalue())
    # leftover: extend the zip comment
    if budget > 0:
        if budget > 65535:
            raise SystemExit(f"leftover {budget} > comment limit")
        eocd = body2.rfind(b"PK\x05\x06")
        assert eocd >= 0
        comment = bytearray(budget)
        struct.pack_into("<H", body2, eocd + 20, budget)
        body2 = body2 + comment
    log(f"  bootstrap: final zip {len(body2)} (target {target_size_zip})")
    if len(body2) != target_size_zip:
        raise SystemExit(f"size mismatch {len(body2)} != {target_size_zip}")
    # sanity: the padded zip must still parse and keep every entry
    chk = zipfile.ZipFile(io.BytesIO(bytes(body2)))
    bad = chk.testzip()
    if bad:
        raise SystemExit(f"zip corrupt: {bad}")
    if len(chk.infolist()) != len(entries):
        raise SystemExit("entry count changed")
    new_so = bl.write_bootstrap(src_so, layout, bytes(body2))
    log(f"  bootstrap: .so length {len(src_so)} -> {len(new_so)} (unchanged: {len(new_so) == len(src_so)})")
    return new_so, bytes(body2)


def build():
    src = zipfile.ZipFile(SRC)
    names = set(src.namelist())
    ensure_am_dex(SRC)
    bs_entry = bl.bootstrap_entry_name(SRC)
    so = src.read(bs_entry)
    orig_zip = bl.find_layout(so).zip_len
    log(f"  source: {os.path.basename(SRC)} abi={bl.abi_of(bs_entry)} zip={orig_zip}")
    new_so, _ = rebuild_bootstrap(so, orig_zip)

    patched = {}
    for n in ("AndroidManifest.xml", "resources.arsc"):
        d = src.read(n)
        nd = patch_bytes(d)
        log(f"  {n}: {d.count(OLD.encode()) + d.count(OLD.encode('utf-16-le'))} refs, len {len(d)} -> {len(nd)}")
        patched[n] = nd
    for n in src.namelist():
        if n.startswith("res/") and n.endswith(".xml"):
            d = src.read(n)
            if OLD.encode() in d:
                patched[n] = patch_bytes(d)
    log(f"  res xml patched: {len([k for k in patched if k.startswith('res/')])}")

    if os.path.exists(OUT_APK):
        os.remove(OUT_APK)
    dst = zipfile.ZipFile(OUT_APK, "w")
    dropped = 0
    for info in src.infolist():
        n = info.filename
        if re.fullmatch(r"classes\d*\.dex", n) and n not in KEEP_DEX:
            dropped += 1
            continue
        if n in KEEP_DEX:
            d = open(os.path.join(MERGED, n), "rb").read()
        elif n == bs_entry:
            d = new_so
        elif n in patched:
            d = patched[n]
        else:
            d = src.read(n)
        zi = zipfile.ZipInfo(n, date_time=info.date_time)
        zi.compress_type = info.compress_type
        zi.external_attr = info.external_attr
        zi.create_system = info.create_system
        dst.writestr(zi, d, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
    dst.close()
    log(f"  dropped {dropped} old dex, apk {os.path.getsize(OUT_APK)} bytes")


if __name__ == "__main__":
    build()
