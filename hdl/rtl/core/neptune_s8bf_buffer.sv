// SPDX-License-Identifier: MIT
// Deterministic ping-pong S8BF normalizer. A complete input block is measured
// before any payload beat is exposed, so the first beat carries final scale,
// RMS, peak, and clipping metadata for exactly the samples in that block.
//
// RMS is the complex-vector RMS sqrt(sum(I^2 + Q^2) / complex_sample_count).
// m_block_rms_q16_16 is floor(RMS * 2^16), matching Neptune Edge v1 unsigned
// Q16.16 ADC-code units. Peak is max(abs(I), abs(Q)); the native 16-bit value
// is retained for diagnostics and m_block_peak_q16_16 is its exact Q16.16 form.
module neptune_s8bf_buffer #(
  parameter int BLOCK_SAMPLES = 256,
  parameter int ADDRESS_BITS = $clog2(BLOCK_SAMPLES)
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               s_valid,
  output logic               s_ready,
  input  logic signed [15:0] s_i,
  input  logic signed [15:0] s_q,
  input  logic               s_block_end,
  input  logic               s_flush_partial,
  input  logic [1:0]         s_normalization_strategy,
  input  logic [2:0]         s_headroom_bits,
  input  logic [15:0]        s_attack_blocks,
  input  logic [15:0]        s_release_blocks,
  input  logic [63:0]        s_source_timestamp,
  input  logic [31:0]        s_source_fraction_q32,
  input  logic [10:0]        s_source_phase_numerator,
  input  logic               s_discontinuity,
  input  logic [31:0]        s_config_revision,
  input  logic [31:0]        s_calibration_revision,
  input  logic [31:0]        s_device_state_revision,
  input  logic [31:0]        s_state_flags,
  output logic               m_valid,
  input  logic               m_ready,
  output logic signed [7:0]  m_i,
  output logic signed [7:0]  m_q,
  output logic               m_block_start,
  output logic               m_block_end,
  output logic signed [5:0]  m_applied_power,
  output logic signed [5:0]  m_reconstruction_exponent,
  output logic [31:0]        m_scale_numerator,
  output logic [31:0]        m_scale_denominator,
  output logic [1:0]         m_normalization_strategy,
  output logic [2:0]         m_headroom_bits,
  output logic [31:0]        m_block_sample_count,
  output logic [15:0]        m_block_peak,
  output logic [31:0]        m_block_peak_q16_16,
  output logic [63:0]        m_block_sum_squares,
  output logic [31:0]        m_block_rms_q16_16,
  output logic [31:0]        m_block_clipping_count,
  output logic [63:0]        m_source_timestamp,
  output logic [31:0]        m_source_fraction_q32,
  output logic [10:0]        m_source_phase_numerator,
  output logic               m_discontinuity,
  output logic [31:0]        m_config_revision,
  output logic [31:0]        m_calibration_revision,
  output logic [31:0]        m_device_state_revision,
  output logic [31:0]        m_state_flags,
  output logic               busy
);
  localparam logic [1:0] STRATEGY_PEAK = 2'd1;
  localparam logic [1:0] STRATEGY_RMS  = 2'd2;
  localparam int POWER_MIN = -15;
  localparam int POWER_MAX = 15;
  localparam int POWER_LEVELS = POWER_MAX - POWER_MIN + 1;

  typedef enum logic [2:0] {
    NORMALIZE_IDLE,
    NORMALIZE_DIVIDE,
    NORMALIZE_SQRT,
    NORMALIZE_POWER,
    NORMALIZE_SMOOTH,
    NORMALIZE_COMMIT
  } normalize_state_t;

  (* ram_style = "block" *) logic [31:0] memory0 [0:BLOCK_SAMPLES-1];
  (* ram_style = "block" *) logic [31:0] memory1 [0:BLOCK_SAMPLES-1];
  logic [1:0] buffer_full;
  logic [1:0] descriptor_ready;
  logic write_bank;
  logic [ADDRESS_BITS-1:0] write_index;
  logic [31:0] write_count;
  logic [15:0] write_peak;
  logic [63:0] write_sum_squares;
  logic [63:0] write_first_timestamp;
  logic [31:0] write_first_fraction_q32;
  logic [10:0] write_first_phase_numerator;
  logic write_discontinuity;
  logic [31:0] write_config_revision;
  logic [31:0] write_calibration_revision;
  logic [31:0] write_device_state_revision;
  logic [31:0] write_state_flags;
  logic [1:0] write_strategy;
  logic [2:0] write_headroom_bits;
  logic [15:0] write_attack_blocks;
  logic [15:0] write_release_blocks;

  logic [31:0] desc_count [0:1];
  logic [15:0] desc_peak [0:1];
  logic [63:0] desc_sum_squares [0:1];
  logic [31:0] desc_rms_q16_16 [0:1];
  logic [31:0] desc_clipping_count [0:1];
  logic signed [5:0] desc_power [0:1];
  logic [1:0] desc_strategy [0:1];
  logic [2:0] desc_headroom_bits [0:1];
  logic [15:0] desc_attack_blocks [0:1];
  logic [15:0] desc_release_blocks [0:1];
  logic [63:0] desc_timestamp [0:1];
  logic [31:0] desc_fraction_q32 [0:1];
  logic [10:0] desc_phase_numerator [0:1];
  logic desc_discontinuity [0:1];
  logic [31:0] desc_config_revision [0:1];
  logic [31:0] desc_calibration_revision [0:1];
  logic [31:0] desc_device_state_revision [0:1];
  logic [31:0] desc_state_flags [0:1];

  // One counter for every supported power records the exact number of scalar
  // I/Q components that would saturate at that power. This makes clipping
  // metadata available before the first payload beat without a second BRAM
  // pass and without reducing sustained block throughput.
  logic [31:0] clip_histogram [0:1][0:POWER_LEVELS-1];

  logic read_active;
  logic read_bank;
  logic [ADDRESS_BITS-1:0] read_index;
  logic read_stage_valid;
  logic read_stage_bank;
  logic [31:0] memory0_read_word;
  logic [31:0] memory1_read_word;
  logic read_stage_block_start;
  logic read_stage_block_end;
  logic signed [5:0] read_stage_power;
  logic [1:0] read_stage_strategy;
  logic [2:0] read_stage_headroom_bits;
  logic [31:0] read_stage_count;
  logic [15:0] read_stage_peak;
  logic [63:0] read_stage_sum_squares;
  logic [31:0] read_stage_rms_q16_16;
  logic [31:0] read_stage_clipping_count;
  logic [63:0] read_stage_timestamp;
  logic [31:0] read_stage_fraction_q32;
  logic [10:0] read_stage_phase_numerator;
  logic read_stage_discontinuity;
  logic [31:0] read_stage_config_revision;
  logic [31:0] read_stage_calibration_revision;
  logic [31:0] read_stage_device_state_revision;
  logic [31:0] read_stage_state_flags;
  logic quant_stage_valid;
  logic [31:0] quant_stage_word;
  logic signed [5:0] quant_stage_power;
  logic quant_stage_block_start;
  logic quant_stage_block_end;
  logic [1:0] quant_stage_strategy;
  logic [2:0] quant_stage_headroom_bits;
  logic [31:0] quant_stage_count;
  logic [15:0] quant_stage_peak;
  logic [63:0] quant_stage_sum_squares;
  logic [31:0] quant_stage_rms_q16_16;
  logic [31:0] quant_stage_clipping_count;
  logic [63:0] quant_stage_timestamp;
  logic [31:0] quant_stage_fraction_q32;
  logic [10:0] quant_stage_phase_numerator;
  logic quant_stage_discontinuity;
  logic [31:0] quant_stage_config_revision;
  logic [31:0] quant_stage_calibration_revision;
  logic [31:0] quant_stage_device_state_revision;
  logic [31:0] quant_stage_state_flags;
  logic output_slot_ready;
  logic quant_stage_ready;
  logic read_stage_ready;
  logic [15:0] abs_i;
  logic [15:0] abs_q;
  logic [15:0] next_peak;
  logic [31:0] square_i;
  logic [31:0] square_q;
  logic [63:0] next_sum_squares;
  logic close_block;
  logic block_state_change;
  logic flush_partial;
  logic [1:0] effective_strategy;
  logic [2:0] effective_headroom_bits;

  normalize_state_t normalize_state;
  logic normalize_bank;
  logic [95:0] division_numerator;
  logic [32:0] division_remainder;
  logic [63:0] division_quotient;
  logic [6:0] division_step;
  logic [32:0] division_shifted_remainder;
  logic [32:0] division_remainder_next;
  logic [63:0] division_quotient_next;
  integer division_bit_index;

  logic [63:0] sqrt_radicand;
  logic [34:0] sqrt_remainder;
  logic [31:0] sqrt_root;
  logic [5:0] sqrt_step;
  logic [34:0] sqrt_shifted_remainder;
  logic [34:0] sqrt_trial;
  logic [34:0] sqrt_remainder_next;
  logic [31:0] sqrt_root_next;
  logic [63:0] sqrt_radicand_next;

  logic smooth_valid;
  logic signed [5:0] smooth_power;
  logic [15:0] smooth_attack_count;
  logic [15:0] smooth_release_count;
  logic [31:0] smooth_config_revision;
  logic [1:0] smooth_strategy;
  logic [2:0] smooth_headroom_bits;
  logic [15:0] smooth_attack_blocks;
  logic [15:0] smooth_release_blocks;
  logic [31:0] normalization_metric_q16_16;
  logic signed [5:0] candidate_power;
  logic signed [5:0] power_probe;
  logic power_probe_fits;
  logic [63:0] power_metric_wide;
  logic [63:0] power_target_q16_16;
  logic signed [5:0] selected_power;
  logic signed [5:0] selected_power_register;
  logic [15:0] next_smooth_attack_count;
  logic [15:0] next_smooth_release_count;

  integer reset_power_index;
  integer clipping_power_index;

  function automatic logic [1:0] sanitize_strategy(input logic [1:0] strategy);
    begin
      sanitize_strategy = strategy == STRATEGY_RMS ? STRATEGY_RMS :
                                                     STRATEGY_PEAK;
    end
  endfunction

  function automatic logic [2:0] sanitize_headroom(input logic [2:0] headroom);
    begin
      sanitize_headroom = headroom > 3'd6 ? 3'd6 : headroom;
    end
  endfunction

  function automatic logic signed [7:0] apply_power(
    input logic signed [15:0] value,
    input logic signed [5:0] power
  );
    integer wide;
    integer magnitude;
    integer shift;
    integer quotient;
    integer remainder;
    integer half;
    begin
      if (power >= 0)
        wide = value * (1 << power);
      else begin
        shift = -power;
        magnitude = value < 0 ? -value : value;
        quotient = magnitude >> shift;
        remainder = magnitude & ((1 << shift) - 1);
        half = 1 << (shift - 1);
        wide = quotient + (remainder > half ||
                           (remainder == half && (quotient & 1)));
        if (value < 0)
          wide = -wide;
      end
      if (wide > 127)
        apply_power = 8'sh7f;
      else if (wide < -128)
        apply_power = 8'sh80;
      else
        apply_power = wide[7:0];
    end
  endfunction

  function automatic logic component_clips(
    input logic signed [15:0] value,
    input integer power
  );
    integer wide;
    integer magnitude;
    integer shift;
    integer quotient;
    integer remainder;
    integer half;
    begin
      if (power >= 0)
        wide = value * (1 << power);
      else begin
        shift = -power;
        magnitude = value < 0 ? -value : value;
        quotient = magnitude >> shift;
        remainder = magnitude & ((1 << shift) - 1);
        half = 1 << (shift - 1);
        wide = quotient + (remainder > half ||
                           (remainder == half && (quotient & 1)));
        if (value < 0)
          wide = -wide;
      end
      component_clips = wide > 127 || wide < -128;
    end
  endfunction

  function automatic logic [1:0] sample_clipping_components(
    input logic signed [15:0] value_i,
    input logic signed [15:0] value_q,
    input integer power
  );
    begin
      sample_clipping_components =
        {1'b0, component_clips(value_i, power)} +
        {1'b0, component_clips(value_q, power)};
    end
  endfunction

  function automatic logic [31:0] scale_numerator(
    input logic signed [5:0] power
  );
    begin
      if (power >= 0)
        scale_numerator = 32'd1 << power;
      else
        scale_numerator = 32'd1;
    end
  endfunction

  function automatic logic [31:0] scale_denominator(
    input logic signed [5:0] power
  );
    begin
      if (power < 0)
        scale_denominator = 32'd1 << (-power);
      else
        scale_denominator = 32'd1;
    end
  endfunction

  always_comb begin
    effective_strategy = sanitize_strategy(s_normalization_strategy);
    effective_headroom_bits = sanitize_headroom(s_headroom_bits);
    abs_i = s_i == -16'sd32768 ? 16'h8000 :
            (s_i < 0 ? $unsigned(-s_i) : $unsigned(s_i));
    abs_q = s_q == -16'sd32768 ? 16'h8000 :
            (s_q < 0 ? $unsigned(-s_q) : $unsigned(s_q));
    next_peak = write_peak;
    if (abs_i > next_peak)
      next_peak = abs_i;
    if (abs_q > next_peak)
      next_peak = abs_q;
    square_i = $signed(s_i) * $signed(s_i);
    square_q = $signed(s_q) * $signed(s_q);
    next_sum_squares = write_sum_squares + square_i + square_q;
    close_block = s_block_end || write_count == BLOCK_SAMPLES - 1;
  end

  // Configuration is part of the signal. Split before (and do not consume)
  // the first sample carrying a new revision or normalization policy.
  assign block_state_change = s_valid && write_count != 0 &&
                              (s_config_revision != write_config_revision ||
                               s_calibration_revision != write_calibration_revision ||
                               s_device_state_revision !=
                                 write_device_state_revision ||
                               effective_strategy != write_strategy ||
                               effective_headroom_bits != write_headroom_bits ||
                               s_attack_blocks != write_attack_blocks ||
                               s_release_blocks != write_release_blocks);
  assign flush_partial = s_flush_partial && write_count != 0 &&
                         !buffer_full[write_bank];
  assign s_ready = !buffer_full[write_bank] && !block_state_change &&
                   !flush_partial;

  assign output_slot_ready = !m_valid || m_ready;
  assign quant_stage_ready = !quant_stage_valid || output_slot_ready;
  assign read_stage_ready = !read_stage_valid || quant_stage_ready;
  assign busy = write_count != 0 || buffer_full != 0 ||
                normalize_state != NORMALIZE_IDLE || read_active ||
                read_stage_valid || quant_stage_valid || m_valid;
  assign m_reconstruction_exponent = -m_applied_power;
  assign m_scale_numerator = scale_numerator(m_applied_power);
  assign m_scale_denominator = scale_denominator(m_applied_power);
  assign m_block_peak_q16_16 = {m_block_peak, 16'd0};

  // Unsigned restoring divide computes floor((sum_squares << 32) / count)
  // in 96 cycles. The quotient is at most 2^63 for one signed-16-bit complex
  // sample, so the retained 64 quotient bits are sufficient.
  always_comb begin
    division_bit_index = 95 - division_step;
    division_shifted_remainder =
      (division_remainder << 1) | division_numerator[division_bit_index];
    division_remainder_next = division_shifted_remainder;
    division_quotient_next = division_quotient;
    if (division_shifted_remainder >= {1'b0, desc_count[normalize_bank]}) begin
      division_remainder_next = division_shifted_remainder -
                                {1'b0, desc_count[normalize_bank]};
      if (division_bit_index < 64)
        division_quotient_next[division_bit_index] = 1'b1;
    end
  end

  // Two radicand bits per cycle produce floor(sqrt(quotient)) in 32 cycles.
  always_comb begin
    sqrt_shifted_remainder = (sqrt_remainder << 2) | sqrt_radicand[63:62];
    sqrt_trial = ({3'd0, sqrt_root} << 2) | 35'd1;
    sqrt_root_next = {sqrt_root[30:0], 1'b0};
    sqrt_remainder_next = sqrt_shifted_remainder;
    if (sqrt_shifted_remainder >= sqrt_trial) begin
      sqrt_remainder_next = sqrt_shifted_remainder - sqrt_trial;
      sqrt_root_next[0] = 1'b1;
    end
    sqrt_radicand_next = {sqrt_radicand[61:0], 2'b00};
  end

  // Probe one possible power per cycle. This replaces a 31-way combinational
  // priority path with a short registered search; zero is handled explicitly
  // and all nonzero metrics search monotonically from -15 through +15.
  always_comb begin
    power_metric_wide = {32'd0, normalization_metric_q16_16};
    power_target_q16_16 = 127 >> desc_headroom_bits[normalize_bank];
    power_target_q16_16 = power_target_q16_16 << 16;
    if (power_probe < 0)
      power_probe_fits = power_metric_wide <=
                         (power_target_q16_16 << (-power_probe));
    else
      power_probe_fits = (power_metric_wide << power_probe) <=
                         power_target_q16_16;
  end

  always_comb begin
    selected_power = smooth_power;
    next_smooth_attack_count = smooth_attack_count;
    next_smooth_release_count = smooth_release_count;
    if (!smooth_valid ||
        desc_config_revision[normalize_bank] != smooth_config_revision ||
        desc_strategy[normalize_bank] != smooth_strategy ||
        desc_headroom_bits[normalize_bank] != smooth_headroom_bits ||
        desc_attack_blocks[normalize_bank] != smooth_attack_blocks ||
        desc_release_blocks[normalize_bank] != smooth_release_blocks) begin
      selected_power = candidate_power;
      next_smooth_attack_count = 16'd0;
      next_smooth_release_count = 16'd0;
    end else if (candidate_power < smooth_power) begin
      next_smooth_release_count = 16'd0;
      if (desc_attack_blocks[normalize_bank] == 0) begin
        selected_power = candidate_power;
        next_smooth_attack_count = 16'd0;
      end else if (smooth_attack_count + 16'd1 >=
                   desc_attack_blocks[normalize_bank]) begin
        selected_power = smooth_power - 6'sd1;
        next_smooth_attack_count = 16'd0;
      end else begin
        next_smooth_attack_count = smooth_attack_count + 16'd1;
      end
    end else if (candidate_power > smooth_power) begin
      next_smooth_attack_count = 16'd0;
      if (desc_release_blocks[normalize_bank] == 0) begin
        selected_power = candidate_power;
        next_smooth_release_count = 16'd0;
      end else if (smooth_release_count + 16'd1 >=
                   desc_release_blocks[normalize_bank]) begin
        selected_power = smooth_power + 6'sd1;
        next_smooth_release_count = 16'd0;
      end else begin
        next_smooth_release_count = smooth_release_count + 16'd1;
      end
    end else begin
      next_smooth_attack_count = 16'd0;
      next_smooth_release_count = 16'd0;
    end
  end

  initial begin
    if (BLOCK_SAMPLES < 2)
      $fatal(1, "BLOCK_SAMPLES must be at least two");
    if (BLOCK_SAMPLES > 32'h7fff_ffff)
      $fatal(1, "BLOCK_SAMPLES exceeds the signed counter safety limit");
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      buffer_full                   <= 2'b00;
      descriptor_ready             <= 2'b00;
      write_bank                    <= 1'b0;
      write_index                   <= '0;
      write_count                   <= 32'd0;
      write_peak                    <= 16'd0;
      write_sum_squares             <= 64'd0;
      write_first_timestamp         <= 64'd0;
      write_first_fraction_q32      <= 32'd0;
      write_first_phase_numerator   <= 11'd0;
      write_discontinuity           <= 1'b0;
      write_config_revision         <= 32'd0;
      write_calibration_revision    <= 32'd0;
      write_device_state_revision   <= 32'd0;
      write_state_flags             <= 32'd0;
      write_strategy                <= STRATEGY_PEAK;
      write_headroom_bits           <= 3'd1;
      write_attack_blocks           <= 16'd0;
      write_release_blocks          <= 16'd0;
      read_active                   <= 1'b0;
      read_bank                     <= 1'b0;
      read_index                    <= '0;
      read_stage_valid              <= 1'b0;
      read_stage_bank               <= 1'b0;
      memory0_read_word             <= 32'd0;
      memory1_read_word             <= 32'd0;
      read_stage_block_start        <= 1'b0;
      read_stage_block_end          <= 1'b0;
      read_stage_power              <= 6'sd0;
      read_stage_strategy           <= STRATEGY_PEAK;
      read_stage_headroom_bits      <= 3'd1;
      read_stage_count              <= 32'd0;
      read_stage_peak               <= 16'd0;
      read_stage_sum_squares        <= 64'd0;
      read_stage_rms_q16_16         <= 32'd0;
      read_stage_clipping_count     <= 32'd0;
      read_stage_timestamp          <= 64'd0;
      read_stage_fraction_q32       <= 32'd0;
      read_stage_phase_numerator    <= 11'd0;
      read_stage_discontinuity      <= 1'b0;
      read_stage_config_revision    <= 32'd0;
      read_stage_calibration_revision <= 32'd0;
      read_stage_device_state_revision <= 32'd0;
      read_stage_state_flags          <= 32'd0;
      quant_stage_valid             <= 1'b0;
      quant_stage_word              <= 32'd0;
      quant_stage_power             <= 6'sd0;
      quant_stage_block_start       <= 1'b0;
      quant_stage_block_end         <= 1'b0;
      quant_stage_strategy          <= STRATEGY_PEAK;
      quant_stage_headroom_bits     <= 3'd1;
      quant_stage_count             <= 32'd0;
      quant_stage_peak              <= 16'd0;
      quant_stage_sum_squares       <= 64'd0;
      quant_stage_rms_q16_16        <= 32'd0;
      quant_stage_clipping_count    <= 32'd0;
      quant_stage_timestamp         <= 64'd0;
      quant_stage_fraction_q32      <= 32'd0;
      quant_stage_phase_numerator   <= 11'd0;
      quant_stage_discontinuity     <= 1'b0;
      quant_stage_config_revision   <= 32'd0;
      quant_stage_calibration_revision <= 32'd0;
      quant_stage_device_state_revision <= 32'd0;
      quant_stage_state_flags          <= 32'd0;
      m_valid                       <= 1'b0;
      m_i                           <= 8'sd0;
      m_q                           <= 8'sd0;
      m_block_start                 <= 1'b0;
      m_block_end                   <= 1'b0;
      m_applied_power               <= 6'sd0;
      m_normalization_strategy      <= STRATEGY_PEAK;
      m_headroom_bits               <= 3'd1;
      m_block_sample_count          <= 32'd0;
      m_block_peak                  <= 16'd0;
      m_block_sum_squares           <= 64'd0;
      m_block_rms_q16_16            <= 32'd0;
      m_block_clipping_count        <= 32'd0;
      m_source_timestamp            <= 64'd0;
      m_source_fraction_q32         <= 32'd0;
      m_source_phase_numerator      <= 11'd0;
      m_discontinuity               <= 1'b0;
      m_config_revision             <= 32'd0;
      m_calibration_revision        <= 32'd0;
      m_device_state_revision       <= 32'd0;
      m_state_flags                 <= 32'd0;
      normalize_state               <= NORMALIZE_IDLE;
      normalize_bank                <= 1'b0;
      division_numerator            <= 96'd0;
      division_remainder            <= 33'd0;
      division_quotient             <= 64'd0;
      division_step                 <= 7'd0;
      sqrt_radicand                 <= 64'd0;
      sqrt_remainder                <= 35'd0;
      sqrt_root                     <= 32'd0;
      sqrt_step                     <= 6'd0;
      normalization_metric_q16_16   <= 32'd0;
      candidate_power               <= 6'sd0;
      power_probe                   <= POWER_MIN;
      selected_power_register       <= 6'sd0;
      smooth_valid                  <= 1'b0;
      smooth_power                  <= 6'sd0;
      smooth_attack_count           <= 16'd0;
      smooth_release_count          <= 16'd0;
      smooth_config_revision        <= 32'd0;
      smooth_strategy               <= STRATEGY_PEAK;
      smooth_headroom_bits          <= 3'd1;
      smooth_attack_blocks          <= 16'd0;
      smooth_release_blocks         <= 16'd0;
      for (reset_power_index = 0; reset_power_index < POWER_LEVELS;
           reset_power_index = reset_power_index + 1) begin
        clip_histogram[0][reset_power_index] <= 32'd0;
        clip_histogram[1][reset_power_index] <= 32'd0;
      end
      desc_count[0]                 <= 32'd0;
      desc_count[1]                 <= 32'd0;
      desc_peak[0]                  <= 16'd0;
      desc_peak[1]                  <= 16'd0;
      desc_sum_squares[0]           <= 64'd0;
      desc_sum_squares[1]           <= 64'd0;
      desc_rms_q16_16[0]            <= 32'd0;
      desc_rms_q16_16[1]            <= 32'd0;
      desc_clipping_count[0]        <= 32'd0;
      desc_clipping_count[1]        <= 32'd0;
      desc_power[0]                 <= 6'sd0;
      desc_power[1]                 <= 6'sd0;
      desc_strategy[0]              <= STRATEGY_PEAK;
      desc_strategy[1]              <= STRATEGY_PEAK;
      desc_headroom_bits[0]         <= 3'd1;
      desc_headroom_bits[1]         <= 3'd1;
      desc_attack_blocks[0]         <= 16'd0;
      desc_attack_blocks[1]         <= 16'd0;
      desc_release_blocks[0]        <= 16'd0;
      desc_release_blocks[1]        <= 16'd0;
      desc_timestamp[0]             <= 64'd0;
      desc_timestamp[1]             <= 64'd0;
      desc_fraction_q32[0]          <= 32'd0;
      desc_fraction_q32[1]          <= 32'd0;
      desc_phase_numerator[0]       <= 11'd0;
      desc_phase_numerator[1]       <= 11'd0;
      desc_discontinuity[0]         <= 1'b0;
      desc_discontinuity[1]         <= 1'b0;
      desc_config_revision[0]       <= 32'd0;
      desc_config_revision[1]       <= 32'd0;
      desc_calibration_revision[0]  <= 32'd0;
      desc_calibration_revision[1]  <= 32'd0;
      desc_device_state_revision[0] <= 32'd0;
      desc_device_state_revision[1] <= 32'd0;
      desc_state_flags[0]           <= 32'd0;
      desc_state_flags[1]           <= 32'd0;
    end else begin
      if (flush_partial || block_state_change) begin
        buffer_full[write_bank]               <= 1'b1;
        descriptor_ready[write_bank]          <= 1'b0;
        desc_count[write_bank]                <= write_count;
        desc_peak[write_bank]                 <= write_peak;
        desc_sum_squares[write_bank]          <= write_sum_squares;
        desc_strategy[write_bank]             <= write_strategy;
        desc_headroom_bits[write_bank]        <= write_headroom_bits;
        desc_attack_blocks[write_bank]        <= write_attack_blocks;
        desc_release_blocks[write_bank]       <= write_release_blocks;
        desc_timestamp[write_bank]            <= write_first_timestamp;
        desc_fraction_q32[write_bank]         <= write_first_fraction_q32;
        desc_phase_numerator[write_bank]      <=
          write_first_phase_numerator;
        desc_discontinuity[write_bank]        <= write_discontinuity;
        desc_config_revision[write_bank]      <= write_config_revision;
        desc_calibration_revision[write_bank] <= write_calibration_revision;
        desc_device_state_revision[write_bank] <=
          write_device_state_revision;
        desc_state_flags[write_bank]          <= write_state_flags;
        write_bank                            <= !write_bank;
        write_index                           <= '0;
        write_count                           <= 32'd0;
        write_peak                            <= 16'd0;
        write_sum_squares                     <= 64'd0;
        write_discontinuity                   <= 1'b0;
        write_state_flags                     <= 32'd0;
      end else if (s_valid && s_ready) begin
        if (write_bank)
          memory1[write_index] <= {s_q, s_i};
        else
          memory0[write_index] <= {s_q, s_i};
        if (write_count == 0) begin
          write_first_timestamp      <= s_source_timestamp;
          write_first_fraction_q32   <= s_source_fraction_q32;
          write_first_phase_numerator <= s_source_phase_numerator;
          write_config_revision      <= s_config_revision;
          write_calibration_revision <= s_calibration_revision;
          write_device_state_revision <= s_device_state_revision;
          write_state_flags          <= s_state_flags;
          write_strategy             <= effective_strategy;
          write_headroom_bits        <= effective_headroom_bits;
          write_attack_blocks        <= s_attack_blocks;
          write_release_blocks       <= s_release_blocks;
        end
        for (clipping_power_index = 0;
             clipping_power_index < POWER_LEVELS;
             clipping_power_index = clipping_power_index + 1) begin
          if (write_count == 0)
            clip_histogram[write_bank][clipping_power_index] <=
              sample_clipping_components(
                s_i, s_q, clipping_power_index + POWER_MIN);
          else
            clip_histogram[write_bank][clipping_power_index] <=
              clip_histogram[write_bank][clipping_power_index] +
              sample_clipping_components(
                s_i, s_q, clipping_power_index + POWER_MIN);
        end
        write_count         <= write_count + 32'd1;
        write_index         <= write_index + 1'b1;
        write_peak          <= next_peak;
        write_sum_squares   <= next_sum_squares;
        write_discontinuity <= write_discontinuity | s_discontinuity;
        write_state_flags   <= write_count == 0 ? s_state_flags :
                                                   write_state_flags |
                                                     s_state_flags;
        if (close_block) begin
          buffer_full[write_bank]               <= 1'b1;
          descriptor_ready[write_bank]          <= 1'b0;
          desc_count[write_bank]                <= write_count + 32'd1;
          desc_peak[write_bank]                 <= next_peak;
          desc_sum_squares[write_bank]          <= next_sum_squares;
          desc_strategy[write_bank]             <= write_count == 0 ?
                                                   effective_strategy : write_strategy;
          desc_headroom_bits[write_bank]        <= write_count == 0 ?
                                                   effective_headroom_bits : write_headroom_bits;
          desc_attack_blocks[write_bank]        <= write_count == 0 ?
                                                   s_attack_blocks : write_attack_blocks;
          desc_release_blocks[write_bank]       <= write_count == 0 ?
                                                   s_release_blocks : write_release_blocks;
          desc_timestamp[write_bank]            <= write_count == 0 ?
                                                   s_source_timestamp : write_first_timestamp;
          desc_fraction_q32[write_bank]         <= write_count == 0 ?
                                                   s_source_fraction_q32 : write_first_fraction_q32;
          desc_phase_numerator[write_bank]      <= write_count == 0 ?
                                                   s_source_phase_numerator : write_first_phase_numerator;
          desc_discontinuity[write_bank]        <= write_discontinuity |
                                                   s_discontinuity;
          desc_config_revision[write_bank]      <= write_count == 0 ?
                                                   s_config_revision : write_config_revision;
          desc_calibration_revision[write_bank] <= write_count == 0 ?
                                                   s_calibration_revision : write_calibration_revision;
          desc_device_state_revision[write_bank] <= write_count == 0 ?
                                                   s_device_state_revision :
                                                   write_device_state_revision;
          desc_state_flags[write_bank]          <= write_count == 0 ?
                                                   s_state_flags :
                                                   write_state_flags |
                                                     s_state_flags;
          write_bank                            <= !write_bank;
          write_index                           <= '0;
          write_count                           <= 32'd0;
          write_peak                            <= 16'd0;
          write_sum_squares                     <= 64'd0;
          write_discontinuity                   <= 1'b0;
          write_state_flags                     <= 32'd0;
        end
      end

      case (normalize_state)
        NORMALIZE_IDLE: begin
          if (buffer_full[0] && !descriptor_ready[0]) begin
            normalize_bank     <= 1'b0;
            division_numerator <= {desc_sum_squares[0], 32'd0};
            division_remainder <= 33'd0;
            division_quotient  <= 64'd0;
            division_step      <= 7'd0;
            normalize_state    <= NORMALIZE_DIVIDE;
          end else if (buffer_full[1] && !descriptor_ready[1]) begin
            normalize_bank     <= 1'b1;
            division_numerator <= {desc_sum_squares[1], 32'd0};
            division_remainder <= 33'd0;
            division_quotient  <= 64'd0;
            division_step      <= 7'd0;
            normalize_state    <= NORMALIZE_DIVIDE;
          end
        end
        NORMALIZE_DIVIDE: begin
          division_remainder <= division_remainder_next;
          division_quotient  <= division_quotient_next;
          if (division_step == 7'd95) begin
            sqrt_radicand  <= division_quotient_next;
            sqrt_remainder <= 35'd0;
            sqrt_root      <= 32'd0;
            sqrt_step      <= 6'd0;
            normalize_state <= NORMALIZE_SQRT;
          end else begin
            division_step <= division_step + 7'd1;
          end
        end
        NORMALIZE_SQRT: begin
          sqrt_radicand  <= sqrt_radicand_next;
          sqrt_remainder <= sqrt_remainder_next;
          sqrt_root      <= sqrt_root_next;
          if (sqrt_step == 6'd31) begin
            desc_rms_q16_16[normalize_bank] <= sqrt_root_next;
            if (desc_strategy[normalize_bank] == STRATEGY_RMS)
              normalization_metric_q16_16 <= sqrt_root_next;
            else
              normalization_metric_q16_16 <=
                {desc_peak[normalize_bank], 16'd0};
            if ((desc_strategy[normalize_bank] == STRATEGY_RMS &&
                 sqrt_root_next == 0) ||
                (desc_strategy[normalize_bank] != STRATEGY_RMS &&
                 desc_peak[normalize_bank] == 0)) begin
              candidate_power <= 6'sd0;
              normalize_state <= NORMALIZE_SMOOTH;
            end else begin
              candidate_power <= -6'sd15;
              power_probe     <= -6'sd15;
              normalize_state <= NORMALIZE_POWER;
            end
          end else begin
            sqrt_step <= sqrt_step + 6'd1;
          end
        end
        NORMALIZE_POWER: begin
          if (power_probe_fits)
            candidate_power <= power_probe;
          if (power_probe == 6'sd15) begin
            normalize_state <= NORMALIZE_SMOOTH;
          end else begin
            power_probe <= power_probe + 6'sd1;
          end
        end
        NORMALIZE_SMOOTH: begin
          selected_power_register <= selected_power;
            smooth_valid           <= 1'b1;
            smooth_power           <= selected_power;
            smooth_attack_count    <= next_smooth_attack_count;
            smooth_release_count   <= next_smooth_release_count;
            smooth_config_revision <= desc_config_revision[normalize_bank];
            smooth_strategy        <= desc_strategy[normalize_bank];
            smooth_headroom_bits   <= desc_headroom_bits[normalize_bank];
            smooth_attack_blocks   <= desc_attack_blocks[normalize_bank];
            smooth_release_blocks  <= desc_release_blocks[normalize_bank];
          normalize_state <= NORMALIZE_COMMIT;
        end
        NORMALIZE_COMMIT: begin
          desc_power[normalize_bank] <= selected_power_register;
          desc_clipping_count[normalize_bank] <=
            clip_histogram[normalize_bank]
                          [selected_power_register - POWER_MIN];
          descriptor_ready[normalize_bank] <= 1'b1;
          normalize_state <= NORMALIZE_IDLE;
        end
        default: normalize_state <= NORMALIZE_IDLE;
      endcase

      // The output register is an elastic stage. The raw-word stage below
      // deliberately places an ordinary register between the block RAM output
      // and the variable-power round/saturate logic. This keeps the S8BF path
      // timing-closed at the 61.44 MHz onboard sample clock while preserving
      // one payload beat per cycle after the pipeline fills.
      if (output_slot_ready) begin
        if (quant_stage_valid) begin
          m_valid                  <= 1'b1;
          m_i                      <= apply_power(
                                        quant_stage_word[15:0],
                                        quant_stage_power);
          m_q                      <= apply_power(
                                        quant_stage_word[31:16],
                                        quant_stage_power);
          m_block_start            <= quant_stage_block_start;
          m_block_end              <= quant_stage_block_end;
          m_applied_power          <= quant_stage_power;
          m_normalization_strategy <= quant_stage_strategy;
          m_headroom_bits          <= quant_stage_headroom_bits;
          m_block_sample_count     <= quant_stage_count;
          m_block_peak             <= quant_stage_peak;
          m_block_sum_squares      <= quant_stage_sum_squares;
          m_block_rms_q16_16       <= quant_stage_rms_q16_16;
          m_block_clipping_count   <= quant_stage_clipping_count;
          m_source_timestamp       <= quant_stage_timestamp;
          m_source_fraction_q32    <= quant_stage_fraction_q32;
          m_source_phase_numerator <= quant_stage_phase_numerator;
          m_discontinuity          <= quant_stage_discontinuity;
          m_config_revision        <= quant_stage_config_revision;
          m_calibration_revision   <= quant_stage_calibration_revision;
          m_device_state_revision  <= quant_stage_device_state_revision;
          m_state_flags            <= quant_stage_state_flags;
        end else begin
          m_valid <= 1'b0;
        end
      end

      // Snapshot the selected RAM word and its complete metadata bundle into
      // a second elastic stage. Neither the payload nor its context can move
      // independently when downstream backpressure is asserted.
      if (quant_stage_ready) begin
        if (read_stage_valid) begin
          quant_stage_valid             <= 1'b1;
          quant_stage_word              <= read_stage_bank ?
                                           memory1_read_word :
                                           memory0_read_word;
          quant_stage_power             <= read_stage_power;
          quant_stage_block_start       <= read_stage_block_start;
          quant_stage_block_end         <= read_stage_block_end;
          quant_stage_strategy          <= read_stage_strategy;
          quant_stage_headroom_bits     <= read_stage_headroom_bits;
          quant_stage_count             <= read_stage_count;
          quant_stage_peak              <= read_stage_peak;
          quant_stage_sum_squares       <= read_stage_sum_squares;
          quant_stage_rms_q16_16        <= read_stage_rms_q16_16;
          quant_stage_clipping_count    <= read_stage_clipping_count;
          quant_stage_timestamp         <= read_stage_timestamp;
          quant_stage_fraction_q32      <= read_stage_fraction_q32;
          quant_stage_phase_numerator   <= read_stage_phase_numerator;
          quant_stage_discontinuity     <= read_stage_discontinuity;
          quant_stage_config_revision   <= read_stage_config_revision;
          quant_stage_calibration_revision <=
            read_stage_calibration_revision;
          quant_stage_device_state_revision <=
            read_stage_device_state_revision;
          quant_stage_state_flags <= read_stage_state_flags;
        end else begin
          quant_stage_valid <= 1'b0;
        end
      end

      // Both sample banks use a registered synchronous read port so Vivado can
      // infer block RAM. The read stage is itself elastic and can prefetch one
      // beat behind a stalled output register.
      if (read_stage_ready) begin
        if (read_active) begin
          read_stage_valid <= 1'b1;
          read_stage_bank <= read_bank;
          if (read_bank)
            memory1_read_word <= memory1[read_index];
          else
            memory0_read_word <= memory0[read_index];
          read_stage_block_start <= read_index == 0;
          read_stage_block_end <=
            read_index + 32'd1 == desc_count[read_bank];
          read_stage_power <= desc_power[read_bank];
          read_stage_strategy <= desc_strategy[read_bank];
          read_stage_headroom_bits <= desc_headroom_bits[read_bank];
          read_stage_count <= desc_count[read_bank];
          read_stage_peak <= desc_peak[read_bank];
          read_stage_sum_squares <= desc_sum_squares[read_bank];
          read_stage_rms_q16_16 <= desc_rms_q16_16[read_bank];
          read_stage_clipping_count <= desc_clipping_count[read_bank];
          read_stage_timestamp <= desc_timestamp[read_bank];
          read_stage_fraction_q32 <= desc_fraction_q32[read_bank];
          read_stage_phase_numerator <= desc_phase_numerator[read_bank];
          read_stage_discontinuity <= desc_discontinuity[read_bank];
          read_stage_config_revision <= desc_config_revision[read_bank];
          read_stage_calibration_revision <=
            desc_calibration_revision[read_bank];
          read_stage_device_state_revision <=
            desc_device_state_revision[read_bank];
          read_stage_state_flags <= desc_state_flags[read_bank];
          if (read_index + 32'd1 == desc_count[read_bank]) begin
            buffer_full[read_bank]      <= 1'b0;
            descriptor_ready[read_bank] <= 1'b0;
            read_active                 <= 1'b0;
            read_index                  <= '0;
          end else begin
            read_index <= read_index + 1'b1;
          end
        end else begin
          read_stage_valid <= 1'b0;
        end
      end

      if (!read_active) begin
        if (buffer_full[0] && descriptor_ready[0]) begin
          read_active <= 1'b1;
          read_bank   <= 1'b0;
          read_index  <= '0;
        end else if (buffer_full[1] && descriptor_ready[1]) begin
          read_active <= 1'b1;
          read_bank   <= 1'b1;
          read_index  <= '0;
        end
      end
    end
  end
endmodule
