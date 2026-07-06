#!/usr/bin/env python3
"""Generate a minimal bootable single-density ATR for testing the SIO path.

Boot sector program: the XL OS loads sector 1 to $0700 and JSRs $0706.
The code there cycles the GTIA background colour forever -- in simulation
the frame pixel sums start changing the moment the disk boot succeeds.
"""
import sys
from pathlib import Path

out = Path(sys.argv[1] if len(sys.argv) > 1 else "boot_test.atr")

SECTORS = 720
SSIZE = 128

boot = bytearray(SSIZE)
# boot header: flags, sector count, load addr $0700, init addr $0706
boot[0:6] = bytes([0x00, 0x01, 0x00, 0x07, 0x06, 0x07])
# $0706: LDX #$00 ; $0708: STX $D01A ; INX ; JMP $0708
boot[6:14] = bytes([0xA2, 0x00, 0x8E, 0x1A, 0xD0, 0xE8, 0x4C, 0x08])
boot[14] = 0x07

img = bytearray(boot) + bytearray(SSIZE * (SECTORS - 1))
paras = len(img) // 16
hdr = bytearray(16)
hdr[0:2] = bytes([0x96, 0x02])            # magic
hdr[2] = paras & 0xFF                     # size in 16-byte paragraphs (lo)
hdr[3] = (paras >> 8) & 0xFF
hdr[4] = SSIZE & 0xFF                     # sector size
hdr[5] = (SSIZE >> 8) & 0xFF
hdr[6] = (paras >> 16) & 0xFF             # size (hi)

out.write_bytes(bytes(hdr) + bytes(img))
print(f"wrote {out}: {16 + len(img)} bytes, {SECTORS} sectors x {SSIZE}")
