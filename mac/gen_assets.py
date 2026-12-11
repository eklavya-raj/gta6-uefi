#!/usr/bin/env python3
# turn the baked map/people archives into C arrays for the native build
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def emit(name, src_name, out_name):
    data = (ROOT / src_name).read_bytes()
    lines = [
        "// generated from %s -- do not edit" % src_name,
        '#include "efi.h"',
        "const u8 %s[] __attribute__((aligned(16))) = {" % name,
    ]
    per = 20
    for i in range(0, len(data), per):
        lines.append("    " + ",".join("0x%02x" % b for b in data[i:i + per]) + ",")
    lines.append("};")
    (ROOT / out_name).write_text("\n".join(lines) + "\n")
    print("%s -> %s (%d bytes)" % (src_name, out_name, len(data)))


emit("mapz", "map.lz", "mac/assets_map.c")
emit("pplz", "people.lz", "mac/assets_people.c")
