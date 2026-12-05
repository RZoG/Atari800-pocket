#!/bin/bash
# Full build: Quartus compile -> bit-reversed rbf_r -> assemble SD-card tree in out/
set -e
cd "$(dirname "$0")"

QUARTUS=${QUARTUS:-$HOME/altera_lite/25.1std/quartus/bin/quartus_sh}

echo "=== Quartus compile ==="
(cd src/fpga && "$QUARTUS" --flow compile ap_core)

echo "=== bitstream reverse ==="
python3 tools/reverse_bits.py \
    src/fpga/output_files/ap_core.rbf \
    pkg/Cores/bravo.Atari800/bitstream.rbf_r

echo "=== artwork ==="
python3 tools/make_artwork.py

echo "=== validate JSON ==="
for j in pkg/Cores/bravo.Atari800/*.json pkg/Platforms/*.json; do
    python3 -m json.tool "$j" > /dev/null || { echo "BAD JSON: $j"; exit 1; }
done

echo "=== assemble SD tree in out/ ==="
rm -rf out
mkdir -p out
cp -r pkg/Cores pkg/Platforms out/
# git does not keep empty folders, so create the asset folder here
mkdir -p out/Assets/atari800/common

echo "=== done: copy out/* to the Pocket SD card root ==="
echo "    (plus ATARIXL.ROM / ATARIBAS.ROM into Assets/atari800/common/)"
