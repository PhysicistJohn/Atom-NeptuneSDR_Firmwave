"""Portable source and simulation contracts for DDC/STFT composition."""

import importlib.util
from pathlib import Path
import shutil
import unittest


ROOT = Path(__file__).resolve().parents[1]
DDC = ROOT / "hdl" / "rtl" / "core" / "neptune_ddc_product_engine.sv"
STFT = ROOT / "hdl" / "rtl" / "core" / "neptune_stft_product_engine.sv"
DOC = ROOT / "docs" / "DDC_STFT_PRODUCT_ENGINES.md"


def _load_hdl_checker():
    path = ROOT / "hdl" / "scripts" / "check_hdl.py"
    spec = importlib.util.spec_from_file_location("neptune_check_hdl_products", path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class DdcStftProductEngineTests(unittest.TestCase):
    def test_adversarial_portable_benches_run_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        self.assertEqual(
            _load_hdl_checker().optional_compile(
                (
                    "tb_neptune_ddc_product_engine",
                    "tb_neptune_stft_product_engine",
                )
            ),
            "PASS",
        )

    def test_ddc_has_atomic_elastic_and_explicit_vendor_seams(self):
        source = DDC.read_text(encoding="utf-8")
        for needle in (
            "activation_at_boundary",
            "pending_exact",
            "pending_skipped",
            "NEXT_SAFE_BOUNDARY_TIMESTAMP",
            "pending_next_safe_boundary",
            "pending_activation_timestamp",
            "cfg_applied_ready",
            "!pending_valid && !cfg_applied_valid",
            "cfg_activation_missed_sticky",
            "nco_lookup_phase",
            "neptune_nco nco",
            "neptune_ddc_mixer mixer",
            "neptune_cic_decimator",
            "cic_output_valid && !output_slot_ready",
            "m_axis_first_sample_timestamp",
            "m_axis_input_sample_count",
            "m_axis_metadata_error",
            "preconfiguration_drop_count",
            "output_backpressure_cycles",
            "flush_drop_count",
        ):
            self.assertIn(needle, source)
        self.assertIn("uncompensated decimated product", source)
        self.assertIn(
            "s_axis_sample_timestamp == pending_activation_timestamp", source
        )
        self.assertIn(
            "s_axis_sample_timestamp > pending_activation_timestamp", source
        )
        miss_block = source.split("if (activation_miss) begin", 1)[1].split(
            "if (output_transfer)", 1
        )[0]
        self.assertNotIn("cfg_applied_valid", miss_block)
        self.assertNotIn("active_ddc_revision", miss_block)
        self.assertNotIn("neptune_rx_pipeline", source)

    def test_stft_keeps_first_timestamp_and_exact_fractional_center(self):
        source = STFT.read_text(encoding="utf-8")
        for needle in (
            "neptune_stft_scheduler",
            "neptune_window_multiply",
            "neptune_fft_product_engine",
            "m_store_sequence",
            "m_request_first_sequence",
            "m_request_center_timestamp_x2",
            "{calculated_first_timestamp, 1'b0} + frame_span",
            "s_frame_source_sequence",
            "s_frame_sample_timestamp",
            "frame_identity_error",
            "pending_exact",
            "pending_skipped",
            "NEXT_SAFE_BOUNDARY_TIMESTAMP",
            "pending_next_safe_boundary",
            "cfg_applied_ready",
            "!pending_valid && !cfg_applied_valid",
            "cfg_activation_missed_sticky",
            "sum_feeder_error",
            "request_overflow_count",
            "frame_input_backpressure_cycles",
            "flush_drop_count",
        ):
            self.assertIn(needle, source)
        self.assertNotIn("CENTER_SAMPLE", source)
        self.assertNotIn("reserved", source.lower())
        self.assertIn(
            "s_axis_sample_timestamp == pending_activation_timestamp", source
        )
        self.assertIn(
            "s_axis_sample_timestamp > pending_activation_timestamp", source
        )
        miss_block = source.split("if (pending_skipped) begin", 1)[1].split(
            "if (source_transfer)", 1
        )[0]
        self.assertNotIn("cfg_applied_valid", miss_block)
        self.assertNotIn("active_stft_revision", miss_block)

    def test_documentation_is_truthful_about_unimplemented_resources(self):
        source = DOC.read_text(encoding="utf-8")
        for needle in (
            "explicit overlap-store contact",
            "uncompensated",
            "fixed denominator 2",
            "timestamp_reference = FIRST_SAMPLE",
            "never converted into a late activation",
            "fields remain stable until",
            "cfg_activation_timestamp = UINT64_MAX",
            "remains pending through any unfinished",
            "does not calculate a DFT",
            "Neither product engine is evidence of board routing",
        ):
            self.assertIn(needle, source)


if __name__ == "__main__":
    unittest.main()
