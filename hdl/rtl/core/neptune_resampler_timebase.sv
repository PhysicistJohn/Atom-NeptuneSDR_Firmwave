// SPDX-License-Identifier: MIT
// Exact, handshake-driven source-time state for the 1375/1536 resampler.
//
// The vendor FIR supplies a candidate integer timestamp when a continuity
// epoch begins.  Thereafter this block advances only when an output beat is
// accepted, so a held AXI beat retains one exact (timestamp, phase) pair.
// The canonical source position is timestamp + phase / 1375 input periods.
module neptune_resampler_timebase #(
  parameter int INTERPOLATION = 1375,
  parameter int DECIMATION = 1536
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        flush,
  input  logic        beat_valid,
  input  logic        beat_ready,
  input  logic [63:0] candidate_timestamp,
  input  logic        beat_discontinuity,
  output logic [63:0] source_timestamp,
  output logic [10:0] phase_numerator,
  output logic [31:0] source_fraction_q32,
  output logic        continuity_valid
);
  localparam int TOTAL_WIDTH = $clog2(INTERPOLATION + DECIMATION + 1);
  localparam int PHASE_STEP = DECIMATION - INTERPOLATION;
  localparam logic [63:0] FRACTION_STEP_NUMERATOR =
    PHASE_STEP * 64'h0000_0001_0000_0000;
  localparam logic [31:0] FRACTION_STEP_Q32 =
    FRACTION_STEP_NUMERATOR / INTERPOLATION;
  localparam logic [10:0] FRACTION_STEP_REMAINDER =
    FRACTION_STEP_NUMERATOR % INTERPOLATION;

  logic [63:0] next_timestamp;
  logic [10:0] next_phase;
  logic [31:0] next_fraction_q32;
  logic [10:0] next_fraction_remainder;
  logic        epoch_boundary;
  logic [TOTAL_WIDTH-1:0] advance_total;
  logic [11:0] fraction_remainder_total;
  logic fraction_remainder_carry;

  always_comb begin
    epoch_boundary = !continuity_valid || beat_discontinuity;
    source_timestamp = epoch_boundary ? candidate_timestamp : next_timestamp;
    phase_numerator = epoch_boundary ? 11'd0 : next_phase;
    source_fraction_q32 = epoch_boundary ? 32'd0 : next_fraction_q32;
    advance_total = phase_numerator + DECIMATION;
    fraction_remainder_total =
      (epoch_boundary ? 12'd0 : next_fraction_remainder) +
      FRACTION_STEP_REMAINDER;
    fraction_remainder_carry = fraction_remainder_total >= INTERPOLATION;
  end

  initial begin
    if (INTERPOLATION <= 0 || INTERPOLATION > 2048 ||
        DECIMATION < INTERPOLATION || DECIMATION >= 2 * INTERPOLATION)
      $fatal(1, "resampler timebase parameters are out of range");
  end

  always_ff @(posedge clk) begin
    if (!rst_n || flush) begin
      next_timestamp  <= 64'd0;
      next_phase      <= 11'd0;
      next_fraction_q32 <= 32'd0;
      next_fraction_remainder <= 11'd0;
      continuity_valid <= 1'b0;
    end else if (beat_valid && beat_ready) begin
      if (advance_total >= 2 * INTERPOLATION) begin
        next_timestamp <= source_timestamp + 64'd2;
        next_phase <= advance_total - 2 * INTERPOLATION;
      end else begin
        next_timestamp <= source_timestamp + 64'd1;
        next_phase <= advance_total - INTERPOLATION;
      end
      next_fraction_q32 <= source_fraction_q32 + FRACTION_STEP_Q32 +
                           fraction_remainder_carry;
      next_fraction_remainder <= fraction_remainder_carry ?
        fraction_remainder_total - INTERPOLATION :
        fraction_remainder_total;
      continuity_valid <= 1'b1;
    end
  end
endmodule
