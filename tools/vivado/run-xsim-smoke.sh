#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Compile, elaborate, and run one deterministic Neptune RTL test in XSim.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
REPO_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd -P)"
OUTPUT_DIR="${1:-$REPO_ROOT/build/vivado/xsim-smoke}"
VIVADO_ROOT="${VIVADO_ROOT:-/opt/amd/Vivado/2023.2}"
TOP=tb_neptune_quantize_s8
SNAPSHOT=neptune_quantize_s8_xsim
export LC_ALL=C

fail() {
  printf 'NEPTUNE_XSIM_SMOKE ERROR: %s\n' "$*" >&2
  exit 1
}

for tool in xvlog xelab xsim; do
  [[ -x "$VIVADO_ROOT/bin/$tool" ]] || fail "missing Vivado 2023.2 simulator tool: $VIVADO_ROOT/bin/$tool"
done
command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is required to record XSim provenance"
for source in \
  "$REPO_ROOT/hdl/rtl/core/neptune_quantize_s8.sv" \
  "$REPO_ROOT/hdl/tb/tb_neptune_quantize_s8.sv"; do
  [[ -f "$source" ]] || fail "missing XSim source: $source"
done

case "$(/usr/bin/uname -m)" in
  x86_64)
    LAUNCH=()
    ;;
  aarch64)
    ROSETTA_EXEC=/opt/neptune-x86-shim/rosetta-vivado-exec
    [[ -x "$ROSETTA_EXEC" ]] || fail "verified Rosetta XSim launcher is unavailable: $ROSETTA_EXEC"
    LAUNCH=("$ROSETTA_EXEC")
    ;;
  *)
    fail "unsupported XSim host architecture: $(/usr/bin/uname -m)"
    ;;
esac

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(CDPATH= cd -- "$OUTPUT_DIR" && pwd -P)"
if find "$OUTPUT_DIR" -mindepth 1 -maxdepth 1 -print -quit | grep -q .; then
  fail "output directory must be empty: $OUTPUT_DIR"
fi
cd "$OUTPUT_DIR"

"${LAUNCH[@]}" "$VIVADO_ROOT/bin/xsim" --version >xsim.version
grep -Fqx 'Vivado Simulator v2023.2' xsim.version || \
  fail "XSim version is not the required 2023.2 release"
(
  cd "$REPO_ROOT"
  sha256sum \
    tools/vivado/run-xsim-smoke.sh \
    hdl/rtl/core/neptune_quantize_s8.sv \
    hdl/tb/tb_neptune_quantize_s8.sv
) >neptune_xsim_inputs.sha256

printf '%s\n' \
  'NEPTUNE_XSIM_SMOKE START' \
  "top=$TOP" \
  "snapshot=$SNAPSHOT" \
  "output_dir=$OUTPUT_DIR"

"${LAUNCH[@]}" "$VIVADO_ROOT/bin/xvlog" -sv \
  "$REPO_ROOT/hdl/rtl/core/neptune_quantize_s8.sv" \
  "$REPO_ROOT/hdl/tb/tb_neptune_quantize_s8.sv"
"${LAUNCH[@]}" "$VIVADO_ROOT/bin/xelab" \
  --timescale 1ns/1ps "$TOP" -s "$SNAPSHOT"
"${LAUNCH[@]}" "$VIVADO_ROOT/bin/xsim" "$SNAPSHOT" -runall | tee xsim.console

grep -Fqx 'tb_neptune_quantize_s8 PASS' xsim.console || \
  fail "testbench PASS marker is absent"
for artifact in xsim.version neptune_xsim_inputs.sha256 xvlog.log xelab.log xsim.console; do
  [[ -s "$artifact" ]] || fail "XSim artifact is missing or empty: $OUTPUT_DIR/$artifact"
done
sha256sum xsim.version neptune_xsim_inputs.sha256 xvlog.log xelab.log \
  xsim.console >neptune_xsim_artifacts.sha256
printf '%s\n' "NEPTUNE_XSIM_SMOKE PASS manifest=$OUTPUT_DIR/neptune_xsim_artifacts.sha256"
