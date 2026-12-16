"""Termux -> Termux2 (org.termux) APK rebuilder.

Rules (all replacements are equal-length so binary offsets stay valid):
  * exact "com.termux"                      -> "org.termux"   (package name)
  * "/data/data/com.termux[/...]"           -> ".../org.termux"
  * "/data/user/0/com.termux", /data/user/com.termux likewise
  * keep every class FQN / package prefix that exists in the dex
    (JNI symbols are Java_com_termux_*, so class names must not change)
  * anything else containing "com.termux"   -> "org.termux"
    (actions, extras, authorities, permission, prefs, plugin packages)
"""
import io
import json
import os
import re
import struct
import zipfile

ROOT = os.environ.get("T2_ROOT") or os.path.dirname(os.path.abspath(__file__))
SRC_APK = os.path.join(ROOT, "out", "termux-base.apk")
WORK = os.path.join(ROOT, "termux2")
DEX_OUT = os.path.join(WORK, "dex")
CLASSES_TXT = os.path.join(WORK, "classes.txt")

OLD, NEW = "com.termux", "org.termux"


def load_classes():
    with open(CLASSES_TXT, encoding="utf-8") as f:
        return {line.strip() for line in f if line.strip()}


def pkg_prefixes(classes):
    out = set()
    for c in classes:
        parts = c.split(".")
        for i in range(1, len(parts)):
            out.add(".".join(parts[:i]))
    return out


CLASSES = load_classes()
PREFIXES = pkg_prefixes(CLASSES)
KEEP = CLASSES | PREFIXES

PATH_MAPS = [
    ("/data/data/" + OLD, "/data/data/" + NEW),
    ("/data/user/0/" + OLD, "/data/user/0/" + NEW),
    ("/data/user/" + OLD, "/data/user/" + NEW),
]


def patch_text(s):
    if s == OLD:
        return NEW
    for a, b in PATH_MAPS:
        if a in s:
            s = s.replace(a, b)
    if OLD in s:
        if s in KEEP:
            return s
        # dotted name of an app component we deliberately keep
        if any(s.startswith(k + ".") and s[len(k) + 1:] and s.count(".") > 2 and
               s.rsplit(".", 1)[0] in KEEP for k in ()):
            return s
        return s.replace(OLD, NEW)
    return s


def patch_bytes_text(data):
    """Patch raw text-ish bytes (XML/arsc): utf-8 and utf-16le, both equal length."""
    if OLD.encode() in data:
        out = data
        # utf-8: apply rule per occurrence with longest-match awareness
        idx = 0
        buf = bytearray(out)
        for a, b in PATH_MAPS:
            buf = bytearray(bytes(buf).replace(a.encode(), b.encode()))
        # standalone package name
        buf = bytearray(bytes(buf).replace((OLD + "\0").encode(), (NEW + "\0").encode()))
        data = bytes(buf)
    if OLD.encode("utf-16-le") in data:
        buf = bytearray(data)
        for a, b in PATH_MAPS:
            buf = bytearray(bytes(buf).replace(a.encode("utf-16-le"), b.encode("utf-16-le")))
        pat = 'xmlns'.encode()  # noqa: F841  (documentation only)
        data = bytes(buf)
    return data
