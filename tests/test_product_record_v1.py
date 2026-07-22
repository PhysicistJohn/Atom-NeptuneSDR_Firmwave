"""Lock the typed PS product-record seam to its canonical specification."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SPEC_PATH = ROOT / "specs" / "neptune-product-record-v1.json"
HEADER_PATH = ROOT / "ps" / "include" / "neptune_product_record_v1.h"
EDGE_HEADER_PATH = ROOT / "protocol" / "generated" / "neptune_edge_v1.h"


class ProductRecordV1Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.spec_bytes = SPEC_PATH.read_bytes()
        cls.spec = json.loads(cls.spec_bytes)
        cls.header = HEADER_PATH.read_text(encoding="utf-8")
        cls.edge_header = EDGE_HEADER_PATH.read_text(encoding="utf-8")

    def test_header_pins_exact_spec_hash_and_version(self):
        digest = hashlib.sha256(self.spec_bytes).hexdigest()
        match = re.search(
            r"NEPTUNE_PRODUCT_RECORD_SPEC_SHA256\s+\\\s*\n\s*\"([0-9a-f]{64})\"",
            self.header,
        )
        self.assertIsNotNone(match)
        self.assertEqual(match.group(1), digest)
        self.assertRegex(
            self.header,
            r"NEPTUNE_PRODUCT_RECORD_ABI_MAJOR\s+UINT16_C\(1\)",
        )
        self.assertRegex(
            self.header,
            r"NEPTUNE_PRODUCT_RECORD_ABI_MINOR\s+UINT16_C\(1\)",
        )
        self.assertEqual(self.spec["schema"], "neptune-product-record-v1")
        self.assertEqual(self.spec["abi_major"], 1)
        self.assertEqual(self.spec["abi_minor"], 1)
        self.assertEqual(self.spec["record_size_bytes"], 72)
        self.assertEqual(self.spec["metadata_size_bytes"], 48)
        detector_fields = {
            field["name"]: field for field in self.spec["variants"]["DETECTOR_EVENT"]["fields"]
        }
        trigger_fields = {
            field["name"]: field for field in self.spec["variants"]["TRIGGERED_CAPTURE"]["fields"]
        }
        self.assertEqual(detector_fields["reserved"]["offset"], 44)
        self.assertEqual(detector_fields["reserved"]["required_value"], 0)
        self.assertNotIn("segment_sample_offset", detector_fields)
        self.assertEqual(trigger_fields["segment_sample_offset"]["offset"], 44)
        self.assertNotIn("reserved", trigger_fields)

    def test_packet_discriminators_are_exact_edge_v1_values(self):
        for name, value in self.spec["packet_types"].items():
            with self.subTest(packet_type=name):
                match = re.search(
                    rf"NEPTUNE_EDGE_PACKET_TYPE_{name}\s*=\s*(\d+)",
                    self.edge_header,
                )
                self.assertIsNotNone(match)
                self.assertEqual(int(match.group(1)), value)

    def test_compiler_layout_matches_every_specified_offset(self):
        variant_types = {
            "FFT": "neptune_product_fft_record_v1",
            "STFT": "neptune_product_stft_record_v1",
            "DETECTOR_EVENT": "neptune_product_detector_record_v1",
            "TRIGGERED_CAPTURE": "neptune_product_trigger_record_v1",
            "DUAL_CHANNEL_PRODUCT": "neptune_product_dual_channel_record_v1",
        }
        statements = [
            f'_Static_assert(sizeof(neptune_product_record_v1) == {self.spec["record_size_bytes"]}U, "record size");',
            f'_Static_assert(sizeof(neptune_product_metadata_v1) == {self.spec["metadata_size_bytes"]}U, "metadata size");',
        ]
        for field in self.spec["record_fields"]:
            statements.append(
                f'_Static_assert(offsetof(neptune_product_record_v1, {field["name"]}) == {field["offset"]}U, "record {field["name"]}");'
            )
        for variant_name, variant in self.spec["variants"].items():
            c_type = variant_types[variant_name]
            statements.append(
                f'_Static_assert(sizeof({c_type}) == {variant["size_bytes"]}U, "{variant_name} size");'
            )
            for field in variant["fields"]:
                statements.append(
                    f'_Static_assert(offsetof({c_type}, {field["name"]}) == {field["offset"]}U, "{variant_name} {field["name"]}");'
                )
        source = (
            '#include "neptune_product_record_v1.h"\n'
            + "\n".join(statements)
            + "\nint main(void) { return 0; }\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            source_path = Path(directory) / "layout.c"
            output_path = Path(directory) / "layout"
            source_path.write_text(source, encoding="utf-8")
            result = subprocess.run(
                [
                    "cc",
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-Wpedantic",
                    f"-I{ROOT / 'ps' / 'include'}",
                    str(source_path),
                    "-o",
                    str(output_path),
                ],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            subprocess.run([str(output_path)], check=True)

    def test_contract_is_explicitly_not_wire_or_uapi_v1(self):
        self.assertEqual(self.spec["byte_order"], "native-ps-in-process")
        requirements = "\n".join(self.spec["requirements"])
        self.assertIn("current neptune_stream UAPI v1.0 never carries", requirements)
        self.assertIn("reserved fields remain untouched", requirements)


if __name__ == "__main__":
    unittest.main()
