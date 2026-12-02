"""Regenerate the PNG and multi-resolution ICO application icons with Python 3."""

from pathlib import Path
import struct
import zlib


def inside_round_rect(x, y, left, top, right, bottom, radius):
    center_x = min(max(x, left + radius), right - radius)
    center_y = min(max(y, top + radius), bottom - radius)
    return (x - center_x) ** 2 + (y - center_y) ** 2 <= radius ** 2


def pixel(x, y):
    if not inside_round_rect(x, y, 1, 1, 31, 31, 7):
        return (0, 0, 0, 0)
    if inside_round_rect(x, y, 5, 11, 27, 21, 5):
        if x < 20 and inside_round_rect(x, y, 6, 12, 26, 20, 4):
            return (237, 244, 255, 255)
        return (88, 108, 138, 255)
    return (24, 33, 49, 255)


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def png(size):
    rows = bytearray()
    for y in range(size):
        rows.append(0)
        for x in range(size):
            samples = [
                pixel((x + dx) * 32 / size, (y + dy) * 32 / size)
                for dx in (0.125, 0.375, 0.625, 0.875)
                for dy in (0.125, 0.375, 0.625, 0.875)
            ]
            alpha = sum(sample[3] for sample in samples)
            if alpha:
                rows.extend(sum(sample[i] * sample[3] for sample in samples) // alpha for i in range(3))
                rows.append(alpha // len(samples))
            else:
                rows.extend((0, 0, 0, 0))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(rows, 9))
        + chunk(b"IEND", b"")
    )


def ico(images):
    directory = bytearray(struct.pack("<HHH", 0, 1, len(images)))
    offset = 6 + 16 * len(images)
    for size, data in images.items():
        directory.extend(struct.pack("<BBBBHHII", size % 256, size % 256, 0, 0, 1, 32, len(data), offset))
        offset += len(data)
    return directory + b"".join(images.values())


if __name__ == "__main__":
    output = Path(__file__).parent
    images = {size: png(size) for size in (16, 24, 32, 48, 64, 128, 256)}
    for size in (32, 128, 256):
        (output / f"{size}x{size}.png").write_bytes(images[size])
    (output / "icon.ico").write_bytes(ico(images))
