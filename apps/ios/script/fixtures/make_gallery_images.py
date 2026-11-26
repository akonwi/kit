"""Writes the images script/test_gallery.sh sends: three 3000 × 2000 px
"photos" and a 1206 × 2622 px phone screenshot, each a band of colour with a
grid, so a pan or a page change shows. PNG, made without third-party
packages:

    python3 apps/ios/script/fixtures/make_gallery_images.py /tmp/kit-ios-gallery-images
"""
import os
import struct
import sys
import zlib

IMAGES = [
    ("photo-1.png", 3000, 2000, (196, 84, 60)),
    ("photo-2.png", 3000, 2000, (60, 132, 196)),
    ("screenshot.png", 1206, 2622, (40, 40, 48)),
    ("photo-3.png", 3000, 2000, (72, 160, 96)),
]


def png(width, height, color):
    """A PNG of `color` with a lighter line every 100 px each way."""
    line = bytes(min(255, c + 90) for c in color)
    plain = bytes(color)
    row = b"\0" + b"".join(line if x % 100 == 0 else plain for x in range(width))
    grid = b"\0" + line * width
    raw = b"".join(grid if y % 100 == 0 else row for y in range(height))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")


if __name__ == "__main__":
    folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/kit-ios-gallery-images"
    os.makedirs(folder, exist_ok=True)
    for name, width, height, color in IMAGES:
        with open(os.path.join(folder, name), "wb") as file:
            file.write(png(width, height, color))
        print(os.path.join(folder, name))
