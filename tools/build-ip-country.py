#!/usr/bin/env python3
"""Convert DB-IP IP to Country Lite CSV.gz to the app's IPCT1 resource."""

import argparse
import csv
import gzip
import ipaddress
import struct
from pathlib import Path


def encode(source):
    ranges = {4: [], 6: []}
    for first, last, code in csv.reader(source):
        low, high = map(ipaddress.ip_address, (first, last))
        if (low.version != high.version or low > high or len(code) != 2
                or any(letter not in "ABCDEFGHIJKLMNOPQRSTUVWXYZ" for letter in code)):
            raise ValueError(f"Invalid IP range or country code: {first}, {last}, {code}")
        ranges[low.version].append((int(low), int(high), code))

    tables = []
    for version, width in [(4, 4), (6, 16)]:
        rows = bytearray()
        previous_end = -1
        previous_code = None

        def append(address, code):
            nonlocal previous_code
            if code != previous_code:
                rows.extend(address.to_bytes(width, "big"))
                rows.extend(code.encode("ascii"))
                previous_code = code

        for low, high, code in sorted(ranges[version]):
            if low <= previous_end:
                raise ValueError(f"Overlapping IPv{version} ranges at {low}")
            if low > previous_end + 1:
                append(previous_end + 1, "ZZ")
            append(low, code)
            previous_end = high
        if previous_end < (1 << (width * 8)) - 1:
            append(previous_end + 1, "ZZ")
        tables.append((len(rows) // (width + 2), rows))

    return b"IPCT1" + struct.pack(">II", tables[0][0], tables[1][0]) + tables[0][1] + tables[1][1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv_gz", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    with gzip.open(args.csv_gz, "rt", encoding="ascii", newline="") as source:
        args.output.write_bytes(encode(source))


if __name__ == "__main__":
    main()
