#!/bin/bash
# Analyze + elaborate + run the atari800_pocket testbench under GHDL (mcode).
# Usage: ./run_sim.sh [run_frames]
set -e
cd "$(dirname "$0")"

GHDL=${GHDL:-$HOME/tools/ghdl-mcode-6.0.0-ubuntu24.04-x86_64/bin/ghdl}
RTL=$(cd ../rtl && pwd)
FLAGS="--std=93c -fsynopsys -fexplicit"
RUN_FRAMES=${1:-3}
EMBEDDED=${2:-0}
DISK=${3:-}

mkdir -p work
cd work

A8=$RTL/common/a8core
CMP=$RTL/common/components
TNG=$RTL/tang
PKT=$RTL/pocket

FILES="
$TNG/bram.vhd
$CMP/generic_ram_infer.vhdl
$CMP/synchronizer.vhdl
$CMP/complete_address_decoder.vhdl
$CMP/delay_line.vhdl
$CMP/latch_delay_line.vhdl
$CMP/mult_infer.vhdl
$CMP/simple_low_pass_filter.vhdl
$CMP/syncreset_enable_divider.vhd
$A8/enable_divider.vhdl
$A8/shared_enable.vhdl
$A8/simple_counter.vhdl
$A8/wide_delay_line.vhdl
$A8/pokey_poly_4.vhdl
$A8/pokey_poly_5.vhdl
$A8/pokey_poly_17_9.vhdl
$A8/pokey_noise_filter.vhdl
$A8/pokey_countdown_timer.vhdl
$A8/pokey_keyboard_scanner.vhdl
$A8/pokey_mixer.vhdl
$A8/pokey_mixer_mux.vhdl
$A8/pot_from_signed.vhdl
$A8/pokey.vhdl
$A8/reg_file.vhdl
$A8/irq_glue.vhdl
$A8/ultime.vhdl
$A8/pia.vhdl
$A8/pbi_rom.vhdl
$A8/antic_counter.vhdl
$A8/antic_dma_clock.vhdl
$A8/antic.vhdl
$A8/gtia_palette.vhdl
$A8/gtia_player.vhdl
$A8/gtia_priority.vhdl
$A8/gtia.vhdl
$A8/cpu_65xx.vhd
$A8/cpu.vhd
$A8/cart_logic.vhd
$A8/covox.vhd
$A8/freezer_logic.vhd
$TNG/fifo_receive.vhd
$RTL/common/sioemu/sio_handler.vhdl
$TNG/vbxe_stub.vhdl
$A8/vbxe_blitter.vhdl
$TNG/address_decoder.vhdl
$A8/internalromram.vhd
$A8/atari800core.vhd
$A8/atari800core_simple_sdram.vhd
$PKT/xex_loader_pkg.vhd
$PKT/sio_disk_server.vhd
$PKT/default_roms_pkg.vhd
$PKT/atari800_pocket.vhd
../atari800_pocket_tb.vhd
"

# multi-pass analysis to converge on unit ordering; final pass must be clean
for pass in 1 2 3; do
    ok=1
    for f in $FILES; do
        if ! $GHDL -a $FLAGS "$f" 2>err.log; then
            ok=0
            if [ $pass = 3 ]; then
                echo "=== analysis failed on pass 3: $f ==="
                cat err.log
                exit 1
            fi
        fi
    done
    [ $ok = 1 ] && break
done
echo "=== analysis clean (pass $pass) ==="

$GHDL -e $FLAGS atari800_pocket_tb

echo "=== running $RUN_FRAMES frames ==="
$GHDL -r $FLAGS atari800_pocket_tb -gRUN_FRAMES="$RUN_FRAMES" -gEMBEDDED_BOOT="$EMBEDDED" ${DISK:+-gDISK_FILE="$DISK"} \
    --ieee-asserts=disable 2>&1 | grep -v "metavalue" > sim_run.log
tail -60 sim_run.log
echo "=== done: frames in sim/work/frame*.ppm, log in stdout ==="
