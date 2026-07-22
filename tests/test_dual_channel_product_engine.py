"""Focused source and simulation gates for coherent two-channel products."""

import importlib.util
from pathlib import Path
import re
import shutil
import unittest


ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "hdl" / "rtl" / "core" / "neptune_dual_channel_product_engine.sv"


def load_checker():
    path = ROOT / "hdl" / "scripts" / "check_hdl.py"
    spec = importlib.util.spec_from_file_location("neptune_check_hdl_dual", path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class DualChannelProductEngineTests(unittest.TestCase):
    def test_adversarial_rtl_runs_under_icarus(self):
        if shutil.which("iverilog") is None:
            self.skipTest("iverilog is not installed")
        checker = load_checker()
        self.assertEqual(
            checker.optional_compile(
                ("tb_neptune_dual_channel_product_engine",)
            ),
            "PASS",
        )

    def test_fail_closed_and_atomic_source_contract(self):
        source = RTL.read_text(encoding="utf-8")
        for required in (
            "ERROR_CHANNEL_VALIDITY_MISMATCH",
            "ERROR_CHANNEL_TIMESTAMP_MISMATCH",
            "ERROR_DISCONTINUITY",
            "ERROR_BLOCK_REVISION_CHANGE",
            "ERROR_SOURCE_OVERFLOW",
            "ERROR_ARITHMETIC_SATURATION",
            "deferred_error_pending && output_slot_ready",
            "cfg_applied_valid",
            "activation_missed",
            "m_result_complete",
            "m_first_sample_fraction_q32",
            "m_saturated_add_count",
        ):
            self.assertIn(required, source)
        self.assertIn("64'hffff_ffff_ffff_ffff", source)
        self.assertIn("64'sh7fff_ffff_ffff_ffff", source)

    def test_only_exposes_accumulations_not_unimplemented_estimators(self):
        source = RTL.read_text(encoding="utf-8")
        output_names = set(
            re.findall(r"output\s+logic(?:\s+signed)?(?:\s+\[[^]]+\])?\s+(\w+)", source)
        )
        self.assertIn("m_cross_i", output_names)
        self.assertIn("m_cross_q", output_names)
        self.assertNotIn("m_phase", output_names)
        self.assertNotIn("m_delay", output_names)
        self.assertNotIn("m_atan", output_names)

    def test_document_and_distribution_profile_include_product_seam(self):
        document = ROOT / "docs" / "PL_DUAL_CHANNEL_PRODUCTS.md"
        self.assertTrue(document.is_file())
        text = document.read_text(encoding="utf-8")
        self.assertIn("sum(ch0 * conj(ch1))", text)
        self.assertIn("does not implement", text)
        self.assertIn(
            '"docs/PL_DUAL_CHANNEL_PRODUCTS.md"',
            (ROOT / "pyproject.toml").read_text(encoding="utf-8"),
        )


if __name__ == "__main__":
    unittest.main()
