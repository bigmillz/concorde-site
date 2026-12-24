#!/usr/bin/env python3
"""Concorde site favicon — the family mark on a dark tile.

NOT the ConcordeVPN app icon: that one carries a padlock, which is wrong for
a site fronting the whole family.

OPTICAL SIZING IS THE WHOLE POINT HERE. A single master downsampled to 16px
turns into a dark square with a grey smudge in it — the bars collapse into
each other and the dark end of the silver ramp sinks into the tile, so on a
dark browser tab the icon reads as "missing image". Each .ico frame is
therefore drawn from its OWN master: a brighter ramp and less padding as the
canvas shrinks, and at 16px three strokes placed on whole pixels.

PIL cannot do this on its own — `Image.save(sizes=[...])` downsamples one
source image — so the .ico is assembled by hand below. PNG-compressed frames
inside an .ico are understood by every browser that matters.
"""
import io
import math
import os
import struct
import sys

from PIL import Image, ImageDraw

OUT = sys.argv[1] if len(sys.argv) > 1 else "."
X = 8                      # supersample factor

BG = (16, 16, 19)          # --bg #101013

# one light across all the strokes, back to front
STOPS_TRUE = [(0.00, (0x7f, 0x86, 0x93)),
              (0.45, (0xb9, 0xbe, 0xc8)),
              (1.00, (0xff, 0xff, 0xff))]
# Lifted ramp for small frames: the true ramp's dark end is invisible on a
# tile this size.
STOPS_LIFT = [(0.00, (0x9a, 0xa0, 0xad)),
              (0.45, (0xcc, 0xd0, 0xd8)),
              (1.00, (0xff, 0xff, 0xff))]

# The mark (2026-12-23): four strokes that fan open a little as they rise.
# The same numbers as index.html and the three apps' icon generators.
VB = (1.0, 3.5, 28.9, 12.5)
LINES = [(2, 15, 5, 12), (6.096, 15, 12.134, 9.5),
         (10.408, 15, 20.055, 7), (14.968, 15, 28.902, 4.5)]
# 16px, in pixels: four strokes would share 14 pixels and run together, so
# three, four pixels apart, the last running off the tile as it does on the
# app icons.
LINES_16 = [(2.5, 12.9, 5.0, 10.4), (6.5, 12.9, 11.2, 8.7),
            (10.6, 12.9, 19.0, 6.5)]
RADIUS = 0.225             # corner radius as a fraction of the side

# size -> (stroke in viewBox units, padding, ramp)
PLAN = {
    16:  (1.75, 0.0, STOPS_LIFT),       # stroke in pixels
    32:  (1.95, 0.050, STOPS_LIFT),
    48:  (2.0, 0.080, STOPS_TRUE),
    180: (2.0, 0.140, STOPS_TRUE),
}


def grad_rgb(t, stops):
    t = max(0.0, min(1.0, t))
    for i in range(len(stops) - 1):
        t0, c0 = stops[i]
        t1, c1 = stops[i + 1]
        if t <= t1:
            f = 0.0 if t1 == t0 else (t - t0) / (t1 - t0)
            return tuple(int(c0[j] + (c1[j] - c0[j]) * f) for j in range(3))
    return stops[-1][1]


def draw_mark(tile, target):
    """The strokes under one light, onto `tile`."""
    stroke, pad, stops = PLAN[target]
    size = tile.size[0]
    if target == 16:
        lines, k, ox, oy = LINES_16, size / 16.0, 0.0, 0.0
    else:
        vx, vy, vw, vh = VB
        k = size * (1 - 2 * pad) / vw
        lines, ox, oy = LINES, size * pad - vx * k, (size - vh * k) / 2.0 - vy * k
    r = stroke * k / 2.0
    m = Image.new("L", tile.size, 0)
    d = ImageDraw.Draw(m)
    for (x1, y1, x2, y2) in lines:
        ax, ay, bx, by = ox + x1 * k, oy + y1 * k, ox + x2 * k, oy + y2 * k
        n = math.hypot(bx - ax, by - ay)
        dx, dy = (bx - ax) / n, (by - ay) / n
        d.polygon([(ax - dy * r, ay + dx * r), (bx - dy * r, by + dx * r),
                   (bx + dy * r, by - dx * r), (ax + dy * r, ay - dx * r)], fill=255)
        for (cx, cy) in ((ax, ay), (bx, by)):
            d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=255)
    # the light runs corner to corner of the strokes' own box
    x0, y1, x1, y0 = m.getbbox()
    gx, gy = min(x1, size) - x0, y1 - y0
    g = Image.new("RGB", (128, 128))
    px, q = g.load(), size / 128.0
    for y in range(128):
        for x in range(128):
            u, v = (x + .5) * q - x0, (y + .5) * q - y0
            px[x, y] = grad_rgb((u * gx + v * gy) / (gx * gx + gy * gy), stops)
    tile.paste(g.resize(tile.size, Image.BICUBIC), (0, 0), m)


def tile_mask(size):
    m = Image.new("L", (size, size), 0)
    ImageDraw.Draw(m).rounded_rectangle(
        (0, 0, size - 1, size - 1), radius=int(size * RADIUS), fill=255)
    return m


def frame(target):
    """One icon at `target` px, drawn big from its own plan and downsampled."""
    S = target * X
    tile = Image.new("RGB", (S, S), BG)
    draw_mark(tile, target)
    big = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    big.paste(tile, (0, 0), tile_mask(S))
    return big.resize((target, target), Image.LANCZOS)


def write_ico(path, images):
    """Hand-rolled .ico with PNG-compressed frames, one per size."""
    images = sorted(images, key=lambda im: im.size[0])
    blobs = []
    for im in images:
        buf = io.BytesIO()
        im.save(buf, format="PNG", optimize=True)
        blobs.append(buf.getvalue())
    header = struct.pack("<HHH", 0, 1, len(images))     # reserved, type=icon, count
    offset = 6 + 16 * len(images)
    entries, body = b"", b""
    for im, blob in zip(images, blobs):
        w, h = im.size
        entries += struct.pack("<BBBBHHII",
                               0 if w >= 256 else w,    # 0 means 256
                               0 if h >= 256 else h,
                               0, 0, 1, 32, len(blob), offset)
        offset += len(blob)
        body += blob
    with open(path, "wb") as f:
        f.write(header + entries + body)


def main():
    os.makedirs(OUT, exist_ok=True)
    ico_sizes = [16, 32, 48]
    write_ico(os.path.join(OUT, "favicon.ico"), [frame(s) for s in ico_sizes])
    print("  %-24s %s" % ("favicon.ico", "/".join(str(s) for s in ico_sizes)))
    frame(180).save(os.path.join(OUT, "apple-touch-icon.png"))
    print("  %-24s 180x180" % "apple-touch-icon.png")
    # Loose PNG frames too: some browsers prefer an explicit sizes= PNG over
    # picking a frame out of the .ico, and they are the same pixels anyway.
    for s in (16, 32):
        name = "favicon-%d.png" % s
        frame(s).save(os.path.join(OUT, name))
        print("  %-24s %dx%d" % (name, s, s))


if __name__ == "__main__":
    main()
