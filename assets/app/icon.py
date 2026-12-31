#!/usr/bin/env python3
"""Draws the icon of Hypercode, two posts and the slanted bar of a cursor between them, and writes assets/app/Hypercode.icns.

Our own drawing: a rounded square, two capsules and one slanted capsule, as distance functions. Needs nothing but Python.

Run: python3 -I assets/app/icon.py
"""
import math
import pathlib
import struct
import zlib

OUT = pathlib.Path(__file__).resolve().parent / "Hypercode.icns"
# The PNG entries of an icon file: type and size in pixels
ENTRIES = [("icp4", 16), ("icp5", 32), ("ic11", 32), ("ic12", 64), ("ic07", 128), ("ic08", 256), ("ic13", 256), ("ic09", 512), ("ic14", 512), ("ic10", 1024)]


def mix(a, b, t):
    return tuple(x + (y - x) * t for x, y in zip(a, b))


def rounded_square(x, y, half, radius):
    dx, dy = abs(x) - half + radius, abs(y) - half + radius
    return math.hypot(max(dx, 0), max(dy, 0)) + min(max(dx, dy), 0) - radius


def capsule(x, y, ax, ay, bx, by, radius):
    dx, dy = bx - ax, by - ay
    t = min(max(((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy), 0), 1)
    return math.hypot(x - ax - dx * t, y - ay - dy * t) - radius


def cover(distance, pixel):
    return min(max(0.5 - distance / pixel, 0), 1)


def over(color, alpha, below):
    return mix(below, color, alpha)


def draw(size):
    pixel = 1024 / size
    rows = bytearray()
    for j in range(size):
        rows.append(0)  # no filter
        for i in range(size):
            x, y = (i + 0.5) * pixel - 512, (j + 0.5) * pixel - 512
            body = rounded_square(x, y, 412, 186)
            shape = cover(body, pixel)
            shadow = 0.28 * min(max(1 - (rounded_square(x, y - 12, 412, 186) + 6) / 34, 0), 1) ** 2
            color = mix((61, 74, 214), (22, 24, 74), min(max((y + 412) / 824 * 0.8 + (x + 412) / 824 * 0.2, 0), 1))
            color = over((255, 255, 255), 0.16 * cover(abs(body + 5) - 4, pixel) * min(max(-y / 412, 0), 1), color)
            posts = min(capsule(x, y, -170, -200, -170, 200, 46), capsule(x, y, 170, -200, 170, 200, 46))
            color = over((244, 246, 255), cover(posts, pixel), color)
            bar = capsule(x, y, -64, 62, 64, -62, 38)
            color = over((86, 226, 196), cover(bar, pixel), color)
            alpha = shape + shadow * (1 - shape)
            shade = shape / alpha if alpha > 0 else 0
            rows += bytes(int(c * shade + 0.5) for c in color) + bytes([int(alpha * 255 + 0.5)])
    return bytes(rows)


def png(size):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"sRGB", b"\0") + chunk(b"IDAT", zlib.compress(draw(size), 9)) + chunk(b"IEND", b"")


def main():
    images = {size: png(size) for size in sorted({size for _, size in ENTRIES})}
    body = b"".join(kind.encode() + struct.pack(">I", len(images[size]) + 8) + images[size] for kind, size in ENTRIES)
    OUT.write_bytes(b"icns" + struct.pack(">I", len(body) + 8) + body)
    print(f"{OUT.name}: {OUT.stat().st_size} bytes")


main()
