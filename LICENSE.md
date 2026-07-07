# Licenses

This repository combines work under several licenses. The most restrictive
condition — **non-commercial use** of the Atari core RTL — governs the
combined work: you may build, use, modify and share this core freely, but
not sell it or include it in a commercial product without permission from
the respective authors.

## Atari chipset RTL — `rtl/common/`, `rtl/tang/`

(c) 2013 Mark Watson. From the file headers:

> I am happy for anyone to use this for non-commercial use.
> If my vhdl files are used commercially or otherwise sold,
> please contact me for explicit permission at scrameta (gmail).
> This applies for source and binary form and derived works.

`rtl/tang/` contains this project's Tang Nano 20K adaptations of the same
code (address decoder, portable BRAM) under the same terms.

## Built-in ROMs — `roms/`, `rtl/pocket/default_roms_pkg.vhd`, `rtl/pocket/xex_loader_pkg.vhd`

AltirraOS-XL 3.11 and Altirra 8K BASIC, Copyright (C) 2008-2018 Avery Lee:

> Copying and distribution of this file, with or without modification,
> are permitted in any medium without royalty provided the copyright
> notice and this notice are preserved. This file is offered as-is,
> without any warranty.

The XEX boot loader (`tools/xex_loader.py`, generated
`xex_loader_pkg.vhd`) is from the atari800_tang_nano20k project.

## Pocket support components — `src/fpga/core/{data_loader.sv, data_unloader.sv, sound_i2s.sv, sync_fifo.sv, psram.sv}`

MIT License, Copyright (c) 2022 Adam Gastineau (openfpga-SNES /
analogue-pocket-utils).

## Analogue openFPGA framework — `src/fpga/apf/`, `src/fpga/core/core_top.v` skeleton, `core_bridge_cmd.v`

(c) Analogue, from the official openFPGA core template, provided for
developing Analogue Pocket cores.

## Everything else — `rtl/pocket/`, `sim/`, `tools/`, glue and build scripts

(c) 2026 Carlos Bravo. MIT License: permission is hereby granted, free of
charge, to any person obtaining a copy of this software, to deal in it
without restriction, subject to including this notice; provided as-is,
without warranty of any kind. (Note that the combined bitstream remains
bound by the non-commercial condition above.)
