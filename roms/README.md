# Built-in default ROMs

AltirraOS-XL 3.11 and Altirra 8K BASIC by Avery Lee, extracted from the
atari800 emulator project (src/roms/altirraos_xl.c, altirra_basic.c).

License (both files):
  Copyright (C) 2008-2018 Avery Lee
  Copying and distribution of this file, with or without modification,
  are permitted in any medium without royalty provided the copyright
  notice and this notice are preserved. This file is offered as-is,
  without any warranty.

These are baked into the bitstream as BRAM init (rtl/pocket/default_roms_pkg.vhd,
regenerate with tools/rom_to_vhdl.py) so the core boots with no files on the
SD card. The data slots remain as optional overrides for original Atari ROMs.
