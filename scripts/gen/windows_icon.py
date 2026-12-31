#!/usr/bin/env python3
"""Makes assets/app/Hypercode.ico from the pictures in assets/app/Hypercode.icns. macOS only (iconutil).

Usage: python3 scripts/gen/windows_icon.py
Sizes up to 64 are bitmaps, because old readers know nothing else; 256 is a PNG, as Windows wants it.
"""
import pathlib, struct, subprocess, tempfile, zlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
SIZES = [16, 20, 24, 32, 40, 48, 64, 256]


def decode(data):
    """An 8-bit RGBA PNG without interlacing, as rows of premultiplied floats."""
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    at, packed = 8, b""
    while at < len(data):
        length, kind = struct.unpack(">I4s", data[at:at + 8])
        body = data[at + 8:at + 8 + length]
        if kind == b"IHDR":
            width, height, depth, color, _, _, interlace = struct.unpack(">IIBBBBB", body)
            assert (depth, color, interlace) == (8, 6, 0), "not an 8-bit RGBA PNG"
        elif kind == b"IDAT":
            packed += body
        at += length + 12
    raw, stride = zlib.decompress(packed), width * 4
    rows, before = [], bytearray(stride)
    for y in range(height):
        kind, line = raw[y * (stride + 1)], bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - 4] if i >= 4 else 0
            b = before[i]
            c = before[i - 4] if i >= 4 else 0
            if kind == 1: add = a
            elif kind == 2: add = b
            elif kind == 3: add = (a + b) // 2
            elif kind == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                add = a if pa <= pb and pa <= pc else b if pb <= pc else c
            else: add = 0
            line[i] = (line[i] + add) & 255
        rows.append(line)
        before = line
    return [[tuple(r[x * 4 + k] * r[x * 4 + 3] / 255 for k in range(3)) + (r[x * 4 + 3],) for x in range(width)] for r in rows]


def shrink(picture, size):
    """The mean of the area under each pixel."""
    source = len(picture)
    if source == size: return picture
    k = source / size
    spans = []
    for i in range(size):
        start, end = i * k, (i + 1) * k
        spans.append([(p, min(end, p + 1) - max(start, p)) for p in range(int(start), min(source, int(end) + 1)) if min(end, p + 1) > max(start, p)])
    out = []
    for ys in spans:
        row = []
        for xs in spans:
            total = [0.0] * 4
            for y, wy in ys:
                for x, wx in xs:
                    for c in range(4): total[c] += picture[y][x][c] * wx * wy
            row.append(tuple(v / (k * k) for v in total))
        out.append(row)
    return out


def bitmap(picture):
    size = len(picture)
    pixels, mask = b"", b""
    for row in reversed(picture):
        line = bytearray()
        bits = bytearray((size + 31) // 32 * 4)
        for x, (r, g, b, a) in enumerate(row):
            alpha = round(a)
            line += bytes(min(255, round(v * 255 / a)) if alpha else 0 for v in (b, g, r)) + bytes([alpha])
            if not alpha: bits[x // 8] |= 0x80 >> x % 8
        pixels += bytes(line)
        mask += bytes(bits)
    return struct.pack("<IiiHHIIiiII", 40, size, size * 2, 1, 32, 0, len(pixels) + len(mask), 0, 0, 0, 0) + pixels + mask


with tempfile.TemporaryDirectory() as folder:
    iconset = pathlib.Path(folder) / "Hypercode.iconset"
    subprocess.run(["iconutil", "-c", "iconset", str(ROOT / "assets/app/Hypercode.icns"), "-o", str(iconset)], check=True)
    files = {len(decode(p.read_bytes())): p.read_bytes() for p in iconset.glob("*.png")}
pictures = {size: decode(data) for size, data in files.items()}
largest = max(pictures)
assert largest >= 256

entries = [(s, files[s] if s == 256 and s in files else bitmap(shrink(pictures.get(s, pictures[largest]), s))) for s in SIZES]
head, body = struct.pack("<HHH", 0, 1, len(entries)), b""
for size, data in entries:
    head += struct.pack("<BBBBHHII", size % 256, size % 256, 0, 0, 1, 32, len(data), 6 + 16 * len(entries) + len(body))
    body += data
(ROOT / "assets/app/Hypercode.ico").write_bytes(head + body)
print("assets/app/Hypercode.ico:", ", ".join(map(str, SIZES)))
