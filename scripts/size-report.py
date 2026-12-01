#!/usr/bin/env python3
"""Where do the bytes of the kernel go?  size-report.py <llvm-readelf -S -W output> <llvm-nm -S output>

Informational only (used to judge what Rust, the root additions and LTO cost against the bootloader's
Image size limit). Never fails the build.
"""
import collections
import re
import sys


def sections(path):
    print("== sections that make up the Image (MiB)")
    total = 0
    for line in open(path, errors="replace"):
        m = re.match(r"\s*\[\s*\d+\]\s+(\S+)\s+(\S+)\s+([0-9a-f]+)\s+([0-9a-f]+)\s+([0-9a-f]+)\s+\S+\s+(\S*)", line)
        if not m:
            continue
        name, typ, size, flags = m.group(1), m.group(2), int(m.group(5), 16), m.group(6)
        if "A" not in flags or size < 64 * 1024:
            continue
        total += size
        print(f"  {name:22s} {typ:10s} {size / 2**20:8.2f}")
    print(f"  {'total (allocated)':33s} {total / 2**20:8.2f}")


def symbols(path):
    print("== symbol bytes by origin")
    tot = collections.Counter()
    cnt = collections.Counter()
    names = collections.Counter()
    rust_big = []
    for line in open(path, errors="replace"):
        p = line.split()
        if len(p) != 4:
            continue
        size, name = int(p[1], 16), p[3]
        base = re.sub(r"^__(ksymtab|kstrtab|kstrtabns|crc)_", "", name)
        is_rust = base.startswith(("_R", "__rust", "rust_"))
        if base != name:
            kind = "export tables for Rust symbols" if is_rust else "export tables for C symbols"
        elif is_rust:
            kind = "Rust code and data"
            rust_big.append((size, name))
        elif re.search(r"ksu|susfs|kpm|nomount|baseband|bbg", name, re.I):
            kind = "root / hiding additions"
        else:
            kind = "everything else (C, asm)"
        tot[kind] += size
        cnt[kind] += 1
        names[kind] += len(name) + 1
    for kind, size in tot.most_common():
        print(f"  {kind:32s} {size / 2**20:8.2f} MiB  {cnt[kind]:7d} symbols  (names: {names[kind] / 2**20:5.2f} MiB of text)")
    if rust_big:
        print("== largest Rust symbols")
        for size, name in sorted(rust_big, reverse=True)[:12]:
            print(f"  {size:8d}  {name[:120]}")


if __name__ == "__main__":
    try:
        sections(sys.argv[1])
        symbols(sys.argv[2])
    except Exception as e:  # informational tool: report and carry on
        print("size report failed:", e)
    sys.exit(0)
