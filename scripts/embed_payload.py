"""Embed the wrapper's own text into itself, so restore_self() never depends on a side file.

The dpkg package upgrade replaces $PREFIX/bin/dpkg with the official binary. The wrapper
survives because it copies itself back afterwards -- but an earlier version copied from
$PREFIX/bin/dpkg.wrapper, and when that file went missing the restore silently did nothing
and every later upgrade broke.

So: store the script body as base64 inside the script. restore_self() extracts it with sed
and decodes it, which works even if every other copy is gone.

usage: embed_payload.py <wrapper.sh>
"""
import base64
import sys

BEGIN = "#---BEGIN-WRAPPER-PAYLOAD---"
END = "#---END-WRAPPER-PAYLOAD---"

path = sys.argv[1]
text = open(path, encoding="utf-8").read()

# drop an existing payload block, keep the body.
# The marker also appears inside restore_self() as a string literal ("/^#---BEGIN-.../$"),
# so only treat a line that STARTS with it as the real block boundary.
lines = text.splitlines(keepends=True)
start = None
for idx, line in enumerate(lines):
    if line.rstrip("\n") == BEGIN:
        start = idx
        break
if start is not None:
    text = "".join(lines[:start]).rstrip("\n") + "\n"

body = text
b64 = base64.b64encode(body.encode()).decode()
lines = "\n".join(b64[k:k + 76] for k in range(0, len(b64), 76))

out = (
    body
    + "\n"
    + BEGIN
    + "\n"
    + "# Base64 of this script WITHOUT this block. embed_payload.py regenerates it whenever the\n"
    + "# wrapper changes, so restore_self() can rebuild bin/dpkg even if dpkg.wrapper is gone.\n"
    + lines
    + "\n"
    + END
    + "\n"
)
open(path, "w", encoding="utf-8", newline="\n").write(out)
print(f"body={len(body)} payload={len(lines.splitlines())} lines total={len(out)} bytes")
