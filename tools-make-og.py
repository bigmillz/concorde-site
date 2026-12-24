#!/usr/bin/env python3
"""Concorde share card — the 1200x630 og:image.

Same parts as the hero, composed for a small card: the mark, the wordmark
in Michroma under the silver ramp, the brand line, and a quiet starfield.
Drawn 2x and downsampled; PIL has no antialiasing of its own.

Text is baked, so this file is the one place the card's wording lives —
regenerate rather than hand-editing the PNG.
"""
import math
import os
import random
import sys

from PIL import Image, ImageDraw, ImageFont

OUT = sys.argv[1] if len(sys.argv) > 1 else "og.png"
FONT = "/Users/patrickmiller/Code/concorde-vpn/fonts/Michroma-Regular.ttf"

X = 2
W, H = 1200 * X, 630 * X
BG = (16, 16, 19)
FAINT = (142, 142, 142)
STOPS = [(0.00, (0x78, 0x7e, 0x89)),
         (0.55, (0xb7, 0xbc, 0xc6)),
         (1.00, (0xf4, 0xf5, 0xf8))]

# The mark (2026-12-23): four strokes that fan open a little as they rise.
# The same numbers as index.html and the three apps' icon generators.
VB = (1.0, 3.5, 28.9, 12.5)
LINES = [(2, 15, 5, 12), (6.096, 15, 12.134, 9.5),
         (10.408, 15, 20.055, 7), (14.968, 15, 28.902, 4.5)]
STROKE = 2.0
# the hero's light (its wh gradient): one run across the whole mark, dark at
# the back and white at the front
LIGHT_FROM, LIGHT_TO = (1, 16), (28.9, 4)
LIGHT = [(0.00, (0x7f, 0x86, 0x93)), (0.45, (0xb9, 0xbe, 0xc8)),
         (1.00, (0xff, 0xff, 0xff))]


def grad_rgb(t):
    t = max(0.0, min(1.0, t))
    for i in range(len(STOPS) - 1):
        t0, c0 = STOPS[i]
        t1, c1 = STOPS[i + 1]
        if t <= t1:
            f = 0.0 if t1 == t0 else (t - t0) / (t1 - t0)
            return tuple(int(c0[j] + (c1[j] - c0[j]) * f) for j in range(3))
    return STOPS[-1][1]


def ramp(w, h):
    """Horizontal silver ramp — the wordmark's own --silver treatment."""
    img = Image.new("RGB", (w, h))
    d = ImageDraw.Draw(img)
    for x in range(w):
        d.line([(x, 0), (x, h)], fill=grad_rgb(x / max(1, w - 1)))
    return img


def light_rgb(t):
    t = max(0.0, min(1.0, t))
    for (t0, c0), (t1, c1) in zip(LIGHT, LIGHT[1:]):
        if t <= t1:
            f = (t - t0) / (t1 - t0)
            return tuple(int(p + (q - p) * f) for p, q in zip(c0, c1))
    return LIGHT[-1][1]


def starfield(img):
    """Sparse and dim: atmosphere, never a texture that fights the type."""
    rnd = random.Random(1969)          # Concorde's first flight
    d = ImageDraw.Draw(img, "RGBA")
    for _ in range(150):
        x, y = rnd.uniform(0, W), rnd.uniform(0, H)
        r = rnd.uniform(0.8, 2.2) * X
        a = int(rnd.uniform(18, 70))
        tone = rnd.choice([(245, 246, 248), (200, 204, 213), (154, 160, 172)])
        d.ellipse([x - r, y - r, x + r, y + r], fill=tone + (a,))
    return img


def center_glow(img):
    """The hero's radial lift, so the card isn't a flat black rectangle."""
    g = Image.new("L", (W, H), 0)
    d = ImageDraw.Draw(g)
    cx, cy, rad = W / 2, H * 0.42, W * 0.42
    steps = 90
    for i in range(steps, 0, -1):
        t = i / steps
        r = rad * t
        d.ellipse([cx - r, cy - r, cx + r, cy + r],
                  fill=int(26 * (1 - t) ** 2))
    img.paste(Image.new("RGB", (W, H), (200, 204, 213)), (0, 0), g)
    return img


def mark(width):
    """The hero's mark, `width` wide: solid strokes under one light."""
    vx, vy, vw, vh = VB
    k = width / vw
    size = (width, int(round(vh * k)))
    r = STROKE * k / 2.0
    m = Image.new("L", size, 0)
    d = ImageDraw.Draw(m)
    for (x1, y1, x2, y2) in LINES:
        ax, ay, bx, by = (x1 - vx) * k, (y1 - vy) * k, (x2 - vx) * k, (y2 - vy) * k
        n = math.hypot(bx - ax, by - ay)
        dx, dy = (bx - ax) / n, (by - ay) / n
        d.polygon([(ax - dy * r, ay + dx * r), (bx - dy * r, by + dx * r),
                   (bx + dy * r, by - dx * r), (ax + dy * r, ay - dx * r)], fill=255)
        for (cx, cy) in ((ax, ay), (bx, by)):
            d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=255)
    (fx, fy), (tx, ty) = LIGHT_FROM, LIGHT_TO
    gx, gy = tx - fx, ty - fy
    layer = Image.new("RGB", size)
    px = layer.load()
    for y in range(size[1]):
        for x in range(size[0]):
            u, v = (x + .5) / k + vx - fx, (y + .5) / k + vy - fy
            px[x, y] = light_rgb((u * gx + v * gy) / (gx * gx + gy * gy))
    layer.putalpha(m)
    return layer


def tracked(draw_img, text, font, track, y, fill=None, ramp_img=None,
            bold_from=None, stroke=0):
    """Michroma with letter-spacing, centred. `bold_from` fakes the heavier
    suffix of the product lockups the same way the site does (synthetic
    weight via stroke)."""
    widths, total = [], 0.0
    for i, ch in enumerate(text):
        sw = stroke if (bold_from is not None and i >= bold_from) else 0
        bb = font.getbbox(ch, stroke_width=sw)
        cw = bb[2] - bb[0]
        widths.append((ch, cw, bb, sw))
        total += cw + track
    total -= track
    x = (W - total) / 2.0
    mask = Image.new("L", (W, H), 0)
    md = ImageDraw.Draw(mask)
    for ch, cw, bb, sw in widths:
        md.text((x - bb[0], y), ch, font=font, fill=255,
                stroke_width=sw, stroke_fill=255)
        x += cw + track
    if ramp_img is not None:
        draw_img.paste(ramp_img, (0, 0), mask)
    else:
        draw_img.paste(Image.new("RGB", (W, H), fill), (0, 0), mask)
    return total


def segments(img, segs, font, track, y, fill):
    """One centred run built from (text, stroke) pairs, so the product
    lockups keep their heavier suffix — CONCORDE + **AI** — the way the
    brand requires everywhere the composite appears."""
    items, total = [], 0.0
    for text, sw in segs:
        for ch in text:
            bb = font.getbbox(ch, stroke_width=sw)
            cw = bb[2] - bb[0]
            items.append((ch, cw, bb, sw))
            total += cw + track
    total -= track
    x = (W - total) / 2.0
    mask = Image.new("L", (W, H), 0)
    md = ImageDraw.Draw(mask)
    for ch, cw, bb, sw in items:
        md.text((x - bb[0], y), ch, font=font, fill=255,
                stroke_width=sw, stroke_fill=255)
        x += cw + track
    img.paste(Image.new("RGB", (W, H), fill), (0, 0), mask)


def main():
    img = Image.new("RGB", (W, H), BG)
    center_glow(img)
    starfield(img)

    # the mark
    w = mark(int(250 * X))
    img.paste(w, (int((W - w.width) / 2), int(118 * X)), w)

    # wordmark, under the silver ramp
    f_mark = ImageFont.truetype(FONT, int(76 * X))
    tracked(img, "CONCORDE", f_mark, int(76 * X * 0.15), int(268 * X),
            ramp_img=ramp(W, H))

    # brand line
    f_slog = ImageFont.truetype(FONT, int(17 * X))
    tracked(img, "FLY CONCORDE, FLY.", f_slog, int(17 * X * 0.34),
            int(372 * X), fill=FAINT)

    # hairline + the three products, so the card says what the link is
    d = ImageDraw.Draw(img)
    d.line([(W * 0.34, 468 * X), (W * 0.66, 468 * X)], fill=(38, 39, 44),
           width=max(1, X))
    f_prod = ImageFont.truetype(FONT, int(16 * X))
    b = max(1, int(1.1 * X))          # synthetic weight for the suffixes
    segments(img, [("ZOAR ", 0), ("VIDEO", b), ("  \u00b7  ", 0),
                   ("CONCORDE", 0), ("GO", b), ("  \u00b7  ", 0),
                   ("CONCORDE", 0), ("VPN", b), ("  \u00b7  ", 0),
                   ("CONCORDE", 0), ("AI", b)],
             f_prod, int(16 * X * 0.15), int(518 * X), (180, 180, 180))

    img.resize((W // X, H // X), Image.LANCZOS).save(OUT)
    print("wrote %s (%dx%d)" % (OUT, W // X, H // X))


if __name__ == "__main__":
    main()
