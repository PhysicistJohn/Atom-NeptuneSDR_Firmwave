"""Source-contract tests for the Vivado RX synthesis smoke flow."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
VIVADO_DIR = ROOT / "tools" / "vivado"
RUNNER = VIVADO_DIR / "run-rx-synthesis-smoke.sh"
TCL = VIVADO_DIR / "neptune-rx-synthesis-smoke.tcl"
XDC = VIVADO_DIR / "neptune-rx-synthesis-smoke.xdc"

RTL_DEPENDENCIES = (
    "hdl/rtl/core/neptune_sample_clock.sv",
    "hdl/rtl/core/neptune_rx_ingress.sv",
    "hdl/rtl/core/neptune_dc_correct.sv",
    "hdl/rtl/core/neptune_widely_linear_correct.sv",
    "hdl/rtl/core/neptune_dual_correction_pipeline.sv",
    "hdl/rtl/vendor/neptune_fractional_fir_stage_stub.sv",
    "hdl/rtl/core/neptune_resampler_timebase.sv",
    "hdl/rtl/core/neptune_resampler_55m.sv",
    "hdl/rtl/core/neptune_s8bf_buffer.sv",
    "hdl/rtl/core/neptune_quantize_s8.sv",
    "hdl/rtl/core/neptune_pack_samples.sv",
    "hdl/rtl/core/neptune_rx_pipeline.sv",
)


class VivadoSynthesisSmokeTests(unittest.TestCase):
    def test_flow_pins_part_top_sources_constraint_and_products(self):
        runner = RUNNER.read_text(encoding="utf-8")
        tcl = TCL.read_text(encoding="utf-8")
        xdc = XDC.read_text(encoding="utf-8")

        self.assertIn("xc7z020clg400-1", tcl)
        self.assertIn("set required_vivado_version 2023.2", tcl)
        self.assertIn("version -short", tcl)
        self.assertIn("-mode out_of_context", tcl)
        self.assertIn("-top $top_name", tcl)
        self.assertIn("synth_design", tcl)
        for relative_path in RTL_DEPENDENCIES:
            self.assertTrue((ROOT / relative_path).is_file(), relative_path)
            self.assertEqual(tcl.count(relative_path), 1, relative_path)
            self.assertEqual(runner.count(relative_path), 1, relative_path)

        self.assertIn("16.276041667", xdc)
        self.assertIn("get_ports sample_clk", xdc)
        self.assertIn("write_checkpoint", tcl)
        self.assertIn("report_utilization", tcl)
        self.assertIn("report_timing_summary", tcl)
        self.assertIn("check_timing", tcl)
        self.assertIn("NEPTUNE_VIVADO_SYNTH_SMOKE VIVADO_PASS", tcl)
        self.assertIn("TIMING_MET", tcl)
        self.assertIn("TIMING_NOT_MET", tcl)
        self.assertIn("NEPTUNE_VIVADO_SYNTH_SMOKE PASS", runner)
        self.assertIn("sha256sum", runner)
        self.assertIn("neptune_rx_pipeline_artifacts.sha256", runner)
        self.assertIn("neptune_rx_pipeline_inputs.sha256", runner)
        self.assertIn("vivado.version", runner)
        self.assertIn("output directory must be empty", runner)
        self.assertIn('cd "$OUTPUT_DIR"', runner)
        self.assertIn("incidental host-probe files", runner)
        self.assertIn("out-of-context-synthesis-only", runner)
        self.assertIn("/usr/bin/uname -m", runner)
        self.assertIn("/opt/neptune-x86-shim/rosetta-vivado-exec", runner)

        for forbidden_command in (
            "opt_design",
            "place_design",
            "route_design",
            "write_bitstream",
        ):
            self.assertNotIn(forbidden_command, tcl)

    def test_runner_fails_clearly_when_vivado_is_missing(self):
        environment = os.environ.copy()
        environment["VIVADO_BIN"] = "/definitely/not/a/vivado/executable"
        with tempfile.TemporaryDirectory(prefix="neptune-vivado-smoke-") as output_dir:
            result = subprocess.run(
                [RUNNER, output_dir],
                check=False,
                capture_output=True,
                text=True,
                env=environment,
            )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("NEPTUNE_VIVADO_SYNTH_SMOKE ERROR", result.stderr)
        self.assertIn("Vivado executable not found or not executable", result.stderr)

    def test_runner_has_valid_bash_syntax(self):
        subprocess.run(["bash", "-n", RUNNER], check=True)


if __name__ == "__main__":
    unittest.main()
