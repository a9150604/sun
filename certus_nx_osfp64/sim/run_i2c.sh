#!/bin/sh
# Icarus Verilog 12+. CPU control is driven by an MMIO BFM in the bank tests.
set -eu
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
run() {
    top=$1
    shift
    echo "Running $top $*"
    if ! iverilog -g2012 -s "$top" "$@" -o "$out/test.vvp" \
           rtl/osfp_i2c.sv rtl/osfp_buffers.sv rtl/osfp_bank.sv sim/cmis_target.sv "sim/$top.sv" \
           2>"$out/compile.log"; then
        cat "$out/compile.log" >&2
        exit 1
    fi
    vvp "$out/test.vvp"
}
run tb_buffers
run tb_osfp_i2c
run tb_i2c_groups
run tb_osfp_bank -Ptb_osfp_bank.N=64
run tb_osfp_bank
run tb_osfp_bank -Ptb_osfp_bank.CACHE_BYTES=13 -Ptb_osfp_bank.FG_BYTES=5
