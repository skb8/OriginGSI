#!/usr/bin/env python3
"""Preserve raw hidden-API flags when repacking a supported guest framework."""

import argparse
import hashlib
from pathlib import Path
import re
import struct
import zipfile
import zlib


class Dex:
    def __init__(self, data, header=0):
        self.data = data
        self.header = header
        self.strings = self.u32(header + 60)
        self.types = self.u32(header + 68)
        self.protos = self.u32(header + 76)
        self.fields = self.u32(header + 84)
        self.methods = self.u32(header + 92)
        self.class_count = self.u32(header + 96)
        self.classes = self.u32(header + 100)
        mapping = self.u32(header + 52)
        self.hidden = 0
        for i in range(self.u32(mapping)):
            kind, _, _, offset = struct.unpack_from("<HHII", data, mapping + 4 + 12 * i)
            if kind == 0xF000:
                self.hidden = offset
                break

    def u32(self, at):
        return struct.unpack_from("<I", self.data, at)[0]

    def uleb(self, at):
        value = 0
        for i in range(5):
            byte = self.data[at + i]
            value |= (byte & 127) << (7 * i)
            if byte < 128:
                return value, at + i + 1
        raise ValueError(f"Bad ULEB128 at {at}")

    def string(self, index):
        start = self.u32(self.strings + 4 * index)
        _, start = self.uleb(start)
        return self.data[start:self.data.index(0, start)]

    def type_name(self, index):
        return self.string(self.u32(self.types + 4 * index))

    def member(self, group, index):
        if group < 2:
            _, typ, name = struct.unpack_from("<HHI", self.data, self.fields + 8 * index)
            return self.string(name), self.type_name(typ)

        _, proto, name = struct.unpack_from("<HHI", self.data, self.methods + 8 * index)
        offset = self.protos + 12 * proto
        result, types = struct.unpack_from("<II", self.data, offset + 4)
        args = ()
        if types:
            args = tuple(self.type_name(struct.unpack_from("<H", self.data, types + 4 + 2 * i)[0])
                         for i in range(self.u32(types)))
        return self.string(name), args, self.type_name(result)

    def flags(self):
        for i in range(self.class_count):
            definition = self.classes + i * 32
            name = self.type_name(self.u32(definition))
            data_offset = self.u32(definition + 24)
            offset = self.u32(self.hidden + 4 + 4 * i) if self.hidden else 0
            flags = self.hidden + offset if offset else 0
            members = {}
            if data_offset:
                counts = []
                for _ in range(4):
                    count, data_offset = self.uleb(data_offset)
                    counts.append(count)
                for group, count in enumerate(counts):
                    index = 0
                    for _ in range(count):
                        delta, data_offset = self.uleb(data_offset)
                        index += delta
                        _, data_offset = self.uleb(data_offset)  # access flags
                        if group >= 2:
                            _, data_offset = self.uleb(data_offset)  # code item
                        start = flags
                        value, flags = self.uleb(flags) if flags else (0, 0)
                        key = (group, self.member(group, index))
                        if key in members:
                            raise ValueError(f"Duplicate member in {name!r}: {key!r}")
                        members[key] = (value, start, flags)
            yield name, members


def write_uleb(data, value, start, end):
    if start == 0 or value >= 1 << (7 * (end - start)):
        raise ValueError("Original restriction does not fit the repacked slot")
    for pos in range(start, end):
        data[pos] = (value & 127) | (128 if pos + 1 < end else 0)
        value >>= 7


def restore(original, target):
    output = bytearray(target)
    current = Dex(bytes(output))
    stock = dict(original.flags())
    changed = 0
    for name, members in current.flags():
        before = stock.pop(name)
        if before.keys() != members.keys():
            raise ValueError(f"Field or method set changed in {name!r}")
        for key, (value, start, end) in members.items():
            raw, _, _ = before[key]
            if raw != value:
                write_uleb(output, raw, start, end)
                changed += 1
    if stock:
        raise ValueError("Repacked DEX dropped classes")
    output[12:32] = hashlib.sha1(output[32:]).digest()
    struct.pack_into("<I", output, 8, zlib.adler32(output[12:]))
    return output, changed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stock", type=Path)
    parser.add_argument("repacked", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    with zipfile.ZipFile(args.stock) as src, zipfile.ZipFile(args.repacked) as repacked:
        original_segments = []
        for name in src.namelist():
            if not re.fullmatch(r"classes[0-9]*\.dex", name):
                continue
            data = src.read(name)
            if data[:8] == b"dex\n039\0":
                original_segments.append((data, 0))
                continue

            offset = 0
            while offset < len(data):
                if data[offset:offset+8] != b"dex\n041\0":
                    raise ValueError(f"Expected a DEX container header at {offset}")
                original_segments.append((data, offset))
                length = struct.unpack_from("<I", data, offset + 32)[0]
                if length < 120 or offset + length > len(data):
                    raise ValueError("Invalid DEX container length")
                offset += length
        if not original_segments:
            raise ValueError("Stock framework has no DEX entries")

        with zipfile.ZipFile(args.output, "x", compression=zipfile.ZIP_DEFLATED) as out:
            for i, (original, header) in enumerate(original_segments, 1):
                name = "classes.dex" if i == 1 else f"classes{i}.dex"
                data, count = restore(Dex(original, header), repacked.read(name))
                out.writestr(name, data)
                print(f"{name}: restored {count} raw restriction flags", flush=True)
            written = set(out.namelist())
            for entry in repacked.infolist():
                if entry.filename not in written:
                    out.writestr(entry.filename, repacked.read(entry))


if __name__ == "__main__":
    main()
