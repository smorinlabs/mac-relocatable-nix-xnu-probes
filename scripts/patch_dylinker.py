#!/usr/bin/env python3
"""Patch LC_LOAD_DYLINKER in a 64-bit Mach-O binary to test whether XNU allows custom or @loader_path dyld."""

import argparse
import struct
import subprocess
import sys
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
LC_LOAD_DYLINKER = 0x0E


def patch_dylinker(path: Path, new_dylinker: str) -> None:
    data = bytearray(path.read_bytes())
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != MH_MAGIC_64:
        raise ValueError("Not 64-bit Mach-O")

    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == LC_LOAD_DYLINKER:
            str_off = struct.unpack_from("<I", data, off + 8)[0]
            max_len = cmdsize - str_off
            raw = new_dylinker.encode("utf-8") + b"\x00"
            if len(raw) > max_len:
                raise RuntimeError(f"Replacement '{new_dylinker}' ({len(raw)}B) exceeds LC_LOAD_DYLINKER slot ({max_len}B)")
            data[off + str_off : off + cmdsize] = raw + b"\x00" * (max_len - len(raw))
            path.write_bytes(data)
            subprocess.run(["codesign", "--force", "--sign", "-", str(path)], check=True, capture_output=True)
            print(f"[patch-dylinker] set LC_LOAD_DYLINKER='{new_dylinker}' in {path.name}")
            return
        off += cmdsize
    raise RuntimeError("LC_LOAD_DYLINKER not found")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("binary", type=Path)
    ap.add_argument("dylinker")
    args = ap.parse_args()
    patch_dylinker(args.binary, args.dylinker)
    return 0


if __name__ == "__main__":
    sys.exit(main())
