# atari800-pocket

Atari 800XL core for the **Analogue Pocket** (openFPGA), ported from the
[Tang Nano 20K build](https://github.com/carlosbravoa/atari800_tang_nano20k)
of Mark Watson's `atari800core` (the same chipset RTL used by Atari800_MiSTer).

## Status (v0.4.0 — hardware-confirmed: big carts, activity indicator)

- v0.3 confirmed working on Pocket hardware: ATR disk games boot and play
  at authentic 19200-baud SIO speed; carts, ROMs, reset all working.
- Picking a disk cold-boots the machine automatically (every reset is a true
  cold start via an RTL COLDST poke); picking another disk while one is
  mounted hot-swaps it instead (multi-disk games).
- NTSC 800XL, 128 KB RAM, chipset (6502C/ANTIC/GTIA/POKEY/PIA) verified in
  simulation; timing-clean bitstream for the Pocket's 5CEBA4.
- **Zero-file boot**: AltirraOS-XL 3.11 + Altirra BASIC are embedded in the
  bitstream (freely-distributable replacements, license in `roms/README.md`);
  the OS/BASIC data slots remain as optional overrides for original ROMs
  (`ATARIXL.ROM` / `ATARIBAS.ROM` in `Assets/atari800/common/` auto-load).
- **Console-style boot**: Option is held automatically through the boot
  window, so a cartridge starts directly and no cartridge drops into
  self-test. "Boot to BASIC" in Core Settings restores the BASIC prompt.
- Cartridges up to 4 MB in PSRAM: raw `.rom` (2/4/8/16 K, mapper from size)
  and `.car` (full mapper table: XEGS, MegaCart, AtariMax, OSS, Williams,
  SpartaDOS X, ...). Hardware-confirmed small and large.
- On-screen SIO activity: green "D" (disk transfer) / white "S" (command
  frame) blocks, bottom-left, as on the Tang Nano build.
- "Screen position" slider in Core Settings (live horizontal centering;
  default 12, hardware-tuned).
- Video: native 352x240 into the Pocket scaler at 7.171875 MHz, genlocked
  line-buffer (no frame buffer), Altirra NTSC palette.
- Audio: POKEY 16-bit PCM over I2S (48 kHz).
- **ATR / XFD / XEX loading (phase 2)**: the picked file is streamed whole
  into PSRAM by the APF (like a ROM — no softcore, no firmware); an RTL
  SIO server (`rtl/pocket/sio_disk_server.vhd`, a transcription of the Tang
  firmware's `sio_process_command`) answers D1: STATUS/READ/WRITE through
  the real 19200-baud `sio_handler` serial path. Format detected by content
  magic; XEX served via the baked 6502 boot loader (sectors 1-4, 24-bit
  length patched live). Sector writes persist in PSRAM for the session.
  Disk slot re-picks do NOT reload the bitstream -> mid-game disk swap works.
- Not yet: warp SIO (needs a SIOV-patch/DMA fast path; the Ultra-Speed
  handshake alone wouldn't help - AltirraOS's kernel never polls for it),
  disk write-back to SD, PAL, RAMBO 1088 KB, dual-POKEY stereo,
  on-screen keyboard, second drive (D2:).

## Architecture

```
src/fpga/core/core_top.v      thin Verilog glue: PLL (28.6875 / 7.171875 MHz),
                              APF bridge, 3x data_loader, sound_i2s, input map
rtl/pocket/atari800_pocket.vhd  simulatable wrapper: atari800core_simple_sdram +
                                BRAM memory server (RAM/OS/BASIC/cart) +
                                genlocked 456x262 video framer + CAR parser +
                                virtual keys (Return/Space)
rtl/common/, rtl/tang/        Atari chipset VHDL from the Tang Nano repo
                              (small VHDL-93 portability patches, see git log)
sim/                          GHDL testbench: streams a synthetic OS through
                              the loader path, checks raster geometry, CPU
                              execution and picture content numerically
pkg/                          Pocket SD-card package (Cores/Platforms/Assets)
```

Memory map served from BRAM (matches `address_decoder.vhdl`):
`0x000000` 128 KB RAM · `0x1F0000` BASIC · `0x1F4000` OS · `0x400000` cart.
The core's `SDRAM_*` request/complete handshake is answered in 3 cycles;
the read word is shifted so the addressed byte lands in bits [7:0]
(same contract as `tang_top.sv`).

## Build

```
./build.sh          # Quartus compile -> bitstream.rbf_r -> artwork -> out/
sim/run_sim.sh 3    # GHDL simulation, 3 frames, PPM frame dumps in sim/work/
```

Requires Quartus 25.1std Lite and GHDL (mcode). No JTAG needed.

## Install

Copy `out/*` to the Pocket SD card root, then put the system ROMs in
`Assets/atari800/common/`:

- `ATARIXL.ROM` — 16 KB XL OS
- `ATARIBAS.ROM` — 8 KB Atari BASIC

(Copyrighted, not included; the freely-distributable Altirra OS/BASIC
replacements work too.) Cartridge images go in the same folder.

## Controls

| Pocket | Atari |
|---|---|
| D-pad / A | joystick 1 / fire |
| B | Return |
| X | Space |
| Y | Option (hold at boot to skip BASIC) |
| Start / Select | console Start / Select |
