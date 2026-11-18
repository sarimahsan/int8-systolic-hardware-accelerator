#!/usr/bin/env bash
set -euo pipefail

mkdir -p docs/diagrams

yosys -q -p "read_verilog -sv rtl/pe.v; hierarchy -top pe; proc; opt; show -colors 2 -width -stretch -format svg -prefix docs/diagrams/pe pe"
yosys -q -p "read_verilog -sv rtl/requant.v; hierarchy -top requant; proc; opt; show -colors 2 -width -stretch -format svg -prefix docs/diagrams/requant requant"
yosys -q -p "read_verilog -sv rtl/pe.v rtl/array.v; chparam -set N 4 array; hierarchy -top array; proc; opt; show -colors 2 -width -stretch -format svg -prefix docs/diagrams/array_4x4 array"
yosys -q -p "read_verilog -sv rtl/pe.v rtl/array.v rtl/requant.v rtl/buffers.v rtl/controller.v rtl/top.v; chparam -set N_ARR 4 top; chparam -set MAX_K 256 top; chparam -set BW_BYTES_PER_CYCLE 8 top; hierarchy -top top; proc; opt; show -colors 2 -width -stretch -format svg -prefix docs/diagrams/top_4x4 top"

rm -f docs/diagrams/*.dot
ls -lh docs/diagrams/
