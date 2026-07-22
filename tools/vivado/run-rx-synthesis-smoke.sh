#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Run the board-independent Neptune RX pipeline synthesis smoke test.

set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
REPO_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd -P)"
TCL_SCRIPT="$SCRIPT_DIR/neptune-rx-synthesis-smoke.tcl"
OUTPUT_DIR="${1:-$REPO_ROOT/build/vivado/rx-synthesis-smoke}"
VIVADO_COMMAND="${VIVADO_BIN:-vivado}"
export LC_ALL=C

SYNTHESIS_INPUTS=(
  tools/vivado/run-rx-synthesis-smoke.sh
  tools/vivado/neptune-rx-synthesis-smoke.tcl
  tools/vivado/neptune-rx-synthesis-smoke.xdc
  hdl/rtl/core/neptune_sample_clock.sv
  hdl/rtl/core/neptune_rx_ingress.sv
  hdl/rtl/core/neptune_dc_correct.sv
  hdl/rtl/core/neptune_widely_linear_correct.sv
  hdl/rtl/core/neptune_dual_correction_pipeline.sv
  hdl/rtl/vendor/neptune_fractional_fir_stage_stub.sv
  hdl/rtl/core/neptune_resampler_timebase.sv
  hdl/rtl/core/neptune_resampler_55m.sv
  hdl/rtl/core/neptune_s8bf_buffer.sv
  hdl/rtl/core/neptune_quantize_s8.sv
  hdl/rtl/core/neptune_pack_samples.sv
  hdl/rtl/core/neptune_rx_pipeline.sv
)

fail() {
  printf 'NEPTUNE_VIVADO_SYNTH_SMOKE ERROR: %s\n' "$*" >&2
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

[[ -f "$TCL_SCRIPT" ]] || fail "missing Tcl driver: $TCL_SCRIPT"
command -v sha256sum >/dev/null 2>&1 || fail "sha256sum is required to record synthesis provenance"
for relative_path in "${SYNTHESIS_INPUTS[@]}"; do
  [[ -f "$REPO_ROOT/$relative_path" ]] || fail "missing synthesis input: $relative_path"
done

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(CDPATH= cd -- "$OUTPUT_DIR" && pwd -P)"
if find "$OUTPUT_DIR" -mindepth 1 -maxdepth 1 -print -quit | grep -q .; then
  fail "output directory must be empty: $OUTPUT_DIR"
fi

"${VIVADO_LAUNCH[@]}" -version >"$OUTPUT_DIR/vivado.version"
grep -Eiq '^vivado v2023\.2([^0-9]|$)' "$OUTPUT_DIR/vivado.version" || \
  fail "Vivado version is not the required 2023.2 release"
(
  cd "$REPO_ROOT"
  sha256sum "${SYNTHESIS_INPUTS[@]}"
) >"$OUTPUT_DIR/neptune_rx_pipeline_inputs.sha256"

printf '%s\n' \
  'NEPTUNE_VIVADO_SYNTH_SMOKE START' \
  'scope=out-of-context-synthesis-only' \
  'top=neptune_rx_pipeline' \
  'part=xc7z020clg400-1' \
  'sample_clock_hz=61440000' \
  "output_dir=$OUTPUT_DIR"

# This is deliberately synthesis-only. A board implementation and bitstream
# require the generated FIR implementation, verified board XDC, and PS handoff.
HASH_MANIFEST="$OUTPUT_DIR/neptune_rx_pipeline_artifacts.sha256"
# Vivado creates incidental host-probe files in its process working directory.
# Keep those writes in the declared artifact tree so an immutable source
# checkout remains both clean and read-only throughout synthesis.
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
  neptune_rx_pipeline_inputs.sha256
  neptune_rx_pipeline_synth.dcp
  neptune_rx_pipeline_utilization.rpt
  neptune_rx_pipeline_timing_summary.rpt
  neptune_rx_pipeline_timing_checks.rpt
)
for artifact in "${ARTIFACTS[@]}"; do
  [[ -s "$OUTPUT_DIR/$artifact" ]] || fail "Vivado artifact is missing or empty: $OUTPUT_DIR/$artifact"
done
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

printf '%s\n' "NEPTUNE_VIVADO_SYNTH_SMOKE PASS manifest=$HASH_MANIFEST"
