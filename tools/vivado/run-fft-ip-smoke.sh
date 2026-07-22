#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Generate Xilinx FFT v9.1 and synthesize the Neptune product wrapper OOC.

set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
REPO_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd -P)"
TCL_SCRIPT="$SCRIPT_DIR/neptune-fft-ip-smoke.tcl"
OUTPUT_DIR="${1:-$REPO_ROOT/build/vivado/fft-ip-smoke}"
VIVADO_COMMAND="${VIVADO_BIN:-vivado}"
export LC_ALL=C

fail() {
  printf 'NEPTUNE_VIVADO_FFT_IP_SMOKE ERROR: %s\n' "$*" >&2
  exit 1
}

if [[ "$VIVADO_COMMAND" == */* ]]; then
  [[ -x "$VIVADO_COMMAND" ]] || fail "Vivado executable not found or not executable: $VIVADO_COMMAND"
  VIVADO_EXECUTABLE="$VIVADO_COMMAND"
else
  VIVADO_EXECUTABLE="$(command -v "$VIVADO_COMMAND" 2>/dev/null || true)"
  [[ -n "$VIVADO_EXECUTABLE" ]] || fail "Vivado executable '$VIVADO_COMMAND' is not on PATH; install Vivado 2023.2 or set VIVADO_BIN"
fi

case "$(/usr/bin/uname -m)" in
  x86_64)
    VIVADO_LAUNCH=("$VIVADO_EXECUTABLE")
    ;;
  aarch64)
    ROSETTA_EXEC=/opt/neptune-x86-shim/rosetta-vivado-exec
    [[ -x "$ROSETTA_EXEC" ]] || fail "verified Rosetta Vivado launcher is unavailable: $ROSETTA_EXEC"
    VIVADO_LAUNCH=("$ROSETTA_EXEC" "$VIVADO_EXECUTABLE")
    ;;
  *)
    fail "unsupported synthesis host architecture: $(/usr/bin/uname -m)"
    ;;
esac

INPUTS=(
  tools/vivado/run-fft-ip-smoke.sh
  hdl/rtl/core/neptune_fft_product_engine.sv
  tools/vivado/neptune-fft-ip-smoke.tcl
  tools/vivado/neptune-fft-ip-smoke.xdc
)
for input in "${INPUTS[@]}"; do
  [[ -f "$REPO_ROOT/$input" ]] || fail "missing FFT synthesis input: $REPO_ROOT/$input"
done

if [[ -e "$OUTPUT_DIR" ]]; then
  [[ -d "$OUTPUT_DIR" ]] || fail "output path exists and is not a directory: $OUTPUT_DIR"
  [[ -z "$(find "$OUTPUT_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]] ||
    fail "output directory must be empty: $OUTPUT_DIR"
else
  mkdir -p "$OUTPUT_DIR"
fi
OUTPUT_DIR="$(CDPATH= cd -- "$OUTPUT_DIR" && pwd -P)"

"${VIVADO_LAUNCH[@]}" -version >"$OUTPUT_DIR/vivado.version"
grep -Eiq '^vivado v2023\.2([^0-9]|$)' "$OUTPUT_DIR/vivado.version" ||
  fail "Vivado version is not the required 2023.2 release"

printf '%s\n' \
  'NEPTUNE_VIVADO_FFT_IP_SMOKE START' \
  'scope=out-of-context-synthesis-only' \
  'part=xc7z020clg400-1' \
  'top=neptune_fft_product_engine' \
  'ip_vlnv=xilinx.com:ip:xfft:9.1' \
  'fft_lengths=256,512,1024,2048,4096' \
  'clock_hz=100000000' \
  "output_dir=$OUTPUT_DIR"

INPUT_MANIFEST="$OUTPUT_DIR/neptune_fft_product_engine_inputs.sha256"
(
  cd "$REPO_ROOT"
  sha256sum "${INPUTS[@]}"
) >"$INPUT_MANIFEST"

# AMD tools create incidental host-probe files in their process working
# directory. Keep those writes inside the declared output tree so a synthesis
# run never dirties or requires write access to its immutable source checkout.
(
  cd "$OUTPUT_DIR"
  "${VIVADO_LAUNCH[@]}" \
    -mode batch \
    -notrace \
    -journal "$OUTPUT_DIR/vivado.jou" \
    -log "$OUTPUT_DIR/vivado.log" \
    -source "$TCL_SCRIPT" \
    -tclargs "$REPO_ROOT" "$OUTPUT_DIR"
)

ARTIFACTS=(
  vivado.version
  neptune_fft_product_engine_synth.dcp
  neptune_fft_product_engine_utilization.rpt
  neptune_fft_product_engine_timing_summary.rpt
  neptune_fft_product_engine_timing_checks.rpt
  neptune_xfft_4096_ip_status.rpt
  neptune_xfft_4096_properties.txt
  ip/neptune_xfft_4096/neptune_xfft_4096.xci
  vivado.log
  vivado.jou
  neptune_fft_product_engine_inputs.sha256
)
for artifact in "${ARTIFACTS[@]}"; do
  [[ -s "$OUTPUT_DIR/$artifact" ]] || fail "Vivado FFT artifact is missing or empty: $OUTPUT_DIR/$artifact"
done

PROPERTIES="$OUTPUT_DIR/neptune_xfft_4096_properties.txt"
grep -Fx 'ip_vlnv=xilinx.com:ip:xfft:9.1' "$PROPERTIES" >/dev/null ||
  fail "generated IP VLNV is not pinned to xfft 9.1"
grep -Fx 'CONFIG.transform_length=4096' "$PROPERTIES" >/dev/null ||
  fail "generated IP maximum transform length is not 4096"
grep -Fx 'CONFIG.run_time_configurable_transform_length=true' "$PROPERTIES" >/dev/null ||
  fail "generated IP transform length is not run-time configurable"
grep -Fx 'CONFIG.scaling_options=block_floating_point' "$PROPERTIES" >/dev/null ||
  fail "generated IP is not block-floating point"
grep -Fx 'CONFIG.output_ordering=natural_order' "$PROPERTIES" >/dev/null ||
  fail "generated IP output order is not natural"

HASH_MANIFEST="$OUTPUT_DIR/neptune_fft_product_engine_artifacts.sha256"
MANIFEST_TEMP="$HASH_MANIFEST.tmp.$$"
cleanup_manifest_temp() {
  rm -f -- "$MANIFEST_TEMP"
}
trap cleanup_manifest_temp EXIT HUP INT TERM
(
  cd "$OUTPUT_DIR"
  sha256sum "${ARTIFACTS[@]}"
) >"$MANIFEST_TEMP"
mv -f -- "$MANIFEST_TEMP" "$HASH_MANIFEST"
trap - EXIT HUP INT TERM

printf 'NEPTUNE_VIVADO_FFT_IP_SMOKE PASS manifest=%s\n' "$HASH_MANIFEST"
