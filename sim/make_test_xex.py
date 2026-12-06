#!/usr/bin/env python3
# Writes the .xex used by the fast-loader simulation (TEST=3 in run_sim.sh).
#
#   $FFFF
#   $2000-$21FF  512 data bytes, byte i = (i*i/7 + i) & $FF
#   $3000-$300B  init code: $0601 := $11, $0603 := what $07FE reads
#                (plain RAM, i.e. $00, if the core paused the fast port)
#   $02E2-$02E3  INITAD = $3000
#   $FFFF        (optional separator, exercised on purpose)
#   $3100-...    main code: 8-bit sum of $2000-$21FF -> $0602, then
#                $0600 := $AA if sum, init flag and pause check are right,
#                $55 otherwise; then JMP $C000 (the testbench OS colour loop)
#   $02E0-$02E1  RUNAD = $3100
#
# Usage: make_test_xex.py out.xex

import sys

DATA = [((i * i) // 7 + i) & 0xFF for i in range(512)]
SUM = sum(DATA) & 0xFF
assert SUM != 0   # zero-filled RAM must not pass the check

def seg(start, body):
    end = start + len(body) - 1
    return [start & 0xFF, start >> 8, end & 0xFF, end >> 8] + list(body)

init = [0xA9, 0x11, 0x8D, 0x01, 0x06,          # LDA #$11 / STA $0601
        0xAD, 0xFE, 0x07, 0x8D, 0x03, 0x06,    # LDA $07FE / STA $0603
        0x60]                                  # RTS

main = [
    0xA2, 0x00,                # 3100 LDX #0
    0xA9, 0x00,                # 3102 LDA #0
    0x18,                      # 3104 loop: CLC
    0x7D, 0x00, 0x20,          # 3105 ADC $2000,X
    0x18,                      # 3108 CLC
    0x7D, 0x00, 0x21,          # 3109 ADC $2100,X
    0xE8,                      # 310C INX
    0xD0, 0xF5,                # 310D BNE loop
    0x8D, 0x02, 0x06,          # 310F STA $0602
    0xC9, SUM,                 # 3112 CMP #sum
    0xD0, 0x14,                # 3114 BNE fail
    0xAD, 0x01, 0x06,          # 3116 LDA $0601
    0xC9, 0x11,                # 3119 CMP #$11
    0xD0, 0x0D,                # 311B BNE fail
    0xAD, 0x03, 0x06,          # 311D LDA $0603
    0xD0, 0x08,                # 3120 BNE fail
    0xA9, 0xAA,                # 3122 LDA #$AA
    0x8D, 0x00, 0x06,          # 3124 STA $0600
    0x4C, 0x00, 0xC0,          # 3127 JMP $C000 (testbench colour loop)
    0xA9, 0x55,                # 312A fail: LDA #$55
    0x8D, 0x00, 0x06,          # 312C STA $0600
    0x4C, 0x00, 0xC0,          # 312F JMP $C000
]
assert main[0x14 + 1] == 0x14 and 0x3116 + 0x14 == 0x312A
assert 0x311D + 0x0D == 0x312A and 0x3122 + 0x08 == 0x312A

xex = ([0xFF, 0xFF] + seg(0x2000, DATA) + seg(0x3000, init) +
       seg(0x02E2, [0x00, 0x30]) + [0xFF, 0xFF] + seg(0x3100, main) +
       seg(0x02E0, [0x00, 0x31]))

if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else "fastload_test.xex"
    with open(out, "wb") as f:
        f.write(bytes(xex))
    print(f"wrote {out}: {len(xex)} bytes, data sum ${SUM:02X}")
