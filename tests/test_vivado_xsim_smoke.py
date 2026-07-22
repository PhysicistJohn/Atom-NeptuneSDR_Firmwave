"""Source-contract tests for the Vivado XSim smoke runner."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "tools" / "vivado" / "run-xsim-smoke.sh"


class VivadoXsimSmokeTests(unittest.TestCase):
    def test_runner_pins_sources_top_timescale_and_provenance(self):
        source = RUNNER.read_text(encoding="utf-8")
        self.assertIn("tb_neptune_quantize_s8", source)
        self.assertIn("neptune_quantize_s8.sv", source)
        self.assertIn("--timescale 1ns/1ps", source)
        self.assertIn("rosetta-vivado-exec", source)
        self.assertIn("xvlog", source)
        self.assertIn("xelab", source)
        self.assertIn("xsim", source)
        self.assertIn("sha256sum", source)
        self.assertIn("Vivado Simulator v2023.2", source)
        self.assertIn("neptune_xsim_inputs.sha256", source)
        self.assertIn("NEPTUNE_XSIM_SMOKE PASS", source)

    def test_runner_fails_closed_without_tool_suite(self):
        environment = os.environ.copy()
        environment["VIVADO_ROOT"] = "/definitely/not/a/vivado/root"
        with tempfile.TemporaryDirectory(prefix="neptune-xsim-smoke-") as output:
            result = subprocess.run(
                [RUNNER, output],
                check=False,
                capture_output=True,
                text=True,
                env=environment,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("NEPTUNE_XSIM_SMOKE ERROR", result.stderr)
        self.assertIn("missing Vivado 2023.2 simulator tool", result.stderr)

    def test_runner_has_valid_bash_syntax(self):
        subprocess.run(["bash", "-n", RUNNER], check=True)


if __name__ == "__main__":
    unittest.main()
