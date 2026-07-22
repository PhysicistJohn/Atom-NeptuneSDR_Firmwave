// SPDX-License-Identifier: MIT
// Loss-accounted coherent dual-channel power and complex cross-product engine.
//
// A source transfer is coherent only when both channel-valid inputs are high
// on the same s_ready cycle, their source times and signal-state revisions
// match, and neither channel declares a discontinuity.  Any violation closes
// the partial block with zeroed accumulations and explicit error metadata.
// This fail-closed policy prevents a partial or misaligned correlation from
// being mistaken for a usable measurement.
//
// The complex accumulation is sum(ch0 * conj(ch1)):
//   real = sum(ch0_i*ch1_i + ch0_q*ch1_q)
//   imag = sum(ch0_q*ch1_i - ch0_i*ch1_q)
// It is a zero-lag correlation/cross-product.  No phase, atan, FFT, or delay
// estimate is implemented by this block.
module neptune_dual_channel_product_engine #(
  parameter integer DEFAULT_BLOCK_SAMPLES = 1024,
  parameter integer MAX_BLOCK_SAMPLES = 1048576,
  parameter logic [31:0] INITIAL_PRODUCT_REVISION = 32'd1,
  // The raw/coherent default contact advances one source sample per beat.
  // Set CHECK_TIMESTAMP_CONTINUITY=0 when an adapter supplies an explicitly
  // discontinuity-tagged but nonuniform source-time sequence.
  parameter integer CHECK_TIMESTAMP_CONTINUITY = 1,
  parameter logic [63:0] EXPECTED_SOURCE_STEP_Q32 = 64'h0000_0001_0000_0000
) (
  input  logic               clk,
  input  logic               rst_n,

  // Raw/coherent sample contact.  Each channel has an independent valid so a
  // missing lane is observable.  A conforming ready/valid source holds every
  // field stable until s_ready; a non-backpressurable adapter must assert
  // source_overflow_event if it loses a beat while s_ready is low.
  input  logic               s_ch0_valid,
  input  logic               s_ch1_valid,
  output logic               s_ready,
  input  logic signed [15:0] s_ch0_i,
  input  logic signed [15:0] s_ch0_q,
  input  logic signed [15:0] s_ch1_i,
  input  logic signed [15:0] s_ch1_q,
  input  logic [63:0]        s_ch0_timestamp,
  input  logic [63:0]        s_ch1_timestamp,
  input  logic [31:0]        s_ch0_fraction_q32,
  input  logic [31:0]        s_ch1_fraction_q32,
  input  logic [31:0]        s_ch0_config_revision,
  input  logic [31:0]        s_ch1_config_revision,
  input  logic [31:0]        s_ch0_calibration_revision,
  input  logic [31:0]        s_ch1_calibration_revision,
  input  logic               s_ch0_discontinuity,
  input  logic               s_ch1_discontinuity,

  input  logic               source_overflow_event,
  input  logic [63:0]        source_overflow_timestamp,
  input  logic [31:0]        source_overflow_fraction_q32,

  // One complete block policy can be pending.  UINT64_MAX means the next
  // clean block boundary; every finite timestamp is exact.  The activation
  // boundary sample uses the new block length and product revision.
  input  logic               cfg_valid,
  output logic               cfg_ready,
  input  logic [31:0]        cfg_expected_product_revision,
  input  logic [31:0]        cfg_block_samples,
  input  logic [63:0]        cfg_activation_timestamp,
  output logic               cfg_accept_pulse,
  output logic               cfg_reject_pulse,
  output logic [3:0]         cfg_reject_reason,
  output logic               cfg_pending,
  output logic               cfg_activation_missed_pulse,
  output logic               cfg_error_sticky,
  output logic               cfg_activation_missed_sticky,
  output logic [31:0]        active_block_samples,
  output logic [31:0]        active_product_revision,

  // Lossless policy state-change contact.
  output logic               cfg_applied_valid,
  input  logic               cfg_applied_ready,
  output logic [63:0]        cfg_applied_timestamp,
  output logic [31:0]        cfg_applied_previous_product_revision,
  output logic [31:0]        cfg_applied_new_product_revision,
  output logic [31:0]        cfg_applied_block_samples,

  // One result record.  Every field remains stable while m_valid&&!m_ready.
  output logic               m_valid,
  input  logic               m_ready,
  output logic               m_result_complete,
  output logic [63:0]        m_first_sample_timestamp,
  output logic [31:0]        m_first_sample_fraction_q32,
  output logic [31:0]        m_sample_count,
  output logic [31:0]        m_configured_block_samples,
  output logic [31:0]        m_config_revision,
  output logic [31:0]        m_calibration_revision,
  output logic [31:0]        m_product_revision,
  output logic [63:0]        m_ch0_power,
  output logic [63:0]        m_ch1_power,
  output logic signed [63:0] m_cross_i,
  output logic signed [63:0] m_cross_q,
  output logic [3:0]         m_saturation_flags,
  output logic [31:0]        m_saturated_add_count,
  output logic [15:0]        m_error_flags,

  input  logic               clear_diagnostics,
  output logic               data_error_sticky,
  output logic               arithmetic_saturation_sticky,
  output logic               channel_validity_mismatch_sticky,
  output logic               discontinuity_sticky,
  output logic [63:0]        completed_block_count,
  output logic [63:0]        aborted_block_count,
  output logic [63:0]        error_result_count,
  output logic [63:0]        source_overflow_count,
  output logic [63:0]        arithmetic_saturated_add_count,
  output logic [63:0]        emitted_result_count,
  output logic [63:0]        input_backpressure_cycle_count
);
  localparam logic [63:0] IMMEDIATE_TIMESTAMP = 64'hffff_ffff_ffff_ffff;

  localparam logic [3:0] CFG_REJECT_NONE              = 4'd0;
  localparam logic [3:0] CFG_REJECT_BUSY              = 4'd1;
  localparam logic [3:0] CFG_REJECT_REVISION_CONFLICT = 4'd2;
  localparam logic [3:0] CFG_REJECT_BLOCK_LENGTH      = 4'd3;
  localparam logic [3:0] CFG_REJECT_LATE              = 4'd4;
  localparam logic [3:0] CFG_REJECT_REVISION_OVERFLOW = 4'd5;

  // Result error flag ABI.
  localparam integer ERROR_CHANNEL_VALIDITY_MISMATCH     = 0;
  localparam integer ERROR_CHANNEL_TIMESTAMP_MISMATCH    = 1;
  localparam integer ERROR_DISCONTINUITY                 = 2;
  localparam integer ERROR_CHANNEL_DISCONTINUITY_MISMATCH = 3;
  localparam integer ERROR_CONFIG_REVISION_MISMATCH      = 4;
  localparam integer ERROR_CALIBRATION_REVISION_MISMATCH = 5;
  localparam integer ERROR_BLOCK_REVISION_CHANGE         = 6;
  localparam integer ERROR_TIMESTAMP_GAP                 = 7;
  localparam integer ERROR_SOURCE_OVERFLOW               = 8;
  localparam integer ERROR_ARITHMETIC_SATURATION         = 9;

  // Saturation flag order: ch0 power, ch1 power, cross real, cross imag.
  localparam integer SATURATION_CH0_POWER = 0;
  localparam integer SATURATION_CH1_POWER = 1;
  localparam integer SATURATION_CROSS_I   = 2;
  localparam integer SATURATION_CROSS_Q   = 3;

  // complete, first integer/fractional time, count, configured count,
  // config/calibration/product revisions, four accumulations, saturation
  // flags/count, and error flags.
  localparam integer RESULT_BITS = 565;
  logic [RESULT_BITS-1:0] output_record;
  logic [RESULT_BITS-1:0] deferred_error_record;
  logic deferred_error_pending;

  logic [31:0] pending_block_samples;
  logic [63:0] pending_activation_timestamp;
  logic pending_immediate;

  logic [31:0] block_count;
  logic [63:0] block_first_timestamp;
  logic [31:0] block_first_fraction_q32;
  logic [95:0] block_last_source_time;
  logic [31:0] block_config_revision;
  logic [31:0] block_calibration_revision;
  logic [31:0] block_product_revision;
  logic [31:0] block_configured_samples;
  logic [63:0] power0_acc;
  logic [63:0] power1_acc;
  logic signed [63:0] cross_i_acc;
  logic signed [63:0] cross_q_acc;
  logic [3:0] block_saturation_flags;
  logic [31:0] block_saturated_add_count;

  logic sample_seen;
  logic [63:0] last_observed_timestamp;

  logic output_slot_ready;
  logic pair_present;
  logic input_pair_fire;
  logic coherent_sample_fire;
  logic [15:0] input_error_flags_comb;
  logic [63:0] input_reference_timestamp;
  logic [31:0] input_reference_fraction_q32;
  logic [95:0] input_ch0_source_time;
  logic [95:0] input_ch1_source_time;
  logic [95:0] expected_source_time;
  logic [63:0] observed_max_timestamp;

  logic activation_due;
  logic activation_missed;
  logic [31:0] effective_block_samples;
  logic [31:0] effective_product_revision;

  logic signed [31:0] square_ch0_i;
  logic signed [31:0] square_ch0_q;
  logic signed [31:0] square_ch1_i;
  logic signed [31:0] square_ch1_q;
  logic signed [31:0] product_00;
  logic signed [31:0] product_01;
  logic signed [31:0] product_10;
  logic signed [31:0] product_11;
  logic [32:0] power0_term;
  logic [32:0] power1_term;
  logic signed [32:0] cross_i_term;
  logic signed [32:0] cross_q_term;
  logic [64:0] power0_sum_ext;
  logic [64:0] power1_sum_ext;
  logic signed [64:0] cross_i_sum_ext;
  logic signed [64:0] cross_q_sum_ext;
  logic [63:0] power0_next;
  logic [63:0] power1_next;
  logic signed [63:0] cross_i_next;
  logic signed [63:0] cross_q_next;
  logic [3:0] sample_saturation_flags;
  logic [3:0] next_saturation_flags;
  logic [2:0] sample_saturation_increment;
  logic [31:0] next_saturated_add_count;

  localparam logic signed [64:0] SIGNED_MAX_EXT =
    {2'b00, {63{1'b1}}};
  localparam logic signed [64:0] SIGNED_MIN_EXT =
    {2'b11, {63{1'b0}}};

  function automatic logic [63:0] increment_saturating64(
    input logic [63:0] value
  );
    increment_saturating64 = &value ? value : value + 64'd1;
  endfunction

  function automatic logic [63:0] add_saturating64_small(
    input logic [63:0] value,
    input logic [2:0] increment
  );
    begin
      if (value > (64'hffff_ffff_ffff_ffff - increment))
        add_saturating64_small = 64'hffff_ffff_ffff_ffff;
      else
        add_saturating64_small = value + increment;
    end
  endfunction

  function automatic logic [31:0] add_saturating32_small(
    input logic [31:0] value,
    input logic [2:0] increment
  );
    begin
      if (value > (32'hffff_ffff - increment))
        add_saturating32_small = 32'hffff_ffff;
      else
        add_saturating32_small = value + increment;
    end
  endfunction

  function automatic logic [RESULT_BITS-1:0] make_result(
    input logic complete,
    input logic [63:0] first_timestamp,
    input logic [31:0] first_fraction_q32,
    input logic [31:0] sample_count,
    input logic [31:0] configured_samples,
    input logic [31:0] config_revision,
    input logic [31:0] calibration_revision,
    input logic [31:0] product_revision,
    input logic [63:0] ch0_power,
    input logic [63:0] ch1_power,
    input logic signed [63:0] cross_i,
    input logic signed [63:0] cross_q,
    input logic [3:0] saturation_flags,
    input logic [31:0] saturated_add_count,
    input logic [15:0] error_flags
  );
    begin
      make_result = {
        complete, first_timestamp, first_fraction_q32, sample_count,
        configured_samples, config_revision, calibration_revision,
        product_revision, ch0_power, ch1_power, cross_i, cross_q,
        saturation_flags, saturated_add_count, error_flags
      };
    end
  endfunction

  assign {
    m_result_complete,
    m_first_sample_timestamp,
    m_first_sample_fraction_q32,
    m_sample_count,
    m_configured_block_samples,
    m_config_revision,
    m_calibration_revision,
    m_product_revision,
    m_ch0_power,
    m_ch1_power,
    m_cross_i,
    m_cross_q,
    m_saturation_flags,
    m_saturated_add_count,
    m_error_flags
  } = output_record;

  initial begin
    if (DEFAULT_BLOCK_SAMPLES < 1 ||
        DEFAULT_BLOCK_SAMPLES > MAX_BLOCK_SAMPLES)
      $error("default dual-channel block length is outside its policy bound");
    if (MAX_BLOCK_SAMPLES < 1)
      $error("dual-channel maximum block length must be positive");
    if (INITIAL_PRODUCT_REVISION == 0)
      $error("dual-channel initial product revision must be nonzero");
  end

  assign output_slot_ready = !m_valid || m_ready;
  assign pair_present = s_ch0_valid || s_ch1_valid;
  assign s_ready = output_slot_ready && !deferred_error_pending &&
                   !source_overflow_event;
  assign input_pair_fire = s_ready && pair_present;
  assign cfg_ready = !cfg_pending && !cfg_applied_valid;

  always_comb begin
    input_ch0_source_time = {s_ch0_timestamp, s_ch0_fraction_q32};
    input_ch1_source_time = {s_ch1_timestamp, s_ch1_fraction_q32};
    expected_source_time = block_last_source_time +
                           {{32{1'b0}}, EXPECTED_SOURCE_STEP_Q32};
    input_reference_timestamp = s_ch0_valid ? s_ch0_timestamp :
                                                 s_ch1_timestamp;
    input_reference_fraction_q32 = s_ch0_valid ? s_ch0_fraction_q32 :
                                                    s_ch1_fraction_q32;
    if (!s_ch0_valid)
      observed_max_timestamp = s_ch1_timestamp;
    else if (!s_ch1_valid)
      observed_max_timestamp = s_ch0_timestamp;
    else if (s_ch0_timestamp >= s_ch1_timestamp)
      observed_max_timestamp = s_ch0_timestamp;
    else
      observed_max_timestamp = s_ch1_timestamp;

    input_error_flags_comb = 16'd0;
    if (s_ch0_valid != s_ch1_valid)
      input_error_flags_comb[ERROR_CHANNEL_VALIDITY_MISMATCH] = 1'b1;
    if (s_ch0_valid && s_ch1_valid) begin
      if (input_ch0_source_time != input_ch1_source_time)
        input_error_flags_comb[ERROR_CHANNEL_TIMESTAMP_MISMATCH] = 1'b1;
      if (s_ch0_discontinuity || s_ch1_discontinuity)
        input_error_flags_comb[ERROR_DISCONTINUITY] = 1'b1;
      if (s_ch0_discontinuity != s_ch1_discontinuity)
        input_error_flags_comb[ERROR_CHANNEL_DISCONTINUITY_MISMATCH] = 1'b1;
      if (s_ch0_config_revision != s_ch1_config_revision)
        input_error_flags_comb[ERROR_CONFIG_REVISION_MISMATCH] = 1'b1;
      if (s_ch0_calibration_revision != s_ch1_calibration_revision)
        input_error_flags_comb[ERROR_CALIBRATION_REVISION_MISMATCH] = 1'b1;
      if (block_count != 0) begin
        if (s_ch0_config_revision != block_config_revision ||
            s_ch1_config_revision != block_config_revision ||
            s_ch0_calibration_revision != block_calibration_revision ||
            s_ch1_calibration_revision != block_calibration_revision)
          input_error_flags_comb[ERROR_BLOCK_REVISION_CHANGE] = 1'b1;
        if (CHECK_TIMESTAMP_CONTINUITY != 0 &&
            input_ch0_source_time != expected_source_time)
          input_error_flags_comb[ERROR_TIMESTAMP_GAP] = 1'b1;
      end
    end
  end

  assign coherent_sample_fire = input_pair_fire &&
                                input_error_flags_comb == 16'd0;
  assign activation_due = cfg_pending && block_count == 0 &&
                          coherent_sample_fire &&
                          (pending_immediate ||
                           s_ch0_timestamp == pending_activation_timestamp);
  assign activation_missed = cfg_pending && !pending_immediate &&
                             input_pair_fire && !activation_due &&
                             observed_max_timestamp >=
                               pending_activation_timestamp;
  assign effective_block_samples = activation_due ? pending_block_samples :
                                                     active_block_samples;
  assign effective_product_revision = activation_due ?
    active_product_revision + 32'd1 : active_product_revision;

  always_comb begin
    square_ch0_i = $signed(s_ch0_i) * $signed(s_ch0_i);
    square_ch0_q = $signed(s_ch0_q) * $signed(s_ch0_q);
    square_ch1_i = $signed(s_ch1_i) * $signed(s_ch1_i);
    square_ch1_q = $signed(s_ch1_q) * $signed(s_ch1_q);
    product_00 = $signed(s_ch0_i) * $signed(s_ch1_i);
    product_01 = $signed(s_ch0_q) * $signed(s_ch1_q);
    product_10 = $signed(s_ch0_q) * $signed(s_ch1_i);
    product_11 = $signed(s_ch0_i) * $signed(s_ch1_q);

    power0_term = {1'b0, square_ch0_i} + {1'b0, square_ch0_q};
    power1_term = {1'b0, square_ch1_i} + {1'b0, square_ch1_q};
    cross_i_term = {product_00[31], product_00} +
                   {product_01[31], product_01};
    cross_q_term = {product_10[31], product_10} -
                   {product_11[31], product_11};

    power0_sum_ext = {1'b0, power0_acc} + {{32{1'b0}}, power0_term};
    power1_sum_ext = {1'b0, power1_acc} + {{32{1'b0}}, power1_term};
    cross_i_sum_ext = $signed({cross_i_acc[63], cross_i_acc}) +
                      $signed({{32{cross_i_term[32]}}, cross_i_term});
    cross_q_sum_ext = $signed({cross_q_acc[63], cross_q_acc}) +
                      $signed({{32{cross_q_term[32]}}, cross_q_term});

    sample_saturation_flags = 4'd0;
    if (power0_sum_ext[64]) begin
      power0_next = 64'hffff_ffff_ffff_ffff;
      sample_saturation_flags[SATURATION_CH0_POWER] = 1'b1;
    end else begin
      power0_next = power0_sum_ext[63:0];
    end
    if (power1_sum_ext[64]) begin
      power1_next = 64'hffff_ffff_ffff_ffff;
      sample_saturation_flags[SATURATION_CH1_POWER] = 1'b1;
    end else begin
      power1_next = power1_sum_ext[63:0];
    end
    if (cross_i_sum_ext > SIGNED_MAX_EXT) begin
      cross_i_next = 64'sh7fff_ffff_ffff_ffff;
      sample_saturation_flags[SATURATION_CROSS_I] = 1'b1;
    end else if (cross_i_sum_ext < SIGNED_MIN_EXT) begin
      cross_i_next = -64'sh7fff_ffff_ffff_ffff - 64'sd1;
      sample_saturation_flags[SATURATION_CROSS_I] = 1'b1;
    end else begin
      cross_i_next = cross_i_sum_ext[63:0];
    end
    if (cross_q_sum_ext > SIGNED_MAX_EXT) begin
      cross_q_next = 64'sh7fff_ffff_ffff_ffff;
      sample_saturation_flags[SATURATION_CROSS_Q] = 1'b1;
    end else if (cross_q_sum_ext < SIGNED_MIN_EXT) begin
      cross_q_next = -64'sh7fff_ffff_ffff_ffff - 64'sd1;
      sample_saturation_flags[SATURATION_CROSS_Q] = 1'b1;
    end else begin
      cross_q_next = cross_q_sum_ext[63:0];
    end

    next_saturation_flags = block_saturation_flags |
                            sample_saturation_flags;
    sample_saturation_increment =
      {2'b00, sample_saturation_flags[0]} +
      {2'b00, sample_saturation_flags[1]} +
      {2'b00, sample_saturation_flags[2]} +
      {2'b00, sample_saturation_flags[3]};
    next_saturated_add_count = add_saturating32_small(
      block_saturated_add_count, sample_saturation_increment
    );
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      m_valid                                      <= 1'b0;
      output_record                                <= '0;
      deferred_error_record                        <= '0;
      deferred_error_pending                       <= 1'b0;
      active_block_samples                         <= DEFAULT_BLOCK_SAMPLES;
      active_product_revision                      <= INITIAL_PRODUCT_REVISION;
      pending_block_samples                        <= 32'd0;
      pending_activation_timestamp                 <= 64'd0;
      pending_immediate                            <= 1'b0;
      cfg_pending                                  <= 1'b0;
      cfg_accept_pulse                             <= 1'b0;
      cfg_reject_pulse                             <= 1'b0;
      cfg_reject_reason                            <= CFG_REJECT_NONE;
      cfg_activation_missed_pulse                  <= 1'b0;
      cfg_error_sticky                             <= 1'b0;
      cfg_activation_missed_sticky                 <= 1'b0;
      cfg_applied_valid                            <= 1'b0;
      cfg_applied_timestamp                        <= 64'd0;
      cfg_applied_previous_product_revision        <= 32'd0;
      cfg_applied_new_product_revision             <= 32'd0;
      cfg_applied_block_samples                    <= 32'd0;
      block_count                                  <= 32'd0;
      block_first_timestamp                        <= 64'd0;
      block_first_fraction_q32                     <= 32'd0;
      block_last_source_time                       <= 96'd0;
      block_config_revision                        <= 32'd0;
      block_calibration_revision                   <= 32'd0;
      block_product_revision                       <= 32'd0;
      block_configured_samples                     <= 32'd0;
      power0_acc                                   <= 64'd0;
      power1_acc                                   <= 64'd0;
      cross_i_acc                                  <= 64'sd0;
      cross_q_acc                                  <= 64'sd0;
      block_saturation_flags                       <= 4'd0;
      block_saturated_add_count                    <= 32'd0;
      sample_seen                                  <= 1'b0;
      last_observed_timestamp                      <= 64'd0;
      data_error_sticky                            <= 1'b0;
      arithmetic_saturation_sticky                 <= 1'b0;
      channel_validity_mismatch_sticky             <= 1'b0;
      discontinuity_sticky                         <= 1'b0;
      completed_block_count                        <= 64'd0;
      aborted_block_count                          <= 64'd0;
      error_result_count                           <= 64'd0;
      source_overflow_count                        <= 64'd0;
      arithmetic_saturated_add_count               <= 64'd0;
      emitted_result_count                         <= 64'd0;
      input_backpressure_cycle_count               <= 64'd0;
    end else begin
      cfg_accept_pulse            <= 1'b0;
      cfg_reject_pulse            <= 1'b0;
      cfg_activation_missed_pulse <= 1'b0;

      if (m_valid && m_ready) begin
        m_valid <= 1'b0;
        emitted_result_count <= increment_saturating64(
          emitted_result_count
        );
      end

      if (cfg_applied_valid && cfg_applied_ready)
        cfg_applied_valid <= 1'b0;

      if (clear_diagnostics) begin
        cfg_reject_reason                <= CFG_REJECT_NONE;
        cfg_error_sticky                 <= 1'b0;
        cfg_activation_missed_sticky     <= 1'b0;
        data_error_sticky                <= 1'b0;
        arithmetic_saturation_sticky     <= 1'b0;
        channel_validity_mismatch_sticky <= 1'b0;
        discontinuity_sticky             <= 1'b0;
        completed_block_count            <= 64'd0;
        aborted_block_count              <= 64'd0;
        error_result_count               <= 64'd0;
        source_overflow_count            <= 64'd0;
        arithmetic_saturated_add_count   <= 64'd0;
        emitted_result_count             <= 64'd0;
        input_backpressure_cycle_count   <= 64'd0;
      end

      if (pair_present && !s_ready)
        input_backpressure_cycle_count <= increment_saturating64(
          input_backpressure_cycle_count
        );

      if (cfg_valid) begin
        if (!cfg_ready) begin
          cfg_reject_pulse  <= 1'b1;
          cfg_reject_reason <= CFG_REJECT_BUSY;
          cfg_error_sticky  <= 1'b1;
        end else if (cfg_expected_product_revision !=
                     active_product_revision) begin
          cfg_reject_pulse  <= 1'b1;
          cfg_reject_reason <= CFG_REJECT_REVISION_CONFLICT;
          cfg_error_sticky  <= 1'b1;
        end else if (cfg_block_samples == 0 ||
                     cfg_block_samples > MAX_BLOCK_SAMPLES) begin
          cfg_reject_pulse  <= 1'b1;
          cfg_reject_reason <= CFG_REJECT_BLOCK_LENGTH;
          cfg_error_sticky  <= 1'b1;
        end else if (&active_product_revision) begin
          cfg_reject_pulse  <= 1'b1;
          cfg_reject_reason <= CFG_REJECT_REVISION_OVERFLOW;
          cfg_error_sticky  <= 1'b1;
        end else if (cfg_activation_timestamp != IMMEDIATE_TIMESTAMP &&
                     sample_seen &&
                     cfg_activation_timestamp <=
                       last_observed_timestamp) begin
          cfg_reject_pulse  <= 1'b1;
          cfg_reject_reason <= CFG_REJECT_LATE;
          cfg_error_sticky  <= 1'b1;
        end else begin
          cfg_pending                      <= 1'b1;
          pending_block_samples            <= cfg_block_samples;
          pending_activation_timestamp     <= cfg_activation_timestamp;
          pending_immediate                <=
            cfg_activation_timestamp == IMMEDIATE_TIMESTAMP;
          cfg_accept_pulse                 <= 1'b1;
        end
      end

      if (activation_due) begin
        active_block_samples                  <= pending_block_samples;
        active_product_revision               <=
          active_product_revision + 32'd1;
        cfg_pending                           <= 1'b0;
        pending_immediate                     <= 1'b0;
        cfg_applied_valid                     <= 1'b1;
        cfg_applied_timestamp                 <= s_ch0_timestamp;
        cfg_applied_previous_product_revision <=
          active_product_revision;
        cfg_applied_new_product_revision      <=
          active_product_revision + 32'd1;
        cfg_applied_block_samples             <= pending_block_samples;
      end else if (activation_missed) begin
        cfg_pending                      <= 1'b0;
        pending_immediate                <= 1'b0;
        cfg_reject_pulse                 <= 1'b1;
        cfg_reject_reason                <= CFG_REJECT_LATE;
        cfg_activation_missed_pulse      <= 1'b1;
        cfg_error_sticky                 <= 1'b1;
        cfg_activation_missed_sticky     <= 1'b1;
      end

      // A non-backpressurable source loss has priority over normal samples.
      // The first such event gets a deferred result slot; additional events
      // before that record is emitted remain exactly counted globally.
      if (source_overflow_event) begin
        source_overflow_count <= increment_saturating64(
          source_overflow_count
        );
        data_error_sticky <= 1'b1;
        if (block_count != 0)
          aborted_block_count <= increment_saturating64(
            aborted_block_count
          );
        if (!deferred_error_pending) begin
          error_result_count <= increment_saturating64(error_result_count);
          deferred_error_record <= make_result(
            1'b0,
            block_count == 0 ? source_overflow_timestamp :
                                  block_first_timestamp,
            block_count == 0 ? source_overflow_fraction_q32 :
                                  block_first_fraction_q32,
            block_count,
            block_count == 0 ? active_block_samples :
                                  block_configured_samples,
            block_count == 0 ? 32'd0 : block_config_revision,
            block_count == 0 ? 32'd0 : block_calibration_revision,
            block_count == 0 ? active_product_revision :
                                  block_product_revision,
            64'd0,
            64'd0,
            64'sd0,
            64'sd0,
            block_saturation_flags,
            block_saturated_add_count,
            16'h0100 |
              (block_saturation_flags != 0 ? 16'h0200 : 16'd0)
          );
          deferred_error_pending <= 1'b1;
        end
        block_count                       <= 32'd0;
        power0_acc                        <= 64'd0;
        power1_acc                        <= 64'd0;
        cross_i_acc                       <= 64'sd0;
        cross_q_acc                       <= 64'sd0;
        block_saturation_flags            <= 4'd0;
        block_saturated_add_count         <= 32'd0;
        sample_seen                       <= 1'b1;
        last_observed_timestamp           <= source_overflow_timestamp;
        if (cfg_pending && !pending_immediate) begin
          cfg_pending                  <= 1'b0;
          cfg_reject_pulse             <= 1'b1;
          cfg_reject_reason            <= CFG_REJECT_LATE;
          cfg_activation_missed_pulse  <= 1'b1;
          cfg_error_sticky             <= 1'b1;
          cfg_activation_missed_sticky <= 1'b1;
        end
      end else if (deferred_error_pending && output_slot_ready) begin
        output_record          <= deferred_error_record;
        m_valid                <= 1'b1;
        deferred_error_pending <= 1'b0;
      end else if (input_pair_fire) begin
        sample_seen             <= 1'b1;
        last_observed_timestamp <= observed_max_timestamp;

        if (input_error_flags_comb != 16'd0) begin
          output_record <= make_result(
            1'b0,
            block_count == 0 ? input_reference_timestamp :
                                  block_first_timestamp,
            block_count == 0 ? input_reference_fraction_q32 :
                                  block_first_fraction_q32,
            block_count,
            block_count == 0 ? active_block_samples :
                                  block_configured_samples,
            block_count == 0 ?
              (s_ch0_valid ? s_ch0_config_revision :
                                s_ch1_config_revision) :
              block_config_revision,
            block_count == 0 ?
              (s_ch0_valid ? s_ch0_calibration_revision :
                                s_ch1_calibration_revision) :
              block_calibration_revision,
            block_count == 0 ? active_product_revision :
                                  block_product_revision,
            64'd0,
            64'd0,
            64'sd0,
            64'sd0,
            block_saturation_flags,
            block_saturated_add_count,
            input_error_flags_comb |
              (block_saturation_flags != 0 ? 16'h0200 : 16'd0)
          );
          m_valid <= 1'b1;
          data_error_sticky <= 1'b1;
          error_result_count <= increment_saturating64(error_result_count);
          if (block_count != 0)
            aborted_block_count <= increment_saturating64(
              aborted_block_count
            );
          if (input_error_flags_comb[ERROR_CHANNEL_VALIDITY_MISMATCH])
            channel_validity_mismatch_sticky <= 1'b1;
          if (input_error_flags_comb[ERROR_DISCONTINUITY])
            discontinuity_sticky <= 1'b1;
          block_count                       <= 32'd0;
          power0_acc                        <= 64'd0;
          power1_acc                        <= 64'd0;
          cross_i_acc                       <= 64'sd0;
          cross_q_acc                       <= 64'sd0;
          block_saturation_flags            <= 4'd0;
          block_saturated_add_count         <= 32'd0;
        end else if (coherent_sample_fire) begin
          if (block_count == 0) begin
            block_first_timestamp      <= s_ch0_timestamp;
            block_first_fraction_q32   <= s_ch0_fraction_q32;
            block_config_revision      <= s_ch0_config_revision;
            block_calibration_revision <= s_ch0_calibration_revision;
            block_product_revision     <= effective_product_revision;
            block_configured_samples   <= effective_block_samples;
          end
          block_last_source_time <= input_ch0_source_time;

          if (sample_saturation_increment != 0) begin
            arithmetic_saturation_sticky <= 1'b1;
            arithmetic_saturated_add_count <= add_saturating64_small(
              arithmetic_saturated_add_count,
              sample_saturation_increment
            );
          end

          if (block_count + 32'd1 == effective_block_samples) begin
            output_record <= make_result(
              next_saturation_flags == 0,
              block_count == 0 ? s_ch0_timestamp : block_first_timestamp,
              block_count == 0 ? s_ch0_fraction_q32 :
                                  block_first_fraction_q32,
              block_count + 32'd1,
              effective_block_samples,
              block_count == 0 ? s_ch0_config_revision :
                                  block_config_revision,
              block_count == 0 ? s_ch0_calibration_revision :
                                  block_calibration_revision,
              block_count == 0 ? effective_product_revision :
                                  block_product_revision,
              power0_next,
              power1_next,
              cross_i_next,
              cross_q_next,
              next_saturation_flags,
              next_saturated_add_count,
              next_saturation_flags == 0 ? 16'd0 :
                16'h0200
            );
            m_valid <= 1'b1;
            completed_block_count <= increment_saturating64(
              completed_block_count
            );
            if (next_saturation_flags != 0) begin
              data_error_sticky <= 1'b1;
              error_result_count <= increment_saturating64(
                error_result_count
              );
            end
            block_count                       <= 32'd0;
            power0_acc                        <= 64'd0;
            power1_acc                        <= 64'd0;
            cross_i_acc                       <= 64'sd0;
            cross_q_acc                       <= 64'sd0;
            block_saturation_flags            <= 4'd0;
            block_saturated_add_count         <= 32'd0;
          end else begin
            block_count               <= block_count + 32'd1;
            power0_acc                <= power0_next;
            power1_acc                <= power1_next;
            cross_i_acc               <= cross_i_next;
            cross_q_acc               <= cross_q_next;
            block_saturation_flags    <= next_saturation_flags;
            block_saturated_add_count <= next_saturated_add_count;
          end
        end
      end
    end
  end
endmodule
