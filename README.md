# Atari 800XL for Analogue Pocket

An **Atari 800XL home computer** core for the [Analogue Pocket](https://www.analogue.co/pocket)
(openFPGA), ported from the
[Tang Nano 20K build](https://github.com/carlosbravoa/atari800_tang_nano20k)
of Mark Watson's `atari800core` — the same chipset RTL that powers
Atari800_MiSTer.

Insert a cartridge or a disk image and it plays like the real thing:
cycle-exact 6502C, ANTIC, GTIA and POKEY, with disks loading over a real
19,200-baud SIO implementation (patience included, free of charge).

> **Beta release** — this core works and is played on real hardware:
> cartridges, disks and executables all load and run. It is still young,
> so expect rough edges (see the roadmap below for what is not implemented
> yet). Issue reports are very welcome — if a game misbehaves, please open
> an issue with the title and how you loaded it (cartridge / disk /
> executable).

## Features

- **Works out of the box** — AltirraOS-XL and Altirra BASIC (Avery Lee's
  freely-distributable replacement ROMs) are built into the bitstream.
  No files needed on the SD card to boot.
- **Cartridges up to 4 MB** — `.car` with the full mapper table (standard,
  XEGS, switchable XEGS, MegaCart to 4 MB, AtariMax, OSS, Williams,
  SpartaDOS X, Turbosoft, Ultracart, aDawliah, ...) and raw 2/4/8/16 K
  `.rom` dumps (mapper inferred from size).
- **Disk images** — `.atr` / `.xfd`, single and double density, served
  sector-by-sector through the authentic SIO serial protocol. Sector writes
  work during the session.
- **Reset prompt** — after you load a cartridge, disk or program from the
  menu, the core asks **RESET ATARI?** on screen: **A** cold-boots into the
  new file, **B** keeps the machine running (swap disks in a multi-disk
  game, or insert a cartridge without a restart).
- **Executables** — `.xex` / `.com` / `.exe` boot through a built-in
  binary loader (no DOS disk required). Only the 2-sector loader comes over
  SIO; the loader then reads the file straight from the core at roughly
  40-50 KB/s (about 30x faster than 19,200-baud sectors), so a 40 KB game
  is in memory in about a second.
- **Console-style boot** — with a cartridge it goes straight into the game;
  with a disk it boots the disk; with nothing it drops into self-test
  (original OS) — BASIC never gets in the way of a game.
- **On-screen activity** — a green **D** (disk transfer) and white **S**
  (SIO command) appear bottom-left while loading, so long loads are
  visibly alive.
- **Original hardware fidelity** — NTSC or PAL timings from a genlocked
  line-buffer pipeline (no frame buffer, minimal latency), Altirra
  palette, 16-bit POKEY audio at 48 kHz, optional stereo (dual POKEY).
- **Memory expansions** — 64K, 128K (130XE), 320K and 576K (Compy Shop or
  Rambo banking) and 1088K, picked in Core Settings.

## Installation

1. Copy the release folders (`Cores/`, `Platforms/`, `Assets/`) to the
   root of the Pocket SD card.
2. *(Optional)* Put original ROMs in `Assets/atari800/common/`:
   `ATARIXL.ROM` (16 K XL OS) and `ATARIBAS.ROM` (8 K BASIC) are picked up
   automatically and used instead of the built-in AltirraOS. The original
   OS also restores the full rainbow self-test screen.
3. Put game files (`.car`, `.rom`, `.atr`, `.xfd`, `.xex`, `.com`, `.exe`)
   in `Assets/atari800/common/` as well.

## Controls

| Pocket | Atari |
|---|---|
| D-pad | Joystick 1 |
| A | Fire (answers "yes" to the reset prompt) |
| B | Return key (answers "no" to the reset prompt) |
| X | Space key |
| Y | Option |
| Start | Console Start |
| Select | Console Select |

Second controller (docked) maps to joystick 2.

## Core Settings

- **Reset Atari** — cold restart (re-boots the mounted disk/cartridge).
- **Screen position** — live horizontal centering (0–48, default 12).
- **Detach Cartridge** — unload the cartridge and cold-boot.
- **Detach Disk** — switch the drive off (the running program keeps
  running; a later reset boots without it).
- **Stereo POKEY** — adds a second POKEY at `$D210` on the right channel
  (the common stereo upgrade). Mono software then plays on the left
  channel only, so leave it off unless the program is stereo. The second
  POKEY's IRQ is wired to the CPU like on PokeyMAX, so stereo detection
  routines that use its timer interrupt see it.
- **PAL (50 Hz)** — switches ANTIC/GTIA to PAL (312 lines, 50 Hz, PAL
  palette). Software checks this at boot: change it, then **Reset Atari**.
- **Memory size** — 64K (800XL), 128K (130XE, default), 320K / 576K in
  Compy Shop or Rambo banking, 1088K. Banks above 128 KB live in the
  Pocket's second PSRAM chip. Takes effect at the next **Reset Atari**.

## Building from source

Requires Quartus Prime Lite (Cyclone V) and Python 3. GHDL (mcode) is
used for the simulation testbench — no commercial simulator needed.

```
./build.sh          # Quartus compile -> bitstream.rbf_r -> artwork -> out/
sim/run_sim.sh 60 1 sim/boot_test.atr   # full AltirraOS disk-boot sim
SIM=nvc PAL=1 STEREO=1 sim/run_sim.sh 3  # NVC instead of GHDL (e.g. macOS,
                                         # `brew install nvc`), PAL + stereo
SIM=nvc RAM=6 TEST=1 sim/run_sim.sh 2    # 1088K bank test (RAM=0..6)
SIM=nvc STEREO=1 TEST=2 sim/run_sim.sh 2 # stereo POKEY detection test
SIM=nvc TEST=3 sim/run_sim.sh 3          # fast XEX load test (builds a
                                         # test .xex with make_test_xex.py)
SIM=nvc TEST=4 sim/run_sim.sh 3          # reset prompt test
```

The script splits paths on spaces, so run it from a path without spaces.
Set `WORK=<dir>` to run several simulations in parallel.

`out/` is the ready-to-copy SD card tree.

## Architecture

```
src/fpga/core/core_top.v        thin Verilog glue: PLL (28.6875 / 7.171875
                                MHz), APF bridge, data loaders, I2S, input
rtl/pocket/atari800_pocket.vhd  the machine: atari800core + BRAM memory
                                server + genlocked 456x262 video framer +
                                cartridge parser + storage arbiter
rtl/pocket/sio_disk_server.vhd  RTL disk drive: answers D1: STATUS/READ/
                                WRITE through the sio_handler serial engine
                                from the PSRAM-resident disk image
tools/xex_loader.py             6502 boot loader for .xex files (assembled
                                into rtl/pocket/xex_loader_pkg.vhd); it
                                reads the file through the wrapper's fast
                                port at $07FD-$07FF instead of SIO
rtl/common/, rtl/tang/          Atari chipset (Mark Watson / Atari800_MiSTer
                                lineage, via the Tang Nano 20K port)
sim/                            GHDL testbench: boots the real OS from a
                                generated test disk and verifies the
                                raster, CPU and SIO exchange numerically
```

Memory map: the first 128 KB of RAM, OS and BASIC in BRAM; extended RAM
banks above 128 KB (up to 1088K) in the second PSRAM chip, which only the
6502/ANTIC bus uses; the disk image (up to 8 MB) and cartridge (up to 4 MB)
in the first PSRAM behind a priority arbiter (cartridge fetches first — the
6502 bus window waits for no one).

There is **no soft CPU**: the Tang Nano build's PicoRV32 firmware existed
to read the SD card; on the Pocket the host loads files into PSRAM through
the APF data slots, and a small hardware state machine plays the disk
drive. Everything interesting is plain VHDL and simulates in GHDL.

## Roadmap / known limitations

- PAL mode keeps the NTSC master clock (CPU at 1.79 MHz instead of
  1.77 MHz), so PAL software runs ~0.9% fast and sounds ~0.9% sharp
- No Axlon / 4 MB expansion
- Disk writes persist for the session only (no write-back to the SD card)
- Single drive (D1:), no cassette
- No on-screen keyboard yet — BASIC and text adventures are not really
  usable (B and X type Return and Space, that's all)
- `.atr` / `.xfd` disk loads run at the authentic 19,200 baud (only `.xex`
  files use the fast path)
- A `.xex` that loads data into $0700-$07FF overwrites the running loader
  (the same page DOS 2 occupies, so files made for DOS avoid it)

## Credits

- **Mark Watson (foft)** — the Atari 800 core
  ([atari800core](https://github.com/foft/atari800core)), of
  Atari800_MiSTer lineage.
- **Avery Lee (phaeron)** — AltirraOS-XL and Altirra BASIC replacement
  ROMs ([Altirra](https://www.virtualdub.org/altirra.html)).
- **Adam Gastineau (agg23)** — Pocket data loader, I2S and PSRAM
  controller ([openfpga-SNES](https://github.com/agg23/openfpga-SNES)).
- **Analogue** — the openFPGA framework and core template.
- Ported from the author's own
  [atari800_tang_nano20k](https://github.com/carlosbravoa/atari800_tang_nano20k).

## License

Mixed — see [LICENSE.md](LICENSE.md). The Atari core RTL is
(c) Mark Watson, free for **non-commercial use** (contact him for
anything commercial); that condition governs the combined work. Support
components are MIT (agg23), Analogue's openFPGA files, and the Altirra
ROMs under Avery Lee's free-redistribution notice.
