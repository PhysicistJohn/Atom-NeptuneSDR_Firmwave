"""Portable and Vivado-source contracts for the PL FFT product engine."""

import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "hdl" / "rtl" / "core" / "neptune_fft_product_engine.sv"
MODEL = ROOT / "hdl" / "rtl" / "vendor" / "neptune_xfft_4096_stub.sv"
TB = ROOT / "hdl" / "tb" / "tb_neptune_fft_product_engine.sv"
TCL = ROOT / "tools" / "vivado" / "neptune-fft-ip-smoke.tcl"
XDC = ROOT / "tools" / "vivado" / "neptune-fft-ip-smoke.xdc"
RUNNER = ROOT / "tools" / "vivado" / "run-fft-ip-smoke.sh"


def _load_hdl_checker():
    path = ROOT / "hdl" / "scripts" / "check_hdl.py"
    spec = importlib.util.spec_from_file_location("neptune_check_hdl_fft", path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class FftProductEngineTests(unittest.TestCase):
    def test_portable_controller_model_runs_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        self.assertEqual(
            _load_hdl_checker().optional_compile(("tb_neptune_fft_product_engine",)),
            "PASS",
        )

    def test_controller_has_required_frame_and_diagnostic_contracts(self):
        source = CORE.read_text(encoding="utf-8")
        for fft_size in (256, 512, 1024, 2048, 4096):
            self.assertIn(f"13'd{fft_size}", source)
        for needle in (
            "ENCODING_COMPLEX_I16",
            "ENCODING_POWER_U32",
            "m_axis_frame_timestamp",
            "m_axis_configuration_revision",
            "m_axis_calibration_revision",
            "m_axis_product_revision",
            "m_axis_block_exponent",
            "m_axis_frame_overflow_count",
            "event_tlast_unexpected_count",
            "event_tlast_missing_count",
            "input_backpressure_cycles",
            "output_backpressure_cycles",
            "descriptor_high_watermark",
        ):
            self.assertIn(needle, source)
        self.assertNotIn("neptune_rx_pipeline", source)

        model = MODEL.read_text(encoding="utf-8")
        self.assertIn("NEPTUNE_XFFT_VENDOR_IP", model)
        self.assertIn("SYNTHESIS", model)
        self.assertIn("black_box", model)
        self.assertIn("rather than calculating a DFT", model)
        self.assertIn("tb_neptune_fft_product_engine PASS", TB.read_text(encoding="utf-8"))

    def test_vivado_flow_pins_ip_part_configuration_and_artifacts(self):
        tcl = TCL.read_text(encoding="utf-8")
        runner = RUNNER.read_text(encoding="utf-8")
        xdc = XDC.read_text(encoding="utf-8")
        for needle in (
            "set ip_vlnv xilinx.com:ip:xfft:9.1",
            "set part_name xc7z020clg400-1",
            "CONFIG.transform_length {4096}",
            "CONFIG.implementation_options {pipelined_streaming_io}",
            "CONFIG.run_time_configurable_transform_length {true}",
            "CONFIG.scaling_options {block_floating_point}",
            "CONFIG.rounding_modes {convergent_rounding}",
            "CONFIG.throttle_scheme {nonrealtime}",
            "CONFIG.output_ordering {natural_order}",
            "create_ip_run",
            "-jobs 1",
            "report_utilization",
            "report_timing_summary",
            "TIMING_MET",
            "TIMING_NOT_MET",
        ):
            self.assertIn(needle, tcl)
        self.assertIn("HD.CLK_SRC", xdc)
        self.assertNotIn("create_clock", xdc)
        for needle in (
            "neptune_fft_product_engine_inputs.sha256",
            "neptune_fft_product_engine_artifacts.sha256",
            "tools/vivado/run-fft-ip-smoke.sh",
            "vivado.version",
            "Vivado version is not the required 2023.2 release",
            'cd "$OUTPUT_DIR"',
            "xilinx.com:ip:xfft:9.1",
            "output directory must be empty",
            "rosetta-vivado-exec",
            "NEPTUNE_VIVADO_FFT_IP_SMOKE PASS",
        ):
            self.assertIn(needle, runner)
        for forbidden in ("opt_design", "place_design", "route_design", "write_bitstream"):
            self.assertNotIn(forbidden, tcl)

    def test_runner_fails_closed_without_vivado(self):
        environment = os.environ.copy()
        environment["VIVADO_BIN"] = "/definitely/not/a/vivado/executable"
        with tempfile.TemporaryDirectory(prefix="neptune-fft-vivado-") as output:
            result = subprocess.run(
                [RUNNER, output], capture_output=True, text=True, env=environment
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("NEPTUNE_VIVADO_FFT_IP_SMOKE ERROR", result.stderr)
        self.assertIn("Vivado executable not found or not executable", result.stderr)

    def test_runner_has_valid_bash_syntax(self):
        subprocess.run(["bash", "-n", RUNNER], check=True)


if __name__ == "__main__":
    unittest.main()
