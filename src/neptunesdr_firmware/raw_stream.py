"""Load and validate the P210 raw IQ (Neptune Edge v1 / NEDP) stream spec."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import sysconfig
from typing import Mapping, Optional

from .errors import InterfaceError


RAW_STREAM_NAME = "p210-raw-stream-interface-v1.json"
RAW_STREAM_SCHEMA = "neptunesdr.p210-raw-stream-interface/v1"


def raw_stream_path(explicit: Optional[Path] = None) -> Path:
    if explicit is not None:
        candidate = Path(explicit)
    elif os.environ.get("NEPTUNE_FIRMWARE_RAW_STREAM"):
        candidate = Path(os.environ["NEPTUNE_FIRMWARE_RAW_STREAM"])
    else:
        from .interface import repository_root

        root = repository_root()
        if root is not None:
            candidate = root / "specs" / RAW_STREAM_NAME
        else:
            data_root = Path(sysconfig.get_path("data"))
            candidate = (
                data_root
                / "share"
                / "neptunesdr-firmware"
                / "specs"
                / RAW_STREAM_NAME
            )
    if not candidate.is_file():
        raise InterfaceError("raw-stream interface is missing: %s" % candidate)
    return candidate.resolve()


def raw_stream_sha256(path: Optional[Path] = None) -> str:
    return hashlib.sha256(raw_stream_path(path).read_bytes()).hexdigest()


def _pack_s16(samples) -> bytes:
    out = bytearray()
    for real, imag in samples:
        out += (real & 0xFFFF).to_bytes(2, "little")
        out += (imag & 0xFFFF).to_bytes(2, "little")
    return bytes(out)


def _pack_s12p(samples) -> bytes:
    out = bytearray()
    for real, imag in samples:
        word = (real & 0xFFF) | ((imag & 0xFFF) << 12)
        out += bytes((word & 0xFF, (word >> 8) & 0xFF, (word >> 16) & 0xFF))
    return bytes(out)


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise InterfaceError(message)


def _check_golden_vectors(value: Mapping[str, object]) -> None:
    vectors = value.get("golden_payload_vectors")
    _require(isinstance(vectors, dict), "spec lacks golden_payload_vectors")
    for name, packer, stride in (
        ("iq_payload_s16", _pack_s16, 4),
        ("iq_payload_s12p", _pack_s12p, 3),
    ):
        vector = vectors.get(name)
        _require(isinstance(vector, dict), "missing golden vector %s" % name)
        samples = vector.get("samples")
        _require(
            isinstance(samples, list) and samples,
            "%s lacks samples" % name,
        )
        sample_tuples = [(int(pair[0]), int(pair[1])) for pair in samples]
        repacked = packer(sample_tuples)
        wire = bytes.fromhex(str(vector.get("wire_hex")))
        _require(repacked == wire, "%s wire_hex does not match the packing rule" % name)
        _require(
            int(vector.get("bytes")) == len(wire) == len(sample_tuples) * stride,
            "%s byte count is inconsistent" % name,
        )
        _require(
            hashlib.sha256(wire).hexdigest() == vector.get("sha256"),
            "%s sha256 does not match its wire bytes" % name,
        )
    anchor = vectors.get("dma_overrun_discontinuity")
    _require(isinstance(anchor, dict), "missing the dma_overrun_discontinuity anchor")
    anchor_wire = bytes.fromhex(str(anchor.get("wire_hex")))
    _require(
        int(anchor.get("bytes")) == len(anchor_wire) == 96,
        "dma_overrun_discontinuity must be a 96-byte packet",
    )
    _require(
        hashlib.sha256(anchor_wire).hexdigest() == anchor.get("sha256"),
        "dma_overrun_discontinuity sha256 does not match its wire bytes",
    )
    _require(anchor_wire[:4] == b"NEDP", "anchor packet magic must be NEDP")
    _require(
        anchor_wire[5] == len(anchor_wire) // 4,
        "anchor packet header_words must span the whole packet",
    )


def load_raw_stream(path: Optional[Path] = None) -> Mapping[str, object]:
    source = raw_stream_path(path)
    try:
        value = json.loads(source.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise InterfaceError(
            "cannot read raw-stream interface %s: %s" % (source, exc)
        ) from exc
    _require(isinstance(value, dict), "raw-stream interface must be a JSON object")
    _require(
        value.get("schema") == RAW_STREAM_SCHEMA,
        "unsupported raw-stream schema %r" % value.get("schema"),
    )
    _require(
        value.get("profile") == "qemu-development" and value.get("flashable") is False,
        "raw-stream interface must be the non-flashable qemu-development profile",
    )

    protocol = value.get("protocol")
    _require(isinstance(protocol, dict), "spec lacks protocol")
    _require(protocol.get("magic") == "NEDP", "protocol magic must be NEDP")
    _require(protocol.get("protocol_version") == 1, "protocol version must be 1")
    _require(protocol.get("header_bytes") == 64, "NEDP header is 64 bytes")
    _require(
        protocol.get("header_struct") == "<4sBBBBIIQQIHHIIIIII",
        "unexpected NEDP header struct",
    )
    _require(protocol.get("header_crc_offset") == 60, "header CRC lives at offset 60")
    _require(
        protocol.get("typed_extension_header_struct") == "<HHI",
        "unexpected typed extension header struct",
    )

    packet_types = value.get("packet_types")
    _require(isinstance(packet_types, dict), "spec lacks packet_types")
    raw_iq = packet_types.get("raw_iq")
    _require(isinstance(raw_iq, dict) and raw_iq.get("code") == 1, "RAW_IQ code must be 1")

    formats = value.get("sample_formats")
    _require(isinstance(formats, dict), "spec lacks sample_formats")
    s16 = formats.get("S16")
    s12p = formats.get("S12P")
    _require(
        isinstance(s16, dict) and s16.get("code") == 1 and s16.get("stride_bytes") == 4,
        "S16 must be code 1 with a 4-byte stride",
    )
    _require(
        isinstance(s12p, dict) and s12p.get("code") == 2 and s12p.get("stride_bytes") == 3,
        "S12P must be code 2 with a 3-byte stride",
    )
    _require(
        s12p.get("packing")
        == "word = (i & 0xFFF) | ((q & 0xFFF) << 12); emitted little-endian as "
        "word & 0xFF, (word >> 8) & 0xFF, (word >> 16) & 0xFF",
        "S12P packing formula changed",
    )

    extensions = value.get("extensions")
    _require(isinstance(extensions, dict), "spec lacks extensions")
    rf_state = extensions.get("RF_STATE")
    _require(
        isinstance(rf_state, dict)
        and rf_state.get("code") == 1
        and rf_state.get("bytes") == 48
        and rf_state.get("struct") == "<QIIiiiiBBBBI",
        "RF_STATE must be code 1, 48 bytes, struct <QIIiiiiBBBBI",
    )
    discontinuity = extensions.get("DISCONTINUITY")
    _require(
        isinstance(discontinuity, dict)
        and discontinuity.get("code") == 4
        and discontinuity.get("bytes") == 32
        and discontinuity.get("struct") == "<HHIQQ"
        and discontinuity.get("flag_bit") == 1,
        "DISCONTINUITY must be code 4, 32 bytes, struct <HHIQQ, flag bit 1",
    )
    payload_crc = extensions.get("PAYLOAD_CRC")
    _require(
        isinstance(payload_crc, dict)
        and payload_crc.get("code") == 255
        and payload_crc.get("bytes") == 16
        and payload_crc.get("struct") == "<II"
        and payload_crc.get("flag_bit") == 256,
        "PAYLOAD_CRC must be code 255, 16 bytes, struct <II>, flag bit 256",
    )
    _require(
        discontinuity.get("guest_reason", {}).get("code") == 2,
        "guest discontinuity reason FIFO_OVERFLOW must be code 2",
    )

    udp = value.get("udp")
    _require(isinstance(udp, dict), "spec lacks udp")
    _require(udp.get("port") == 55000, "raw stream UDP port must be 55000")
    _require(
        udp.get("default_destination") == "10.0.2.2:55000",
        "default destination must be the slirp gateway on port 55000",
    )
    _require(udp.get("max_datagram_bytes") == 65507, "max datagram must be 65507 bytes")

    stream = value.get("stream")
    _require(isinstance(stream, dict), "spec lacks stream")
    _require(stream.get("stream_id") == 1, "stream id must be 1")
    _require(stream.get("sequence_start") == 0, "sequence must start at 0")
    _require(
        stream.get("default_samples_per_datagram") == 160,
        "default samples per datagram must be 160 (MTU-safe: slirp drops "
        "IP-fragmented UDP)",
    )

    guest = value.get("guest_program")
    _require(isinstance(guest, dict), "spec lacks guest_program")
    _require(
        guest.get("source") == "firmware/neptune_iq_streamer.c",
        "guest_program.source must name firmware/neptune_iq_streamer.c",
    )
    _require(guest.get("toolchain") == "zig-0.14.1", "guest toolchain must be zig-0.14.1")
    _require(
        guest.get("target") == "arm-linux-musleabihf"
        and guest.get("cpu") == "cortex_a9"
        and guest.get("static") is True,
        "guest must be a static arm-linux-musleabihf cortex_a9 binary",
    )

    banner = value.get("banner")
    _require(
        isinstance(banner, dict) and banner.get("prefix") == "NEPTUNE_IQ",
        "banner prefix must be NEPTUNE_IQ",
    )

    _check_golden_vectors(value)
    return value


__all__ = [
    "RAW_STREAM_NAME",
    "RAW_STREAM_SCHEMA",
    "raw_stream_path",
    "raw_stream_sha256",
    "load_raw_stream",
]
