#!/usr/bin/env python3
"""Generate Pocket artwork for the Atari 800XL core:
core icon.bin (36x36) and platform image (521x165).

Format (same as shipped cores): 2 bytes/pixel, brightness in byte 0,
byte 1 zero; the file stores the image rotated 90 degrees counter-clockwise
(file pixel (row r, col c) = original pixel (x = W-1-r, y = c)).
"""
import re
from pathlib import Path

FONT_H = Path(__file__).parent / "font8x8_basic.h"
glyphs = re.findall(
    r"\{\s*((?:0x[0-9A-Fa-f]{2}\s*,\s*){7}0x[0-9A-Fa-f]{2})\s*\}", FONT_H.read_text())
FONT = {chr(i): [int(x, 16) for x in re.split(r"\s*,\s*", glyphs[i])] for i in range(128)}

PKG = Path(__file__).parent.parent / "pkg"


def draw_text(img, W, H, text, x0, y0, scale, val=255):
    for ci, ch in enumerate(text):
        g = FONT.get(ch, FONT[" "])
        for ry in range(8):
            for rx in range(8):
                if g[ry] >> rx & 1:
                    for sy in range(scale):
                        for sx in range(scale):
                            x = x0 + (ci * 8 + rx) * scale + sx
                            y = y0 + ry * scale + sy
                            if 0 <= x < W and 0 <= y < H:
                                img[y][x] = val


def draw_fuji(img, W, H, x0, y0, scale, val=255):
    """Atari 'Fuji' mark in a 24x24 design box: a straight centre bar and
    two wings sweeping outward toward the base."""
    for y in range(24 * scale):
        for x in range(24 * scale):
            u, v = x / scale, y / scale
            on = False
            # centre bar: width 4, full height
            if 10 <= u <= 14 and 2 <= v <= 22:
                on = True
            # wings: start near the top centre, sweep outward with slope
            t = (v - 6) / 16.0
            if 0 <= t <= 1:
                # left wing centreline moves from x=8 to x=2
                lc = 8 - 6 * t
                if lc - 1.4 <= u <= lc + 1.4 and v <= 22:
                    on = True
                rc = 16 + 6 * t
                if rc - 1.4 <= u <= rc + 1.4 and v <= 22:
                    on = True
            if on:
                px, py = x0 + x, y0 + y
                if 0 <= px < W and 0 <= py < H:
                    img[py][px] = val


def emit(img, W, H, path):
    out = bytearray()
    for r in range(W):
        for c in range(H):
            out.append(img[c][W - 1 - r])
            out.append(0)
    Path(path).write_bytes(out)
    print(f"wrote {path} ({len(out)} bytes)")


# ---- icon 36x36: fuji mark ----
W, H = 36, 36
icon = [[0] * W for _ in range(H)]
draw_fuji(icon, W, H, 6, 0, 1, 255)
draw_text(icon, W, H, "800", 6, 26, 1, 200)
emit(icon, W, H, PKG / "Cores/cbravoa.Atari800/icon.bin")

# ---- platform image 521x165 ----
W, H = 521, 165
plat = [[0] * W for _ in range(H)]
draw_fuji(plat, W, H, 30, 10, 6, 255)
draw_text(plat, W, H, "ATARI 800XL", 210, 40, 3, 255)
draw_text(plat, W, H, "HOME COMPUTER", 210, 90, 2, 160)
emit(plat, W, H, PKG / "Platforms/_images/atari800.bin")
