#!/usr/bin/env python3
# Assembles the 6502 XEX boot loader and emits xex_loader.h
# (then: tools/xex_to_vhdl.py xex_loader.h -> rtl/pocket/xex_loader_pkg.vhd)
#
# The core serves this loader as a *virtual bootable disk* on D1:. The Atari
# OS disk-boot reads sectors 1..BLDCNT into RAM at $0700 and JSRs $0706 (load+6).
# From there the loader processes the binary-load format:
#   - leading $FFFF header / optional $FFFF segment separators
#   - per-segment start/end address words followed by that many data bytes
#   - INITAD ($02E2/3): JSR (INITAD) after a segment whose range includes $02E2
#   - RUNAD  ($02E0/1): JMP (RUNAD) at EOF (preset to the first segment's start
#                       so files without an explicit RUNAD still auto-run)
#
# v3 (fast load): the .xex bytes no longer come over SIO. The whole file is
# already in the Pocket's PSRAM, so the core exposes it through three bytes at
# the end of the loader block while the loader runs:
#   FAST_STAT ($07FD) read : bit 7 = end of file, bit 6 = 1 (port present)
#   FAST_DATA ($07FE) read : next file byte (the core advances its pointer)
#   FAST_CMD  ($07FF) write: $5A = start at file byte 0, $A5 = done,
#                            $C3 = pause, $3C = resume (around INITAD calls)
# While paused and after "done" (written right before JMP (RUNAD)) the three
# bytes are plain RAM, so init code and the program never see the port; the
# core re-arms it only at the next Atari reset with a .xex mounted. The store loop is ~34 cycles per byte (~50 KB/s), against
# ~1.5 KB/s for 128-byte sectors at 19,200 baud.
# The 24-bit file length is still patched into the image (REM*) for
# reference; the core reports end of file itself.
#
# v2 (compatibility rewrite, kept): ZERO zero-page use and no buffer in page 6.
# All state lives in absolute memory inside the loader image and bytes are
# stored via SELF-MODIFYING `STA abs`, so the only RAM footprint is the loader
# block at $0700-$07FF (2 sectors), which DOS-format binaries avoid anyway.
#   Limitation that remains: a .xex loading into the loader block itself
#   would overwrite the running loader.
#
# Run:  python3 xex_loader.py [out.h]

import sys
LOAD = 0x0700

# Diagnostic build: paint COLBK at milestones and halt at RUNAD.
DIAG  = False
COLBK = 0x02C8

RUNAD  = 0x02E0
INITAD = 0x02E2
GTIA_COLBK = 0xD01A

# fast port (served by the core, see atari800_pocket.vhd "fast XEX loader")
IMG_SECTORS = 2
FAST_STAT = LOAD + IMG_SECTORS * 128 - 3
FAST_DATA = LOAD + IMG_SECTORS * 128 - 2
FAST_CMD  = LOAD + IMG_SECTORS * 128 - 1
CMD_START = 0x5A
CMD_DONE  = 0xA5
CMD_PAUSE = 0xC3
CMD_RESUME = 0x3C

# ---- minimal 2-pass assembler (absolute addressing for all state) ---
OPC = {
    ('LDA','imm'):0xA9, ('LDA','zp'):0xA5, ('LDA','abs'):0xAD, ('LDA','absx'):0xBD,
    ('STA','abs'):0x8D,
    ('TAX','imp'):0xAA, ('INX','imp'):0xE8,
    ('INC','abs'):0xEE, ('DEC','abs'):0xCE,
    ('CMP','imm'):0xC9, ('CMP','abs'):0xCD,
    ('AND','abs'):0x2D, ('ORA','abs'):0x0D, ('ORA','imm'):0x09,
    ('SBC','imm'):0xE9, ('SBC','abs'):0xED,
    ('SEC','imp'):0x38, ('CLC','imp'):0x18,
    ('BIT','abs'):0x2C,
    ('BNE','rel'):0xD0, ('BEQ','rel'):0xF0, ('BCC','rel'):0x90, ('BCS','rel'):0xB0,
    ('BMI','rel'):0x30, ('BVS','rel'):0x70,
    ('JMP','abs'):0x4C, ('JMP','ind'):0x6C, ('JSR','abs'):0x20, ('RTS','imp'):0x60,
    ('LDY','imm'):0xA0,
}
SIZE = {'imp':1,'imm':2,'zp':2,'absx':3,'abs':3,'ind':3,'indy':2,'rel':2,'byte':1,'word':2}

def assemble(prog):
    labels, pc = {}, LOAD
    for it in prog:                                  # pass 1: resolve labels
        if it[0] == 'label': labels[it[1]] = pc
        else: pc += SIZE[it[1]]
    def v(o):
        if isinstance(o, str):
            if o.startswith('@'): return 0           # core-patched value
            if '+' in o:                             # label+offset (self-mod operands)
                base, off = o.split('+'); return labels[base] + int(off)
            return labels[o]
        return o
    out, pc, patch = [], LOAD, {}
    for it in prog:                                  # pass 2: encode
        if it[0] == 'label': continue
        mnem, mode, opnd = it
        if mode == 'byte':   out.append(v(opnd) & 0xFF)
        elif mode == 'word': x=v(opnd); out += [x&0xFF,(x>>8)&0xFF]
        else:
            op = OPC[(mnem,mode)]
            if mode == 'imp': out.append(op)
            elif mode in ('imm','zp','indy'): out += [op, v(opnd)&0xFF]
            elif mode in ('abs','absx','ind'): x=v(opnd); out += [op, x&0xFF, (x>>8)&0xFF]
            elif mode == 'rel':
                rel = v(opnd) - (pc+2)
                assert -128 <= rel <= 127, f"branch out of range -> {opnd}: {rel}"
                out += [op, rel & 0xFF]
        if isinstance(opnd,str) and opnd.startswith('@'):
            patch[opnd] = len(out)-1
        pc += SIZE[mode]
    return out, labels, patch

def b(x):  return ('?','byte',x)
def w(x):  return ('?','word',x)
def i(m,mode,o=None): return (m,mode,o)
L = lambda n: ('label', n)

prog = [
    # ---- boot header (offset 0..5) ----
    b(0x00), b('@BLDCNT'), w(LOAD), w('boot6'),
    L('boot6'),
    i('JMP','abs','start'),                          # OS JSRs here after loading

    # ---- getbyte (header words only): A=next byte, C=1 on EOF ----
    L('getbyte'),
    i('BIT','abs',FAST_STAT), i('BMI','rel','gb_eof'),
    i('LDA','abs',FAST_DATA),
    i('CLC','imp'), i('RTS','imp'),
    L('gb_eof'),
    i('SEC','imp'), i('RTS','imp'),

    # ---- do_init: JSR (INITAD) — init code RTSes back to our caller ----
    L('do_init'),
    i('JMP','ind',INITAD),

    # ---- end of file: close the port and run (kept near the branches) ----
    L('run'),
    # close the fast port: $07FD-$07FF become plain RAM for the program
    i('LDA','imm',CMD_DONE), i('STA','abs',FAST_CMD),
    *([i('LDA','imm',0x84), i('STA','abs',COLBK), L('dhalt'), i('JMP','abs','dhalt')]
      if DIAG else [i('JMP','ind',RUNAD)]),

    # ---- start ----
    L('start'),
    *([i('LDA','imm',0x34), i('STA','abs',COLBK)] if DIAG else []),
    # Disable BASIC (PORTB bit1 high) so the loaded binary gets RAM at
    # $A000-$BFFF. Needed because the Pocket core boots XEX with BASIC
    # mapped (AltirraOS only disk-boots when the $BFFD flag asks for it).
    i('LDA','abs',0xD301), i('ORA','imm',0x02), i('STA','abs',0xD301),
    # open the fast port at file byte 0; it answers with bit 6 set
    i('LDA','imm',CMD_START), i('STA','abs',FAST_CMD),
    i('BIT','abs',FAST_STAT), i('BVS','rel','port_ok'),
    # no port (should not happen): red screen instead of loading garbage
    i('LDA','imm',0x34), i('STA','abs',GTIA_COLBK),
    L('halt'), i('JMP','abs','halt'),
    L('port_ok'),
    i('LDA','imm',1),   i('STA','abs','FIRSTF'),

    # ---- segment loop ----
    L('nextseg'),
    i('JSR','abs','getbyte'), i('BCS','rel','run'), i('STA','abs','SSTLO'),
    i('JSR','abs','getbyte'), i('BCS','rel','run'), i('STA','abs','SSTHI'),
    # $FFFF separator? (both bytes $FF)
    i('LDA','abs','SSTLO'), i('AND','abs','SSTHI'), i('CMP','imm',0xFF),
    i('BEQ','rel','nextseg'),
    # segment end address
    i('JSR','abs','getbyte'), i('BCS','rel','run'), i('STA','abs','ENDLO'),
    i('JSR','abs','getbyte'), i('BCS','rel','run'), i('STA','abs','ENDHI'),
    # preset RUNAD := first segment start
    i('LDA','abs','FIRSTF'), i('BEQ','rel','not_first'),
    i('LDA','imm',0), i('STA','abs','FIRSTF'),
    i('LDA','abs','SSTLO'), i('STA','abs',RUNAD),
    i('LDA','abs','SSTHI'), i('STA','abs',RUNAD+1),
    L('not_first'),
    # self-modifying store pointer := segment start
    i('LDA','abs','SSTLO'), i('STA','abs','store_op+1'),
    i('LDA','abs','SSTHI'), i('STA','abs','store_op+2'),
    # data loop: getbyte inlined (end of file inside a segment -> run, as v2)
    L('seg_store'),
    i('BIT','abs',FAST_STAT), i('BMI','rel','run'),
    i('LDA','abs',FAST_DATA),
    L('store_op'),
    i('STA','abs',0x0000),                            # operand self-modified to dst
    # dst == end ?
    i('LDA','abs','store_op+1'), i('CMP','abs','ENDLO'), i('BNE','rel','seg_inc'),
    i('LDA','abs','store_op+2'), i('CMP','abs','ENDHI'), i('BNE','rel','seg_inc'),
    # segment complete -> INITAD?
    i('JSR','abs','seg_has_init'), i('BCC','rel','nextseg'),
    i('LDA','imm',CMD_PAUSE), i('STA','abs',FAST_CMD),
    i('JSR','abs','do_init'),
    i('LDA','imm',CMD_RESUME), i('STA','abs',FAST_CMD),
    i('JMP','abs','nextseg'),
    L('seg_inc'),
    i('INC','abs','store_op+1'), i('BNE','rel','seg_store'),
    i('INC','abs','store_op+2'), i('JMP','abs','seg_store'),

    # ---- seg_has_init: C=1 iff $02E2 lies within [SST..END] ----
    L('seg_has_init'),
    i('LDA','imm',INITAD & 0xFF), i('CMP','abs','SSTLO'),
    i('LDA','imm',INITAD >> 8),   i('SBC','abs','SSTHI'),
    i('BCC','rel','shi_no'),
    i('LDA','abs','ENDLO'), i('CMP','imm',INITAD & 0xFF),
    i('LDA','abs','ENDHI'), i('SBC','imm',INITAD >> 8),
    i('BCC','rel','shi_no'),
    i('SEC','imp'), i('RTS','imp'),
    L('shi_no'),
    i('CLC','imp'), i('RTS','imp'),

    # ---- absolute working state ----
    L('ENDLO'),  b(0), L('ENDHI'), b(0),
    L('SSTLO'),  b(0), L('SSTHI'), b(0),
    L('FIRSTF'), b(0),
    # 24-bit file length, patched in by the core (informational in v3)
    L('REMLO'),  b('@REMLO'), L('REMMID'), b('@REMMID'), L('REMHI'), b('@REMHI'),
]

code, labels, patch = assemble(prog)

BLDCNT   = IMG_SECTORS
FIRSTSEC = BLDCNT + 1          # the core still serves the file from here over SIO
assert len(code) <= FAST_STAT - LOAD, f"loader ({len(code)} bytes) overlaps the fast port"
code[patch['@BLDCNT']] = BLDCNT

img = code + [0] * (BLDCNT * 128 - len(code))         # port bytes stay 0 in RAM

out = sys.argv[1] if len(sys.argv) > 1 else "xex_loader.h"
with open(out, 'w') as f:
    f.write("// Generated by xex_loader.py - DO NOT EDIT.\n")
    f.write("// 6502 binary-load boot loader served as a virtual D1: disk (v3: fast port).\n\n")
    f.write(f"#define XEX_BLDCNT     {BLDCNT}    // loader size in 128-byte sectors\n")
    f.write(f"#define XEX_FIRSTSEC   {FIRSTSEC}    // first sector carrying .xex bytes\n")
    f.write(f"#define XEX_IMG_SIZE   {len(img)}\n")
    f.write(f"#define XEX_REMLO_OFF  {patch['@REMLO']}    // patch offsets for the 24-bit\n")
    f.write(f"#define XEX_REMMID_OFF {patch['@REMMID']}    // file length\n")
    f.write(f"#define XEX_REMHI_OFF  {patch['@REMHI']}\n")
    f.write(f"#define XEX_FAST_STAT_ADDR {FAST_STAT}    // fast port (CPU addresses)\n")
    f.write(f"#define XEX_FAST_DATA_ADDR {FAST_DATA}\n")
    f.write(f"#define XEX_FAST_CMD_ADDR  {FAST_CMD}\n")
    f.write(f"#define XEX_FAST_START     {CMD_START}\n")
    f.write(f"#define XEX_FAST_DONE      {CMD_DONE}\n")
    f.write(f"#define XEX_FAST_PAUSE     {CMD_PAUSE}\n")
    f.write(f"#define XEX_FAST_RESUME    {CMD_RESUME}\n\n")
    f.write("static unsigned char xex_loader_img[XEX_IMG_SIZE] = {\n")
    for r in range(0, len(img), 12):
        f.write("    " + ",".join(f"0x{x:02x}" for x in img[r:r+12]) + ",\n")
    f.write("};\n")

print(f"loader {len(code)} bytes, BLDCNT={BLDCNT}, FIRSTSEC={FIRSTSEC}, "
      f"fast port ${FAST_STAT:04X}-${FAST_CMD:04X}, "
      f"REM offsets={patch['@REMLO']}/{patch['@REMMID']}/{patch['@REMHI']}")
