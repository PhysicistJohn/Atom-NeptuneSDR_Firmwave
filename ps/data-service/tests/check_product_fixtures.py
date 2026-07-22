"""Parse every C-derived product fixture with the canonical Python binding."""

from pathlib import Path
import struct
import sys


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "protocol" / "generated"))

import neptune_edge_v1 as edge  # noqa: E402


data = sys.stdin.buffer.read()
offset = 0
packets = []
while offset < len(data):
    assert len(data) - offset >= 4
    (length,) = struct.unpack_from("<I", data, offset)
    offset += 4
    assert length and length <= len(data) - offset
    packets.append(edge.unpack_data_packet(data[offset : offset + length]))
    offset += length

expected = [
    (edge.PacketType.FFT, "FFT_METADATA"),
    (edge.PacketType.STFT, "STFT_METADATA"),
    (edge.PacketType.DETECTOR_EVENT, "DETECTOR_EVENT"),
    (edge.PacketType.TRIGGERED_CAPTURE, "TRIGGER_CAPTURE"),
    (edge.PacketType.DUAL_CHANNEL_PRODUCT, "DUAL_CHANNEL_PRODUCT"),
]
assert len(packets) == len(expected)
for packet, (packet_type, extension_name) in zip(packets, expected):
    assert packet["header"]["packet_type"] == int(packet_type)
    names = {extension["name"] for extension in packet["extensions"]}
    assert {"RF_STATE", "PAYLOAD_CRC", extension_name} <= names
    if packet_type == edge.PacketType.TRIGGERED_CAPTURE:
        assert "RESAMPLER_STATE" not in names
    else:
        assert "RESAMPLER_STATE" in names

trigger_header = packets[3]["header"]
assert trigger_header["flags"] & int(edge.DataFlag.END_OF_BURST)
assert trigger_header["flags"] & int(edge.DataFlag.DISCONTINUITY)
assert trigger_header["header_words"] * 4 == 284
assert trigger_header["calibration_revision"] == 0
trigger = {
    extension["name"]: extension["values"]
    for extension in packets[3]["extensions"]
}["TRIGGER_CAPTURE"]
assert trigger_header["sample_timestamp"] - trigger["first_timestamp"] == 2
assert trigger["trigger_timestamp"] == trigger["first_timestamp"] + 2
assert packets[2]["payload"] == b""
assert packets[4]["header"]["channel_mask"] == 3
print("C product fixtures canonical parse: 5 PASS")
