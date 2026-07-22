"""Release artifacts retain the operational, licensing, and provenance sources."""

import importlib.util
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]
VERIFY_PATH = ROOT / "tools" / "release" / "verify_distribution.py"
VERIFY_SPEC = importlib.util.spec_from_file_location(
    "neptune_verify_distribution", VERIFY_PATH
)
if VERIFY_SPEC is None or VERIFY_SPEC.loader is None:  # pragma: no cover
    raise RuntimeError("cannot load distribution verifier")
VERIFY_DISTRIBUTION = importlib.util.module_from_spec(VERIFY_SPEC)
VERIFY_SPEC.loader.exec_module(VERIFY_DISTRIBUTION)


def _declared_profile_data_files():
    """Return source paths and installed wheel suffixes from pyproject.toml."""

    sources = []
    wheel_suffixes = []
    destination = None
    in_data_files = False
    for raw in (ROOT / "pyproject.toml").read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line == "[tool.setuptools.data-files]":
            in_data_files = True
            continue
        if in_data_files and line.startswith("["):
            break
        if not in_data_files or not line:
            continue
        match = re.fullmatch(r'"([^"]+)"\s*=\s*\["([^"]+)"\]', line)
        if match:
            source = match.group(2)
            sources.append(source)
            wheel_suffixes.append(
                match.group(1) + "/" + source.rsplit("/", 1)[-1]
            )
            destination = None
            continue
        match = re.fullmatch(r'"([^"]+)"\s*=\s*\[', line)
        if match:
            destination = match.group(1)
            continue
        if line == "]":
            destination = None
            continue
        match = re.fullmatch(r'"([^"]+)",?', line)
        if match and destination is not None:
            source = match.group(1)
            sources.append(source)
            wheel_suffixes.append(destination + "/" + source.rsplit("/", 1)[-1])
    return tuple(sources), tuple(wheel_suffixes)


class DistributionTests(unittest.TestCase):
    def test_wheel_verifier_covers_every_declared_profile_data_file(self):
        sources, wheel_suffixes = _declared_profile_data_files()
        self.assertTrue(sources)
        self.assertEqual(
            set(VERIFY_DISTRIBUTION.DECLARED_PROFILE_SOURCE_SUFFIXES), set(sources)
        )
        self.assertEqual(
            set(VERIFY_DISTRIBUTION.DECLARED_PROFILE_WHEEL_SUFFIXES),
            set(wheel_suffixes),
        )
        self.assertEqual(len(sources), len(set(sources)))
        self.assertEqual(len(wheel_suffixes), len(set(wheel_suffixes)))
        self.assertEqual(
            len(VERIFY_DISTRIBUTION.DECLARED_PROFILE_SOURCE_SUFFIXES),
            len(set(VERIFY_DISTRIBUTION.DECLARED_PROFILE_SOURCE_SUFFIXES)),
        )
        self.assertEqual(
            len(VERIFY_DISTRIBUTION.DECLARED_PROFILE_WHEEL_SUFFIXES),
            len(set(VERIFY_DISTRIBUTION.DECLARED_PROFILE_WHEEL_SUFFIXES)),
        )
        self.assertTrue(set(sources) <= set(VERIFY_DISTRIBUTION.SDIST_SUFFIXES))
        for source in sources:
            with self.subTest(path=source):
                self.assertTrue((ROOT / source).is_file())

    def test_wheel_verifier_covers_all_declared_package_profile_json(self):
        expected = {
            "neptunesdr_firmwave/data/" + path.name
            for path in (ROOT / "src" / "neptunesdr_firmwave" / "data").glob("*.json")
        }
        self.assertTrue(expected)
        self.assertTrue(expected <= set(VERIFY_DISTRIBUTION.PACKAGE_WHEEL_SUFFIXES))
        self.assertTrue(expected <= set(VERIFY_DISTRIBUTION.SDIST_SUFFIXES))

    def test_missing_provenance_document_is_rejected(self):
        provenance = "share/neptunesdr-firmwave/docs/PROVENANCE.md"
        names = tuple(
            "archive-root/" + suffix
            for suffix in VERIFY_DISTRIBUTION.WHEEL_SUFFIXES
            if suffix != provenance
        )
        with self.assertRaisesRegex(ValueError, re.escape(provenance)):
            VERIFY_DISTRIBUTION._require_suffixes(
                names, VERIFY_DISTRIBUTION.WHEEL_SUFFIXES, "wheel"
            )

    def test_sdist_manifest_covers_every_nonpackage_source_class(self):
        expected = {
            "include LICENSE",
            "include NOTICE.md",
            "include README.md",
            "include pyproject.toml",
            "include tools/vivado/uname-x86_64",
            "include tools/vivado/gcc-vivado",
            "include tools/vivado/gxx-vivado",
            "include tools/vivado/lscpu-vivado",
            "include tools/vivado/rosetta-vivado-exec",
            "recursive-include board *.env *.json *.md",
            "recursive-include LICENSES *.txt",
            "recursive-include docs *.md",
            "recursive-include firmware *.c",
            "recursive-include hdl *.md *.py *.sv *.tcl *.xdc",
            "recursive-include protocol *.h *.json *.md *.py",
            "recursive-include ps *.c *.h *.md *.py *.yaml Kconfig Makefile",
            "recursive-include scripts *.md *.py *.sh",
            "recursive-include specs *.json",
            "recursive-include tools *.md *.py *.sh *.tcl *.xdc *.yaml Makefile",
        }
        directives = {
            line.strip()
            for line in (ROOT / "MANIFEST.in").read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        }
        self.assertEqual(directives, expected)

        required = (
            "LICENSES/BSD-2-Clause.txt",
            "LICENSES/GPL-2.0-or-later.txt",
            "board/p210/build-plan.json",
            "board/p210/profile.json",
            "board/p210/source-lock.json",
            "board/p210/toolchain-lock.json",
            "docs/ACCEPTANCE.md",
            "docs/BOARD_BUILD.md",
            "docs/CALIBRATION.md",
            "docs/DDC_STFT_PRODUCT_ENGINES.md",
            "docs/FFT_PRODUCT_ENGINE.md",
            "docs/P210_FFT_ABI.md",
            "docs/PL_DETECTOR_ENGINE.md",
            "docs/PL_DUAL_CHANNEL_PRODUCTS.md",
            "docs/PL_TRIGGER_CAPTURE.md",
            "docs/PL_TX_DATAPATH.md",
            "docs/HARDWARE_EVIDENCE.md",
            "docs/NEPTUNE_EDGE_ARCHITECTURE.md",
            "docs/PROVENANCE.md",
            "docs/PS_STATE_SNAPSHOT.md",
            "docs/PS_PRODUCT_RECORD_V1.md",
            "docs/RECOVERY.md",
            "docs/UPSTREAM_CANDIDATES.md",
            "firmware/neptune_fft_streamer.c",
            "hdl/rtl/core/neptune_complex_equalizer.sv",
            "hdl/rtl/core/neptune_detector_engine.sv",
            "hdl/rtl/core/neptune_dual_channel_product_engine.sv",
            "hdl/rtl/core/neptune_dual_correction_pipeline.sv",
            "hdl/rtl/core/neptune_resampler_timebase.sv",
            "hdl/rtl/core/neptune_rx_dma_endpoint.sv",
            "hdl/rtl/core/neptune_rx_dma_product_path.sv",
            "hdl/rtl/core/neptune_rx_product_adapter.sv",
            "hdl/rtl/core/neptune_tx_datapath.sv",
            "hdl/rtl/core/neptune_tx_transform.sv",
            "hdl/rtl/core/neptune_ddc_product_engine.sv",
            "hdl/rtl/core/neptune_fft_product_engine.sv",
            "hdl/rtl/core/neptune_stft_product_engine.sv",
            "hdl/rtl/vendor/neptune_xfft_4096_stub.sv",
            "hdl/tb/tb_neptune_fft_product_engine.sv",
            "hdl/tb/tb_neptune_ddc_product_engine.sv",
            "hdl/tb/tb_neptune_stft_product_engine.sv",
            "hdl/scripts/neptune_complex_equalizer_ooc.xdc",
            "hdl/scripts/neptune_detector_engine_ooc.xdc",
            "hdl/scripts/neptune_tx_datapath_ooc.xdc",
            "hdl/rtl/core/neptune_sample_clock.sv",
            "hdl/rtl/core/neptune_trigger_capture_engine.sv",
            "hdl/scripts/neptune_trigger_capture_ooc.xdc",
            "hdl/scripts/synth_complex_equalizer_ooc.tcl",
            "hdl/scripts/synth_detector_engine_ooc.tcl",
            "hdl/scripts/synth_trigger_capture_ooc.tcl",
            "hdl/scripts/synth_tx_datapath_ooc.tcl",
            "hdl/tb/tb_neptune_config_commit.sv",
            "hdl/tb/tb_neptune_complex_equalizer.sv",
            "hdl/tb/tb_neptune_detector_engine.sv",
            "hdl/tb/tb_neptune_dual_channel_product_engine.sv",
            "hdl/tb/tb_neptune_dual_correction_pipeline.sv",
            "hdl/tb/tb_neptune_resampler_timebase.sv",
            "hdl/tb/tb_neptune_rx_dma_endpoint.sv",
            "hdl/tb/tb_neptune_rx_dma_product_path.sv",
            "hdl/tb/tb_neptune_rx_product_adapter.sv",
            "hdl/tb/tb_neptune_s8bf_strategies.sv",
            "hdl/tb/tb_neptune_trigger_capture_engine.sv",
            "hdl/tb/tb_neptune_tx_datapath.sv",
            "protocol/generated/neptune_edge_v1.h",
            "protocol/generated/neptune_edge_v1.py",
            "protocol/generated/neptune_edge_profile_v1.json",
            "protocol/golden/neptune_edge_v1_vectors.json",
            "ps/include/neptune_pl_registers_v1.h",
            "ps/include/neptune_product_record_v1.h",
            "ps/include/neptune_state_snapshot_v1.h",
            "ps/include/neptune_stream_uapi.h",
            "scripts/board_doctor.py",
            "scripts/build_board.py",
            "scripts/build_bundle.sh",
            "scripts/fetch_firmware.py",
            "scripts/generate_protocol.py",
            "scripts/generate_edge_profile.py",
            "scripts/request_vendor_materials.md",
            "tools/host/Makefile",
            "tools/release/verify_distribution.py",
            "tools/vivado/README.md",
            "tools/vivado/install-vivado-2023.2.sh",
            "tools/vivado/lima-vivado-2023.2.yaml",
            "tools/vivado/lima-vivado-rosetta-2023.2.yaml",
            "tools/vivado/gcc-vivado",
            "tools/vivado/gxx-vivado",
            "tools/vivado/lscpu-vivado",
            "tools/vivado/neptune-rx-synthesis-smoke.tcl",
            "tools/vivado/neptune-rx-synthesis-smoke.xdc",
            "tools/vivado/neptune-fft-ip-smoke.tcl",
            "tools/vivado/neptune-fft-ip-smoke.xdc",
            "tools/vivado/rosetta-vivado-exec",
            "tools/vivado/run-rx-synthesis-smoke.sh",
            "tools/vivado/run-fft-ip-smoke.sh",
            "tools/vivado/run-xsim-smoke.sh",
            "tools/vivado/uname-x86_64",
            "tools/vivado/vm.sh",
            "specs/neptune-edge-control-v1.json",
            "specs/neptune-product-record-v1.json",
            "specs/neptune-edge-data-v1.json",
            "specs/neptune-calibration-bundle-v1.json",
            "specs/neptune-update-manifest-v1.json",
            "specs/p210-firmware-interface-v1.json",
            "specs/p210-hardware-manifest-v1.schema.json",
            "src/neptunesdr_firmwave/data/p210-hardware-candidate-v1.json",
        )
        for relative in required:
            with self.subTest(path=relative):
                self.assertTrue((ROOT / relative).is_file())
