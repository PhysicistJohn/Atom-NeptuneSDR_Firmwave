"""Portable source and arithmetic tests for the custom PL data plane."""

from pathlib import Path
import importlib.util
import shutil
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


def load_script(name: str):
    path = ROOT / "hdl" / "scripts" / name
    spec = importlib.util.spec_from_file_location(name.replace(".py", ""), path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class HdlSourceTests(unittest.TestCase):
    def test_reference_arithmetic_and_source_contracts(self):
        checker = load_script("check_hdl.py")
        checker.check_reference_math()
        checker.check_source_contracts()

    def test_scheduled_commit_rtl_runs_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        checker = load_script("check_hdl.py")
        self.assertEqual(
            checker.optional_compile(
                ("tb_neptune_config_commit", "tb_neptune_coefficient_banks")
            ),
            "PASS",
        )

    def test_s8bf_metadata_rtl_runs_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        checker = load_script("check_hdl.py")
        self.assertEqual(
            checker.optional_compile(
                (
                    "tb_neptune_s8bf_buffer",
                    "tb_neptune_s8bf_revision_boundary",
                    "tb_neptune_s8bf_strategies",
                )
            ),
            "PASS",
        )

    def test_complex_equalizer_rtl_runs_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        checker = load_script("check_hdl.py")
        self.assertEqual(
            checker.optional_compile(("tb_neptune_complex_equalizer",)),
            "PASS",
        )

    def test_complex_equalizer_has_bounded_atomic_coefficient_policy(self):
        source = (
            ROOT / "hdl" / "rtl" / "core" / "neptune_complex_equalizer.sv"
        ).read_text(encoding="utf-8")
        self.assertIn("write_candidate_l1 <= GAIN_L1_LIMIT", source)
        self.assertIn("coefficient_magnitude(write_i)", source)
        self.assertIn("activation_due ? !active_bank : active_bank", source)
        self.assertIn("product_equalizer_revision <= effective_revision", source)
        self.assertIn("m_valid && m_ready && |m_clipping", source)

    def test_complex_equalizer_ooc_synthesis_contract(self):
        source = (
            ROOT / "hdl" / "scripts" / "synth_complex_equalizer_ooc.tcl"
        ).read_text(encoding="utf-8")
        self.assertIn("xc7z020clg400-1", source)
        self.assertIn("read_xdc -mode out_of_context", source)
        self.assertIn("-top neptune_complex_equalizer", source)
        self.assertIn("NEPTUNE_EQUALIZER_OOC VIVADO_PASS", source)
        constraint = (
            ROOT / "hdl" / "scripts" / "neptune_complex_equalizer_ooc.xdc"
        ).read_text(encoding="utf-8")
        self.assertIn("16.276041667", constraint)

    def test_s8bf_store_is_bram_shaped_and_exports_canonical_statistics(self):
        source = (
            ROOT / "hdl" / "rtl" / "core" / "neptune_s8bf_buffer.sv"
        ).read_text(encoding="utf-8")
        self.assertEqual(source.count('ram_style = "block"'), 2)
        self.assertIn("m_block_rms_q16_16", source)
        self.assertIn("m_block_peak_q16_16", source)
        self.assertIn("NORMALIZE_POWER", source)
        self.assertNotIn("assign read_word =", source)

    def test_trigger_capture_engine_runs_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        checker = load_script("check_hdl.py")
        self.assertEqual(
            checker.optional_compile(("tb_neptune_trigger_capture_engine",)),
            "PASS",
        )

    def test_trigger_capture_ooc_synthesis_contract(self):
        source = (
            ROOT / "hdl" / "scripts" / "synth_trigger_capture_ooc.tcl"
        ).read_text(encoding="utf-8")
        self.assertIn("xc7z020clg400-1", source)
        self.assertIn("read_xdc -mode out_of_context", source)
        self.assertIn("-top neptune_trigger_capture_engine", source)
        self.assertIn("bridge=absent", source)
        self.assertIn("NEPTUNE_TRIGGER_CAPTURE_OOC VIVADO_PASS", source)
        constraint = (
            ROOT / "hdl" / "scripts" / "neptune_trigger_capture_ooc.xdc"
        ).read_text(encoding="utf-8")
        self.assertIn("16.276041667", constraint)

    def test_detector_engine_runs_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        checker = load_script("check_hdl.py")
        self.assertEqual(
            checker.optional_compile(("tb_neptune_detector_engine",)),
            "PASS",
        )

    def test_detector_engine_ooc_synthesis_contract(self):
        source = (
            ROOT / "hdl" / "scripts" / "synth_detector_engine_ooc.tcl"
        ).read_text(encoding="utf-8")
        self.assertIn("xc7z020clg400-1", source)
        self.assertIn("read_xdc -mode out_of_context", source)
        self.assertIn("-top neptune_detector_engine", source)
        self.assertIn("queue_bundles=4", source)
        self.assertIn("source_adapter=absent packetizer=absent", source)
        self.assertIn("NEPTUNE_DETECTOR_OOC VIVADO_PASS", source)
        constraint = (
            ROOT / "hdl" / "scripts" / "neptune_detector_engine_ooc.xdc"
        ).read_text(encoding="utf-8")
        self.assertIn("16.276041667", constraint)

    def test_tx_datapath_runs_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        checker = load_script("check_hdl.py")
        self.assertEqual(
            checker.optional_compile(("tb_neptune_tx_datapath",)),
            "PASS",
        )

    def test_tx_datapath_fail_closed_contract(self):
        source = (
            ROOT / "hdl" / "rtl" / "core" / "neptune_tx_datapath.sv"
        ).read_text(encoding="utf-8")
        self.assertIn("schedule_start_timestamp <= sample_timestamp", source)
        self.assertIn("persistent_inhibit || hard_disable", source)
        self.assertIn("authenticated_disarm_pulse ||", source)
        self.assertIn("m_tx_valid ? cfg_channel_enable : 2'b00", source)
        self.assertIn("m_tx_valid && !m_tx_ready", source)

    def test_tx_datapath_ooc_synthesis_contract(self):
        source = (
            ROOT / "hdl" / "scripts" / "synth_tx_datapath_ooc.tcl"
        ).read_text(encoding="utf-8")
        self.assertIn("xc7z020clg400-1", source)
        self.assertIn("read_xdc -mode out_of_context", source)
        self.assertIn("-top neptune_tx_datapath", source)
        self.assertIn("board_contact=unrouted", source)
        self.assertIn("NEPTUNE_TX_DATAPATH_OOC VIVADO_PASS", source)
        constraint = (
            ROOT / "hdl" / "scripts" / "neptune_tx_datapath_ooc.xdc"
        ).read_text(encoding="utf-8")
        self.assertIn("16.276041667", constraint)

    def test_resampler_coefficients_are_exact_and_audited(self):
        generator = load_script("generate_resampler.py")
        with tempfile.TemporaryDirectory(prefix="neptune-coeff-") as temporary:
            manifest = generator.generate(Path(temporary))
            generator.validate_manifest(manifest)
            self.assertEqual(manifest["internal_sample_rate_hz"], 61_440_000)
            self.assertEqual(manifest["transport_sample_rate_hz"], 55_000_000)
            self.assertEqual(manifest["overall_interpolation"], 1375)
            self.assertEqual(manifest["overall_decimation"], 1536)
            self.assertEqual([stage["name"] for stage in manifest["stages"]], ["125_128", "11_12"])

    def test_raw_path_has_no_silent_drop_construct(self):
        source = (ROOT / "hdl" / "rtl" / "core" / "neptune_rx_ingress.sv").read_text(encoding="utf-8")
        self.assertIn("dropped_samples       <= dropped_samples + 64'd1", source)
        self.assertIn("discontinuity_pending <= 1'b1", source)


if __name__ == "__main__":
    unittest.main()
