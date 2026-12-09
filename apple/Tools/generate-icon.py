import math
import pathlib
import struct
import sys
import zlib


def smooth(distance, edge=0.003):
    return max(0.0, min(1.0, 0.5 - distance / edge))


def interpolate(base, front, alpha):
    return tuple(round(b + (f - b) * alpha) for b, f in zip(base, front))


def pixel(x, y):
    radius = math.hypot(x - 0.55, y - 0.46)
    glow = max(0, 1 - radius * 1.8)
    base = (int(13 + 10 * glow), int(20 + 20 * glow), int(28 + 29 * glow))
    if 0.13 < x < 0.87 and 0.13 < y < 0.87:
        lines = min(abs(((axis - 0.5 + 0.055) % 0.11) - 0.055) for axis in (x, y))
        base = interpolate(base, (45, 61, 72), smooth(lines - 0.001) * (1 - min(radius * 1.8, 1)))
    outer = math.hypot(x - 0.481, y - 0.516) - 0.231
    cutout = math.hypot(x - 0.585, y - 0.424) - 0.199
    moon = smooth(max(outer, -cutout))
    color = interpolate(base, (172, 236, 172), moon)
    star_x, star_y = abs(x - 0.667), abs(y - 0.321)
    star = (math.sqrt(star_x / 0.066) + math.sqrt(star_y / 0.079)) - 1
    color = interpolate(color, (214, 186, 248), smooth(star, 0.028))
    spark_x, spark_y = abs(x - 0.743), abs(y - 0.452)
    spark = (math.sqrt(spark_x / 0.027) + math.sqrt(spark_y / 0.031)) - 1
    return interpolate(color, (214, 186, 248), smooth(spark, 0.055))


def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))


def png(size, transparent=False):
    raster = bytearray()
    for row in range(size):
        raster.append(0)
        for column in range(size):
            position = ((column + 0.5) / size, (row + 0.5) / size)
            raster.extend(pixel(*position))
            if transparent:
                corner = math.hypot(*(max(0.0, abs(axis - 0.5) - 0.254) for axis in position))
                raster.append(round(255 * smooth(corner - 0.192, 1 / size)))
    header = struct.pack(">IIBBBBB", size, size, 8, 6 if transparent else 2, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(raster, 9)) + chunk(b"IEND", b""))


def icon_chunk(tag, data):
    return struct.pack(">4sI", tag, len(data) + 8) + data


def icns():
    variants = {
        16: (b"icp4",),
        32: (b"icp5", b"ic11"),
        64: (b"icp6", b"ic12"),
        128: (b"ic07",),
        256: (b"ic08", b"ic13"),
        512: (b"ic09", b"ic14"),
        1024: (b"ic10",),
    }
    images = bytearray()
    for size, tags in variants.items():
        data = png(size, transparent=True)
        for tag in tags:
            images.extend(icon_chunk(tag, data))
    return icon_chunk(b"icns", images)


if __name__ == "__main__":
    path = pathlib.Path(sys.argv[1])
    path.write_bytes(icns() if path.suffix == ".icns" else png(1024))
