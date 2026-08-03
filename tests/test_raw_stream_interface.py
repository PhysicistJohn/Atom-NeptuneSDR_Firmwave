"""Raw IQ (Neptune Edge v1 / NEDP) stream interface and guest parity tests."""

from __future__ import annotations

import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SOURCE_TREE = ROOT / "src"
if str(SOURCE_TREE) not in sys.path:
    sys.path.insert(0, str(SOURCE_TREE))

from neptunesdr_firmware.raw_stream import (  # noqa: E402
    load_raw_stream,
    raw_stream_sha256,
)
from neptunesdr_firmware.runtime_rootfs import QEMU_IQ_RUNTIME_INIT  # noqa: E402


GUEST_SOURCE = ROOT / "firmware" / "neptune_iq_streamer.c"

# Published Neptune Edge v1 golden anchors (firmware commit fbfc901,
# protocol/golden/neptune_edge_v1_vectors.json).  These literals are the
# cross-repo byte anchors; the spec must carry them verbatim.
GOLDEN_S16_HEX = "00f8ff07ffff00000100ffff000400fc"
GOLDEN_S12P_HEX = "00f87fff0f0001f0ff0004c0"
GOLDEN_DMA_OVERRUN_HEX = (
    "4e45445001180a00a1000000040302010a0000000000000078563512"
    "000000000000000003000100000000000800000003000000010000000c"
    "000000102a5955040008000000000003000200ffffffffdc4635120000"
    "00007856351200000000"
)
CRC32C_KAT_HEX = "e3069283"


class RawStreamSpecTests(unittest.TestCase):
    def test_raw_stream_spec_schema_and_constants(self):
        spec = load_raw_stream()
        self.assertEqual(spec["schema"], "neptunesdr.p210-raw-stream-interface/v1")
        self.assertEqual(spec["profile"], "qemu-development")
        self.assertIs(spec["flashable"], False)
        self.assertEqual(spec["protocol"]["magic"], "NEDP")
        self.assertEqual(spec["packet_types"]["raw_iq"]["code"], 1)
        self.assertEqual(spec["sample_formats"]["S16"]["stride_bytes"], 4)
        self.assertEqual(spec["sample_formats"]["S12P"]["stride_bytes"], 3)
        self.assertEqual(spec["udp"]["port"], 55000)
        self.assertEqual(spec["stream"]["stream_id"], 1)
        # 160 keeps a worst-case datagram (base header + RF_STATE +
        # DISCONTINUITY + PAYLOAD_CRC + payload) inside a 1500-byte MTU:
        # slirp (and stock GbE) drop IP-fragmented UDP.
        self.assertEqual(spec["stream"]["default_samples_per_datagram"], 160)
        self.assertIsInstance(raw_stream_sha256(), str)

    def test_s16_and_s12p_golden_vectors_match_published_wire_bytes(self):
        vectors = load_raw_stream()["golden_payload_vectors"]
        self.assertEqual(vectors["iq_payload_s16"]["wire_hex"], GOLDEN_S16_HEX)
        self.assertEqual(vectors["iq_payload_s12p"]["wire_hex"], GOLDEN_S12P_HEX)
        self.assertEqual(
            vectors["dma_overrun_discontinuity"]["wire_hex"], GOLDEN_DMA_OVERRUN_HEX
        )
        for name, expected in (
            ("iq_payload_s16", GOLDEN_S16_HEX),
            ("iq_payload_s12p", GOLDEN_S12P_HEX),
            ("dma_overrun_discontinuity", GOLDEN_DMA_OVERRUN_HEX),
        ):
            wire = bytes.fromhex(expected)
            self.assertEqual(
                hashlib.sha256(wire).hexdigest(),
                vectors[name]["sha256"],
                name,
            )

    def test_guest_iq_constants_refine_the_raw_stream_spec(self):
        spec = load_raw_stream()
        protocol = spec["protocol"]
        formats = spec["sample_formats"]
        extensions = spec["extensions"]
        flags = spec["flags"]
        udp = spec["udp"]
        stream = spec["stream"]
        source = GUEST_SOURCE.read_text(encoding="utf-8")

        def body(name):
            match = re.search(
                r"^#define\s+%s\s+([^\n]+)" % re.escape(name), source, re.MULTILINE
            )
            self.assertIsNotNone(match, name)
            return match.group(1).strip()

        def integer(name):
            raw = body(name)
            for pattern in (
                r"UINT32_C\((0x[0-9a-fA-F]+|\d+)\)",
                r"UINT64_C\((0x[0-9a-fA-F]+|\d+)\)",
                r"(0x[0-9a-fA-F]+|\d+)U?",
            ):
                match = re.fullmatch(pattern, raw)
                if match:
                    return int(match.group(1), 0)
            character = re.fullmatch(r"'(.)'", raw)
            self.assertIsNotNone(character, "%s=%s" % (name, raw))
            return ord(character.group(1))

        direct = {
            "NEDP_MAGIC_0": ord(spec["protocol"]["magic"][0]),
            "NEDP_MAGIC_1": ord(spec["protocol"]["magic"][1]),
            "NEDP_MAGIC_2": ord(spec["protocol"]["magic"][2]),
            "NEDP_MAGIC_3": ord(spec["protocol"]["magic"][3]),
            "NEDP_PROTOCOL_VERSION": protocol["protocol_version"],
            "NEDP_HEADER_BYTES": protocol["header_bytes"],
            "NEDP_HEADER_CRC_OFFSET": protocol["header_crc_offset"],
            "NEDP_PACKET_RAW_IQ": spec["packet_types"]["raw_iq"]["code"],
            "NEDP_FORMAT_S16": formats["S16"]["code"],
            "NEDP_FORMAT_S12P": formats["S12P"]["code"],
            "NEDP_FLAG_DISCONTINUITY": flags["DISCONTINUITY"],
            "NEDP_FLAG_OVERFLOW": flags["OVERFLOW"],
            "NEDP_FLAG_PAYLOAD_CRC": flags["PAYLOAD_CRC_PRESENT"],
            "NEDP_EXT_RF_STATE": extensions["RF_STATE"]["code"],
            "NEDP_EXT_DISCONTINUITY": extensions["DISCONTINUITY"]["code"],
            "NEDP_EXT_PAYLOAD_CRC": extensions["PAYLOAD_CRC"]["code"],
            "NEDP_RF_STATE_BYTES": extensions["RF_STATE"]["bytes"],
            "NEDP_DISCONTINUITY_BYTES": extensions["DISCONTINUITY"]["bytes"],
            "NEDP_PAYLOAD_CRC_BYTES": extensions["PAYLOAD_CRC"]["bytes"],
            "NEDP_DISC_REASON_FIFO_OVERFLOW": extensions["DISCONTINUITY"][
                "guest_reason"
            ]["code"],
            "IQ_UDP_PORT": udp["port"],
            "IQ_SAMPLES_DEFAULT": stream["default_samples_per_datagram"],
            "IQ_STREAM_ID": stream["stream_id"],
            "IQ_SAMPLE_RATE_HZ": stream["sample_rate_hz"],
            "IQ_RF_BANDWIDTH_HZ": stream["rf_bandwidth_hz"],
            "IQ_MAX_DATAGRAM_BYTES": udp["max_datagram_bytes"],
            "S16_BYTES_PER_COMPLEX": formats["S16"]["stride_bytes"],
            "S12P_BYTES_PER_COMPLEX": formats["S12P"]["stride_bytes"],
        }
        for name, value in direct.items():
            self.assertEqual(integer(name), value, name)
        self.assertEqual(body("IQ_DEST_DEFAULT"), '"%s"' % udp["default_destination"])

        all_contract_macros = {
            match.group(1)
            for match in re.finditer(
                r"^#define\s+((?:NEDP_|IQ_|S16_|S12P_)[A-Z0-9_]*)\s+",
                source,
                re.MULTILINE,
            )
        }
        covered = set(direct) | {"IQ_DEST_DEFAULT"}
        self.assertEqual(all_contract_macros, covered)

    def test_guest_packer_selftest_binary_matches_golden_wire_bytes(self):
        cc = shutil.which("cc") or shutil.which("gcc") or shutil.which("clang")
        if cc is None:
            self.skipTest("no host C compiler available")
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "iq_selftest"
            subprocess.run(
                [
                    cc,
                    "-std=c11",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-DNEPTUNE_IQ_SELFTEST",
                    str(GUEST_SOURCE),
                    "-o",
                    str(binary),
                ],
                check=True,
                capture_output=True,
            )
            result = subprocess.run(
                [str(binary)], check=True, capture_output=True, text=True
            )
        lines = dict(
            line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
        )
        self.assertEqual(lines["crc32c"], CRC32C_KAT_HEX)
        self.assertEqual(lines["s16"], GOLDEN_S16_HEX)
        self.assertEqual(lines["s12p"], GOLDEN_S12P_HEX)
        self.assertEqual(lines["dma_overrun_discontinuity"], GOLDEN_DMA_OVERRUN_HEX)

    def test_build_qemu_iq_runtime_init_markers(self):
        text = QEMU_IQ_RUNTIME_INIT.decode("utf-8")
        self.assertTrue(text.startswith("#!/bin/sh\n"))
        for marker in (
            "/bin/mount -t devtmpfs devtmpfs /dev",
            "/bin/mount -t proc proc /proc",
            "/bin/mount -t sysfs sysfs /sys",
            "/sbin/ifconfig eth0 10.0.2.15 netmask 255.255.255.0 up",
            "/sbin/route add default gw 10.0.2.2",
            "/usr/sbin/iiod -D -p 30431 &",
            "if [ -f /etc/neptune-iq.env ]; then",
            # sourced knobs must be exported or the exec drops them
            "set -a",
            ". /etc/neptune-iq.env",
            "NEPTUNE_RUNTIME iq-streamer-exec=55000",
        ):
            self.assertIn(marker, text)
        self.assertTrue(text.rstrip().endswith("exec /usr/bin/neptune-iq-streamer"))


if __name__ == "__main__":
    unittest.main()
