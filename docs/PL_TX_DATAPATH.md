# Portable PL transmit data path

`neptune_tx_datapath` is the board-independent minimum transmit stream
controller. It proves sample selection, bounded arithmetic, exact scheduled
start, aligned dual-channel flow, burst/continuous accounting, telemetry, and
the final fail-closed safety composition without claiming a routed AD9361 TX
interface.

## Stream and timing contract

The host and generated-waveform inputs are independent ready/valid streams.
One atomic schedule selects exactly one of them. Each 64-bit input word packs
signed 16-bit lanes in ascending order: channel-0 I, channel-0 Q, channel-1 I,
channel-1 Q. A selected beat always carries both channels; the configured
channel mask zeros disabled lanes and keeps the corresponding RF enable low.
The board contact likewise transfers both channels atomically.

A schedule is accepted only when it requests at least one channel, explicitly
enables TX, uses a supported interpolation factor and calibration envelope,
has internally consistent continuous/burst fields, is externally safe, and
names a timestamp strictly later than the current hardware timestamp. The
first board-facing valid is asserted at exactly that timestamp. Authentication
may occur before or after scheduling, but the PL arm latch must already be set
at the boundary. A missing arm, missing prefetched sample, or skipped boundary
aborts the session, disarms TX, marks a discontinuity, and requires an explicit
idle fault clear before another arm.

`m_tx_timestamp` is the logical timestamp of the held beat. It advances only
on a completed transfer, so valid, timestamp, channel mask, and all four sample
lanes remain stable during ordinary backpressure. A real AD9361 bridge cannot
backpressure sample time indefinitely: its board-specific FIFO policy must
convert exhaustion or missed deadlines into the fault contact rather than
silently dropping or repeating data.

## Arithmetic and rate seam

Input lanes first receive a signed power-of-two scale from -15 through +15.
Right shifts use round-to-nearest-even; both directions saturate to signed
16-bit. Each enabled channel may then receive a complex Q1.16 calibration
weight:

```text
Iout = Iin * real - Qin * imag
Qout = Iin * imag + Qin * real
```

The coefficient L1 norm is bounded to 2.0 per channel. Results again use
nearest-even rounding and signed saturation. Scale and calibration saturation
counts describe emitted scalar components, including repeated output samples.

The integer interpolation factor is a deterministic zero-order-hold seam: a
source beat is repeated from one through sixteen output sample transfers. It
is useful for source/rate handshake validation, but it is not the reconstruction
filter required by a physical TX design. A revision-matched board integration
must place the required Xilinx/ADI interpolation filter and clock crossing
after or in place of this seam and must re-run spectral, resource, and timing
validation.

## Safety and fault behavior

Two instances of `neptune_tx_safety_gate`, one per aligned channel, are the
last line of defense. Reset leaves both disarmed. Persistent inhibit, hard
disable, thermal fault, watchdog fault, PLL unlock, internal underflow, and
missed start dominate planned/running state. Hard disable and the other direct
safety inputs remove valid, enable, and nonzero samples without waiting for
`m_tx_ready`; at the next clock they clear the session and latch diagnostics.
An authenticated disarm suppresses the RF-facing contact in the assertion
cycle. The last accepted beat of a finite burst transfers before an automatic
disarm on the same boundary.

Telemetry includes total/session output samples, accepted source samples,
burst remainder, underflows, stalled-output cycles, arithmetic saturations,
sticky faults, discontinuity revision, and the existing safety-gate disarm
revision/reason. Malformed commands never create a session. An underflow never
inserts zeros or resumes later; it terminates the session observably.

The portable Icarus bench adversarially covers reset and inhibit ordering,
authentication timing, malformed and late starts, exact start assertion,
stable backpressure, generated/host selection, dual-channel rotation and
saturation, integer repetition, finite burst auto-disarm, gap-free continuous
flow, underflow shutdown, and immediate hard disable.

The standalone XC7Z020CLG400-1 OOC check is:

```sh
vivado -mode batch -source hdl/scripts/synth_tx_datapath_ooc.tcl \
  -tclargs "$PWD" build/vivado/tx-datapath-ooc
```

It constrains only the synthetic 61.44 MHz clock. Passing it is not evidence
for board pinout, AD9361 interface mode, CDC, RF spectral quality, timed TX
enable sequencing, or routed implementation timing.

Vivado 2023.2 synthesized the standalone default contact for
`xc7z020clg400-1` with estimated WNS +4.060 ns, TNS 0, and no failing endpoints
at 61.44 MHz. The result uses 2,428 LUTs, 1,549 flip-flops, eight DSP blocks,
and no BRAM. It is unplaced OOC evidence only; the final interpolation filter,
clock crossing, AD9361 interface, safety control path, placement and routing
are absent.
