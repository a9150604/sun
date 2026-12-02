"""Convert a raw little-endian RV32 image into a 4096-word readmemh file."""
import pathlib
import struct
import sys

raw = pathlib.Path(sys.argv[1]).read_bytes()
if len(raw) > 16384:
    raise SystemExit("image exceeds boot RAM")
words = struct.iter_unpack("<I", raw.ljust(16384, b"\0"))
pathlib.Path(sys.argv[2]).write_text("".join(f"{w:08x}\n" for w, in words))
