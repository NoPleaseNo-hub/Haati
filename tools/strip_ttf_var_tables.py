#!/usr/bin/env python3
"""
Strips unused OpenType variable-font & layout tables (`gvar`, `fvar`, `avar`,
`STAT`, `HVAR`, `VVAR`, `MVAR`, `GSUB`) from a TrueType `.ttf` font and downgrades
`post` to version 3.0 (no glyph name strings) while preserving every static
outline, `cmap`, metrics, and valid SFNT / `head.checkSumAdjustment` checksums.
"""

import math
import os
import struct
import sys

DROP_TABLES = {b"gvar", b"fvar", b"avar", b"STAT", b"HVAR", b"VVAR", b"MVAR", b"GSUB"}


def _calc_checksum(data: bytes) -> int:
    padded = data + b"\x00" * ((4 - len(data) % 4) % 4)
    total = 0
    for (val,) in struct.iter_unpack(">I", padded):
        total = (total + val) & 0xFFFFFFFF
    return total


def strip_ttf(src_path: str, dst_path: str) -> tuple[int, int]:
    with open(src_path, "rb") as f:
        raw = f.read()

    if len(raw) < 12:
        raise ValueError(f"{src_path}: too small to be an SFNT font")

    sfnt_version, num_tables = struct.unpack(">IH", raw[:6])
    tables: list[tuple[bytes, bytes]] = []
    for i in range(num_tables):
        off = 12 + i * 16
        tag, _csum, t_off, t_len = struct.unpack(">4sIII", raw[off : off + 16])
        if tag in DROP_TABLES:
            continue
        payload = bytearray(raw[t_off : t_off + t_len])
        if tag == b"head":
            if len(payload) < 54:
                raise ValueError("Invalid head table length")
            struct.pack_into(">I", payload, 8, 0)  # zero checkSumAdjustment
        elif tag == b"post" and len(payload) >= 32:
            # Post table v3.0: identical 32-byte header with version=0x00030000 and no glyph names.
            payload = bytearray(payload[:32])
            struct.pack_into(">I", payload, 0, 0x00030000)
        tables.append((tag, bytes(payload)))

    tables.sort(key=lambda item: item[0])
    n = len(tables)
    entry_selector = int(math.log2(n)) if n > 0 else 0
    search_range = (1 << entry_selector) * 16 if n > 0 else 0
    range_shift = n * 16 - search_range

    header = struct.pack(">IHHHH", sfnt_version, n, search_range, entry_selector, range_shift)
    cur_off = 12 + n * 16
    records = bytearray()
    body = bytearray()
    head_offset_in_file = -1

    for tag, payload in tables:
        csum = _calc_checksum(payload)
        records += struct.pack(">4sIII", tag, csum, cur_off, len(payload))
        if tag == b"head":
            head_offset_in_file = cur_off
        pad = (4 - len(payload) % 4) % 4
        body += payload + (b"\x00" * pad)
        cur_off += len(payload) + pad

    out = bytearray(header + records + body)
    if head_offset_in_file >= 0:
        whole_sum = _calc_checksum(bytes(out))
        adj = (0xB1B0AFBA - whole_sum) & 0xFFFFFFFF
        struct.pack_into(">I", out, head_offset_in_file + 8, adj)

    tmp = dst_path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(out)
    os.replace(tmp, dst_path)
    return len(raw), len(out)


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: strip_ttf_var_tables.py <input.ttf> [output.ttf]")
        return 1
    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) >= 3 else src
    before, after = strip_ttf(src, dst)
    print(f"Stripped {src}: {before:,} -> {after:,} bytes (saved {before - after:,} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
