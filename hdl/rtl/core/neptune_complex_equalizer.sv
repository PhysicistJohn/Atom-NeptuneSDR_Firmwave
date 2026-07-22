// SPDX-License-Identifier: MIT
// Dual-channel complex direct-form FIR with atomic, bounded coefficient banks.
//
// One input beat contains both complex channels:
//   s_data = {ch1_q, ch1_i, ch0_q, ch0_i}
//
// Coefficients are signed Q(COEFFICIENT_BITS-FRACTION_BITS).FRACTION_BITS.
// A write is admitted only when both scalar components are within
// COEFFICIENT_COMPONENT_LIMIT and the channel's sum(|I| + |Q|) remains no
// greater than GAIN_L1_LIMIT.  Those two bounds provide a simple, auditable
// worst-case gain policy; they do not claim to prove the frequency response.
//
// Both channels share one bank selector and coefficient revision.  A pending
// commit freezes the inactive bank, then changes banks only when the exact
// requested block-boundary beat is accepted.  The boundary beat uses the new
// bank and revision.  UINT64_MAX is an explicit next-boundary compatibility
// mode.  A missed scheduled timestamp fails closed.
//
// An accepted discontinuity starts a new FIR epoch for both channels.  The
// boundary sample is evaluated with zero history and becomes the first history
// entry for following samples.  This prevents pre-gap samples from leaking
// into either channel after a retune, overflow, or stream restart.
module neptune_complex_equalizer #(
  parameter integer TAPS = 8,
  parameter integer SAMPLE_BITS = 16,
  parameter integer COEFFICIENT_BITS = 18,
  parameter integer FRACTION_BITS = 16,
  parameter integer TAP_ADDRESS_BITS = (TAPS <= 1) ? 1 : $clog2(TAPS),
  parameter integer COEFFICIENT_COMPONENT_LIMIT = (1 << FRACTION_BITS),
  parameter integer GAIN_L1_LIMIT = (2 << FRACTION_BITS)
) (
  input  logic                                      clk,
  input  logic                                      rst_n,

  input  logic                                      s_valid,
  output logic                                      s_ready,
  input  logic [(4*SAMPLE_BITS)-1:0]                s_data,
  input  logic [63:0]                               s_timestamp,
  input  logic [31:0]                               s_fraction_q32,
  input  logic [31:0]                               s_config_revision,
  input  logic [31:0]                               s_calibration_revision,
  input  logic [3:0]                                s_channel_mask,
  input  logic [3:0]                                s_flags,
  input  logic                                      s_discontinuity,
  input  logic                                      s_block_boundary,
  input  logic [1:0]                                s_bypass,

  output logic                                      m_valid,
  input  logic                                      m_ready,
  output logic [(4*SAMPLE_BITS)-1:0]                m_data,
  output logic [63:0]                               m_timestamp,
  output logic [31:0]                               m_fraction_q32,
  output logic [31:0]                               m_config_revision,
  output logic [31:0]                               m_calibration_revision,
  output logic [31:0]                               m_equalizer_revision,
  output logic [3:0]                                m_channel_mask,
  output logic [3:0]                                m_flags,
  output logic                                      m_discontinuity,
  output logic                                      m_block_boundary,
  output logic [3:0]                                m_clipping,

  // Coefficient writes always address the inactive bank.  write_channel=0
  // selects RX0 and write_channel=1 selects RX1.
  input  logic                                      write_enable,
  input  logic                                      write_channel,
  input  logic [TAP_ADDRESS_BITS-1:0]               write_address,
  input  logic signed [COEFFICIENT_BITS-1:0]        write_i,
  input  logic signed [COEFFICIENT_BITS-1:0]        write_q,
  output logic                                      write_accepted,
  output logic                                      write_rejected,
  output logic [3:0]                                write_reject_reason,
  output logic                                      write_error_sticky,
  output logic [31:0]                               policy_reject_count,

  input  logic                                      commit_request,
  input  logic [31:0]                               expected_revision,
  input  logic [63:0]                               requested_activation_timestamp,
  output logic                                      commit_ready,
  output logic                                      commit_pending,
  output logic                                      commit_accepted,
  output logic                                      commit_rejected,
  output logic [3:0]                                commit_reject_reason,
  output logic [31:0]                               commit_status,
  output logic                                      active_bank,
  output logic [31:0]                               active_revision,
  output logic                                      activation_event,
  output logic [63:0]                               activation_timestamp,

  output logic                                      state_change_valid,
  input  logic                                      state_change_ready,
  output logic [31:0]                               state_change_previous_revision,
  output logic [31:0]                               state_change_new_revision,
  output logic [63:0]                               state_change_activation_timestamp,

  input  logic                                      status_clear,
  output logic                                      clipping_sticky,
  output logic [63:0]                               clipped_sample_count,
  output logic [63:0]                               saturated_component_count
);
  localparam integer PRODUCT_BITS = SAMPLE_BITS + COEFFICIENT_BITS;
  localparam integer ACCUMULATOR_BITS = PRODUCT_BITS + $clog2((2*TAPS) + 1);
  localparam integer GAIN_SUM_BITS = COEFFICIENT_BITS + $clog2((2*TAPS) + 1) + 1;
  localparam logic [63:0] IMMEDIATE_TIMESTAMP = 64'hffff_ffff_ffff_ffff;

  localparam logic [3:0] WRITE_REJECT_NONE      = 4'd0;
  localparam logic [3:0] WRITE_REJECT_BUSY      = 4'd1;
  localparam logic [3:0] WRITE_REJECT_ADDRESS   = 4'd2;
  localparam logic [3:0] WRITE_REJECT_COMPONENT = 4'd3;
  localparam logic [3:0] WRITE_REJECT_GAIN      = 4'd4;

  localparam logic [3:0] COMMIT_REJECT_NONE              = 4'd0;
  localparam logic [3:0] COMMIT_REJECT_BUSY              = 4'd1;
  localparam logic [3:0] COMMIT_REJECT_REVISION_CONFLICT = 4'd2;
  localparam logic [3:0] COMMIT_REJECT_LATE              = 4'd3;
  localparam logic [3:0] COMMIT_REJECT_REVISION_OVERFLOW = 4'd4;

  localparam logic signed [ACCUMULATOR_BITS-1:0] SAMPLE_MAXIMUM =
    (64'sd1 <<< (SAMPLE_BITS-1)) - 1;
  localparam logic signed [ACCUMULATOR_BITS-1:0] SAMPLE_MINIMUM =
    -(64'sd1 <<< (SAMPLE_BITS-1));

  logic signed [COEFFICIENT_BITS-1:0] bank0_ch0_i [0:TAPS-1];
  logic signed [COEFFICIENT_BITS-1:0] bank0_ch0_q [0:TAPS-1];
  logic signed [COEFFICIENT_BITS-1:0] bank0_ch1_i [0:TAPS-1];
  logic signed [COEFFICIENT_BITS-1:0] bank0_ch1_q [0:TAPS-1];
  logic signed [COEFFICIENT_BITS-1:0] bank1_ch0_i [0:TAPS-1];
  logic signed [COEFFICIENT_BITS-1:0] bank1_ch0_q [0:TAPS-1];
  logic signed [COEFFICIENT_BITS-1:0] bank1_ch1_i [0:TAPS-1];
  logic signed [COEFFICIENT_BITS-1:0] bank1_ch1_q [0:TAPS-1];

  logic [GAIN_SUM_BITS-1:0] bank0_ch0_l1;
  logic [GAIN_SUM_BITS-1:0] bank0_ch1_l1;
  logic [GAIN_SUM_BITS-1:0] bank1_ch0_l1;
  logic [GAIN_SUM_BITS-1:0] bank1_ch1_l1;
  logic [GAIN_SUM_BITS-1:0] write_old_pair_l1;
  logic [GAIN_SUM_BITS-1:0] write_new_pair_l1;
  logic [GAIN_SUM_BITS-1:0] write_current_l1;
  logic [GAIN_SUM_BITS-1:0] write_candidate_l1;
  logic                     write_address_valid;
  logic                     write_component_valid;
  logic                     write_gain_valid;

  logic signed [SAMPLE_BITS-1:0] history_ch0_i [0:TAPS-2];
  logic signed [SAMPLE_BITS-1:0] history_ch0_q [0:TAPS-2];
  logic signed [SAMPLE_BITS-1:0] history_ch1_i [0:TAPS-2];
  logic signed [SAMPLE_BITS-1:0] history_ch1_q [0:TAPS-2];

  logic signed [PRODUCT_BITS-1:0] product_ch0_ii [0:TAPS-1];
  logic signed [PRODUCT_BITS-1:0] product_ch0_qq [0:TAPS-1];
  logic signed [PRODUCT_BITS-1:0] product_ch0_iq [0:TAPS-1];
  logic signed [PRODUCT_BITS-1:0] product_ch0_qi [0:TAPS-1];
  logic signed [PRODUCT_BITS-1:0] product_ch1_ii [0:TAPS-1];
  logic signed [PRODUCT_BITS-1:0] product_ch1_qq [0:TAPS-1];
  logic signed [PRODUCT_BITS-1:0] product_ch1_iq [0:TAPS-1];
  logic signed [PRODUCT_BITS-1:0] product_ch1_qi [0:TAPS-1];

  logic product_valid;
  logic product_ready;
  logic sum_valid;
  logic sum_ready;
  logic result_valid;
  logic result_ready;
  logic [(4*SAMPLE_BITS)-1:0] product_raw_data;
  logic [1:0] product_bypass;
  logic [63:0] product_timestamp;
  logic [31:0] product_fraction_q32;
  logic [31:0] product_config_revision;
  logic [31:0] product_calibration_revision;
  logic [31:0] product_equalizer_revision;
  logic [3:0] product_channel_mask;
  logic [3:0] product_flags;
  logic product_discontinuity;
  logic product_block_boundary;

  logic signed [ACCUMULATOR_BITS-1:0] sum_accumulator_ch0_i;
  logic signed [ACCUMULATOR_BITS-1:0] sum_accumulator_ch0_q;
  logic signed [ACCUMULATOR_BITS-1:0] sum_accumulator_ch1_i;
  logic signed [ACCUMULATOR_BITS-1:0] sum_accumulator_ch1_q;
  logic [(4*SAMPLE_BITS)-1:0] sum_raw_data;
  logic [1:0] sum_bypass;
  logic [63:0] sum_timestamp;
  logic [31:0] sum_fraction_q32;
  logic [31:0] sum_config_revision;
  logic [31:0] sum_calibration_revision;
  logic [31:0] sum_equalizer_revision;
  logic [3:0] sum_channel_mask;
  logic [3:0] sum_flags;
  logic sum_discontinuity;
  logic sum_block_boundary;

  logic [(4*SAMPLE_BITS)-1:0] result_data;
  logic [63:0] result_timestamp;
  logic [31:0] result_fraction_q32;
  logic [31:0] result_config_revision;
  logic [31:0] result_calibration_revision;
  logic [31:0] result_equalizer_revision;
  logic [3:0] result_channel_mask;
  logic [3:0] result_flags;
  logic result_discontinuity;
  logic result_block_boundary;
  logic [3:0] result_clipping;

  logic signed [ACCUMULATOR_BITS-1:0] sum_ch0_i;
  logic signed [ACCUMULATOR_BITS-1:0] sum_ch0_q;
  logic signed [ACCUMULATOR_BITS-1:0] sum_ch1_i;
  logic signed [ACCUMULATOR_BITS-1:0] sum_ch1_q;
  logic signed [ACCUMULATOR_BITS-1:0] rounded_ch0_i;
  logic signed [ACCUMULATOR_BITS-1:0] rounded_ch0_q;
  logic signed [ACCUMULATOR_BITS-1:0] rounded_ch1_i;
  logic signed [ACCUMULATOR_BITS-1:0] rounded_ch1_q;
  logic signed [SAMPLE_BITS-1:0] filtered_ch0_i;
  logic signed [SAMPLE_BITS-1:0] filtered_ch0_q;
  logic signed [SAMPLE_BITS-1:0] filtered_ch1_i;
  logic signed [SAMPLE_BITS-1:0] filtered_ch1_q;
  logic [3:0] filtered_clipping;

  logic [63:0] pending_activation_timestamp;
  logic pending_immediate;
  logic success_sticky;
  logic commit_error_sticky;
  logic revision_conflict_sticky;
  logic late_sticky;
  logic busy_sticky;
  logic revision_overflow_sticky;
  logic input_fire;
  logic accepted_boundary;
  logic activation_due;
  logic activation_missed;
  logic effective_bank;
  logic [31:0] effective_revision;
  logic sample_seen;
  logic [63:0] last_sample_timestamp;
  logic [2:0] clipping_component_increment;

  integer tap_index;

  function automatic logic [COEFFICIENT_BITS:0] coefficient_magnitude(
    input logic signed [COEFFICIENT_BITS-1:0] value
  );
    logic signed [COEFFICIENT_BITS:0] extended;
    begin
      extended = {value[COEFFICIENT_BITS-1], value};
      coefficient_magnitude = extended < 0 ? -extended : extended;
    end
  endfunction

  function automatic logic signed [ACCUMULATOR_BITS-1:0] extend_product(
    input logic signed [PRODUCT_BITS-1:0] value
  );
    begin
      extend_product = {
        {(ACCUMULATOR_BITS-PRODUCT_BITS){value[PRODUCT_BITS-1]}}, value
      };
    end
  endfunction

  function automatic logic signed [ACCUMULATOR_BITS-1:0] round_nearest_even(
    input logic signed [ACCUMULATOR_BITS-1:0] value
  );
    logic negative;
    logic [ACCUMULATOR_BITS-1:0] magnitude;
    logic [ACCUMULATOR_BITS-1:0] quotient;
    logic [ACCUMULATOR_BITS-1:0] remainder;
    logic [ACCUMULATOR_BITS-1:0] half;
    logic [ACCUMULATOR_BITS-1:0] mask;
    begin
      if (FRACTION_BITS == 0) begin
        round_nearest_even = value;
      end else begin
        negative = value < 0;
        magnitude = negative ? (~$unsigned(value) + 1'b1) : $unsigned(value);
        mask = ({ACCUMULATOR_BITS{1'b1}} >> (ACCUMULATOR_BITS-FRACTION_BITS));
        half = {{(ACCUMULATOR_BITS-1){1'b0}}, 1'b1} << (FRACTION_BITS-1);
        quotient = magnitude >> FRACTION_BITS;
        remainder = magnitude & mask;
        if (remainder > half || (remainder == half && quotient[0]))
          quotient = quotient + 1'b1;
        round_nearest_even = negative ? -$signed(quotient) : $signed(quotient);
      end
    end
  endfunction

  initial begin
    if (TAPS < 2)
      $error("neptune_complex_equalizer requires at least two taps");
    if (FRACTION_BITS < 1 || FRACTION_BITS >= COEFFICIENT_BITS-1)
      $error("invalid equalizer coefficient fractional width");
    if (COEFFICIENT_COMPONENT_LIMIT < (1 << FRACTION_BITS))
      $error("equalizer coefficient limit must admit the unity reset image");
    if (GAIN_L1_LIMIT < (1 << FRACTION_BITS))
      $error("equalizer L1 limit must admit the unity reset image");
  end

  assign result_ready = !result_valid || m_ready;
  assign sum_ready = !sum_valid || result_ready;
  assign product_ready = !product_valid || sum_ready;
  assign s_ready = product_ready;
  assign input_fire = s_valid && s_ready;
  assign accepted_boundary = input_fire && s_block_boundary;
  assign activation_due = accepted_boundary && commit_pending &&
                          (pending_immediate ||
                           s_timestamp == pending_activation_timestamp);
  assign activation_missed = input_fire && commit_pending && !pending_immediate &&
                             (s_timestamp > pending_activation_timestamp ||
                              (s_timestamp == pending_activation_timestamp &&
                               !s_block_boundary));
  assign effective_bank = activation_due ? !active_bank : active_bank;
  assign effective_revision = activation_due ? active_revision + 32'd1 :
                                               active_revision;
  assign commit_ready = !commit_pending && !state_change_valid;
  assign clipping_component_increment =
    {2'd0, m_clipping[0]} + {2'd0, m_clipping[1]} +
    {2'd0, m_clipping[2]} + {2'd0, m_clipping[3]};

  always_comb begin
    commit_status = 32'd0;
    commit_status[0] = commit_pending;
    commit_status[1] = success_sticky;
    commit_status[2] = revision_conflict_sticky;
    commit_status[3] = commit_error_sticky;
    commit_status[4] = state_change_valid;
    commit_status[5] = late_sticky;
    commit_status[6] = busy_sticky;
    commit_status[7] = revision_overflow_sticky;
    commit_status[8] = commit_pending && pending_immediate;
    commit_status[9] = write_error_sticky;
    commit_status[10] = active_bank;
  end

  always_comb begin
    write_address_valid = write_address < TAPS;
    write_component_valid =
      coefficient_magnitude(write_i) <= COEFFICIENT_COMPONENT_LIMIT &&
      coefficient_magnitude(write_q) <= COEFFICIENT_COMPONENT_LIMIT;
    write_old_pair_l1 = '0;
    write_current_l1 = '0;
    if (write_address_valid) begin
      if (active_bank) begin
        if (write_channel) begin
          write_old_pair_l1 = coefficient_magnitude(bank0_ch1_i[write_address]) +
                              coefficient_magnitude(bank0_ch1_q[write_address]);
          write_current_l1 = bank0_ch1_l1;
        end else begin
          write_old_pair_l1 = coefficient_magnitude(bank0_ch0_i[write_address]) +
                              coefficient_magnitude(bank0_ch0_q[write_address]);
          write_current_l1 = bank0_ch0_l1;
        end
      end else begin
        if (write_channel) begin
          write_old_pair_l1 = coefficient_magnitude(bank1_ch1_i[write_address]) +
                              coefficient_magnitude(bank1_ch1_q[write_address]);
          write_current_l1 = bank1_ch1_l1;
        end else begin
          write_old_pair_l1 = coefficient_magnitude(bank1_ch0_i[write_address]) +
                              coefficient_magnitude(bank1_ch0_q[write_address]);
          write_current_l1 = bank1_ch0_l1;
        end
      end
    end
    write_new_pair_l1 = coefficient_magnitude(write_i) +
                        coefficient_magnitude(write_q);
    write_candidate_l1 = write_current_l1 - write_old_pair_l1 + write_new_pair_l1;
    write_gain_valid = write_candidate_l1 <= GAIN_L1_LIMIT;
  end

  always_comb begin
    sum_ch0_i = '0;
    sum_ch0_q = '0;
    sum_ch1_i = '0;
    sum_ch1_q = '0;
    for (tap_index = 0; tap_index < TAPS; tap_index = tap_index + 1) begin
      sum_ch0_i = sum_ch0_i + extend_product(product_ch0_ii[tap_index]) -
                  extend_product(product_ch0_qq[tap_index]);
      sum_ch0_q = sum_ch0_q + extend_product(product_ch0_iq[tap_index]) +
                  extend_product(product_ch0_qi[tap_index]);
      sum_ch1_i = sum_ch1_i + extend_product(product_ch1_ii[tap_index]) -
                  extend_product(product_ch1_qq[tap_index]);
      sum_ch1_q = sum_ch1_q + extend_product(product_ch1_iq[tap_index]) +
                  extend_product(product_ch1_qi[tap_index]);
    end
    rounded_ch0_i = round_nearest_even(sum_accumulator_ch0_i);
    rounded_ch0_q = round_nearest_even(sum_accumulator_ch0_q);
    rounded_ch1_i = round_nearest_even(sum_accumulator_ch1_i);
    rounded_ch1_q = round_nearest_even(sum_accumulator_ch1_q);

    filtered_clipping = 4'd0;
    if (rounded_ch0_i > SAMPLE_MAXIMUM) begin
      filtered_ch0_i = SAMPLE_MAXIMUM[SAMPLE_BITS-1:0];
      filtered_clipping[0] = 1'b1;
    end else if (rounded_ch0_i < SAMPLE_MINIMUM) begin
      filtered_ch0_i = SAMPLE_MINIMUM[SAMPLE_BITS-1:0];
      filtered_clipping[0] = 1'b1;
    end else begin
      filtered_ch0_i = rounded_ch0_i[SAMPLE_BITS-1:0];
    end
    if (rounded_ch0_q > SAMPLE_MAXIMUM) begin
      filtered_ch0_q = SAMPLE_MAXIMUM[SAMPLE_BITS-1:0];
      filtered_clipping[1] = 1'b1;
    end else if (rounded_ch0_q < SAMPLE_MINIMUM) begin
      filtered_ch0_q = SAMPLE_MINIMUM[SAMPLE_BITS-1:0];
      filtered_clipping[1] = 1'b1;
    end else begin
      filtered_ch0_q = rounded_ch0_q[SAMPLE_BITS-1:0];
    end
    if (rounded_ch1_i > SAMPLE_MAXIMUM) begin
      filtered_ch1_i = SAMPLE_MAXIMUM[SAMPLE_BITS-1:0];
      filtered_clipping[2] = 1'b1;
    end else if (rounded_ch1_i < SAMPLE_MINIMUM) begin
      filtered_ch1_i = SAMPLE_MINIMUM[SAMPLE_BITS-1:0];
      filtered_clipping[2] = 1'b1;
    end else begin
      filtered_ch1_i = rounded_ch1_i[SAMPLE_BITS-1:0];
    end
    if (rounded_ch1_q > SAMPLE_MAXIMUM) begin
      filtered_ch1_q = SAMPLE_MAXIMUM[SAMPLE_BITS-1:0];
      filtered_clipping[3] = 1'b1;
    end else if (rounded_ch1_q < SAMPLE_MINIMUM) begin
      filtered_ch1_q = SAMPLE_MINIMUM[SAMPLE_BITS-1:0];
      filtered_clipping[3] = 1'b1;
    end else begin
      filtered_ch1_q = rounded_ch1_q[SAMPLE_BITS-1:0];
    end
  end

  // Coefficient-bank control is independent of data-path stalls except that
  // activation is defined by an accepted boundary beat.
  always_ff @(posedge clk) begin : coefficient_control
    integer reset_tap;
    if (!rst_n) begin
      active_bank <= 1'b0;
      active_revision <= 32'd0;
      bank0_ch0_l1 <= 1 << FRACTION_BITS;
      bank0_ch1_l1 <= 1 << FRACTION_BITS;
      bank1_ch0_l1 <= 1 << FRACTION_BITS;
      bank1_ch1_l1 <= 1 << FRACTION_BITS;
      for (reset_tap = 0; reset_tap < TAPS; reset_tap = reset_tap + 1) begin
        bank0_ch0_i[reset_tap] <= reset_tap == 0 ? (1 << FRACTION_BITS) : 0;
        bank0_ch0_q[reset_tap] <= '0;
        bank0_ch1_i[reset_tap] <= reset_tap == 0 ? (1 << FRACTION_BITS) : 0;
        bank0_ch1_q[reset_tap] <= '0;
        bank1_ch0_i[reset_tap] <= reset_tap == 0 ? (1 << FRACTION_BITS) : 0;
        bank1_ch0_q[reset_tap] <= '0;
        bank1_ch1_i[reset_tap] <= reset_tap == 0 ? (1 << FRACTION_BITS) : 0;
        bank1_ch1_q[reset_tap] <= '0;
      end
      write_accepted <= 1'b0;
      write_rejected <= 1'b0;
      write_reject_reason <= WRITE_REJECT_NONE;
      write_error_sticky <= 1'b0;
      policy_reject_count <= 32'd0;
      commit_pending <= 1'b0;
      pending_activation_timestamp <= 64'd0;
      pending_immediate <= 1'b0;
      commit_accepted <= 1'b0;
      commit_rejected <= 1'b0;
      commit_reject_reason <= COMMIT_REJECT_NONE;
      success_sticky <= 1'b0;
      commit_error_sticky <= 1'b0;
      revision_conflict_sticky <= 1'b0;
      late_sticky <= 1'b0;
      busy_sticky <= 1'b0;
      revision_overflow_sticky <= 1'b0;
      activation_event <= 1'b0;
      activation_timestamp <= 64'd0;
      state_change_valid <= 1'b0;
      state_change_previous_revision <= 32'd0;
      state_change_new_revision <= 32'd0;
      state_change_activation_timestamp <= 64'd0;
      sample_seen <= 1'b0;
      last_sample_timestamp <= 64'd0;
    end else begin
      write_accepted <= 1'b0;
      write_rejected <= 1'b0;
      commit_accepted <= 1'b0;
      commit_rejected <= 1'b0;
      activation_event <= 1'b0;

      if (status_clear) begin
        write_error_sticky <= 1'b0;
        policy_reject_count <= 32'd0;
        write_reject_reason <= WRITE_REJECT_NONE;
        success_sticky <= 1'b0;
        commit_error_sticky <= 1'b0;
        revision_conflict_sticky <= 1'b0;
        late_sticky <= 1'b0;
        busy_sticky <= 1'b0;
        revision_overflow_sticky <= 1'b0;
        commit_reject_reason <= COMMIT_REJECT_NONE;
      end

      if (state_change_valid && state_change_ready)
        state_change_valid <= 1'b0;

      if (input_fire) begin
        sample_seen <= 1'b1;
        last_sample_timestamp <= s_timestamp;
      end

      if (write_enable) begin
        if (commit_pending) begin
          write_rejected <= 1'b1;
          write_reject_reason <= WRITE_REJECT_BUSY;
          write_error_sticky <= 1'b1;
        end else if (!write_address_valid) begin
          write_rejected <= 1'b1;
          write_reject_reason <= WRITE_REJECT_ADDRESS;
          write_error_sticky <= 1'b1;
        end else if (!write_component_valid) begin
          write_rejected <= 1'b1;
          write_reject_reason <= WRITE_REJECT_COMPONENT;
          write_error_sticky <= 1'b1;
          policy_reject_count <= policy_reject_count + 32'd1;
        end else if (!write_gain_valid) begin
          write_rejected <= 1'b1;
          write_reject_reason <= WRITE_REJECT_GAIN;
          write_error_sticky <= 1'b1;
          policy_reject_count <= policy_reject_count + 32'd1;
        end else begin
          write_accepted <= 1'b1;
          write_reject_reason <= WRITE_REJECT_NONE;
          if (active_bank) begin
            if (write_channel) begin
              bank0_ch1_i[write_address] <= write_i;
              bank0_ch1_q[write_address] <= write_q;
              bank0_ch1_l1 <= write_candidate_l1;
            end else begin
              bank0_ch0_i[write_address] <= write_i;
              bank0_ch0_q[write_address] <= write_q;
              bank0_ch0_l1 <= write_candidate_l1;
            end
          end else begin
            if (write_channel) begin
              bank1_ch1_i[write_address] <= write_i;
              bank1_ch1_q[write_address] <= write_q;
              bank1_ch1_l1 <= write_candidate_l1;
            end else begin
              bank1_ch0_i[write_address] <= write_i;
              bank1_ch0_q[write_address] <= write_q;
              bank1_ch0_l1 <= write_candidate_l1;
            end
          end
        end
      end

      if (commit_request) begin
        if (!commit_ready) begin
          commit_rejected <= 1'b1;
          commit_reject_reason <= COMMIT_REJECT_BUSY;
          commit_error_sticky <= 1'b1;
          busy_sticky <= 1'b1;
        end else if (expected_revision != active_revision) begin
          commit_rejected <= 1'b1;
          commit_reject_reason <= COMMIT_REJECT_REVISION_CONFLICT;
          commit_error_sticky <= 1'b1;
          revision_conflict_sticky <= 1'b1;
        end else if (active_revision == 32'hffff_ffff) begin
          commit_rejected <= 1'b1;
          commit_reject_reason <= COMMIT_REJECT_REVISION_OVERFLOW;
          commit_error_sticky <= 1'b1;
          revision_overflow_sticky <= 1'b1;
        end else if (requested_activation_timestamp != IMMEDIATE_TIMESTAMP &&
                     ((sample_seen &&
                       requested_activation_timestamp <= last_sample_timestamp) ||
                      (input_fire &&
                       requested_activation_timestamp <= s_timestamp))) begin
          commit_rejected <= 1'b1;
          commit_reject_reason <= COMMIT_REJECT_LATE;
          commit_error_sticky <= 1'b1;
          late_sticky <= 1'b1;
        end else begin
          commit_pending <= 1'b1;
          pending_activation_timestamp <= requested_activation_timestamp;
          pending_immediate <= requested_activation_timestamp == IMMEDIATE_TIMESTAMP;
          commit_accepted <= 1'b1;
        end
      end

      if (activation_due) begin
        active_bank <= !active_bank;
        active_revision <= active_revision + 32'd1;
        activation_timestamp <= s_timestamp;
        activation_event <= 1'b1;
        commit_pending <= 1'b0;
        pending_immediate <= 1'b0;
        success_sticky <= 1'b1;
        state_change_valid <= 1'b1;
        state_change_previous_revision <= active_revision;
        state_change_new_revision <= active_revision + 32'd1;
        state_change_activation_timestamp <= s_timestamp;
      end else if (activation_missed) begin
        commit_pending <= 1'b0;
        pending_immediate <= 1'b0;
        commit_rejected <= 1'b1;
        commit_reject_reason <= COMMIT_REJECT_LATE;
        commit_error_sticky <= 1'b1;
        late_sticky <= 1'b1;
      end
    end
  end

  // Three elastic stages split multiplier, reduction, and saturation timing. The
  // complete pipeline freezes under final-output backpressure, so no product,
  // sideband, or history entry can be duplicated or skipped.
  always_ff @(posedge clk) begin : fir_pipeline
    integer pipeline_tap;
    logic signed [SAMPLE_BITS-1:0] tap_ch0_i;
    logic signed [SAMPLE_BITS-1:0] tap_ch0_q;
    logic signed [SAMPLE_BITS-1:0] tap_ch1_i;
    logic signed [SAMPLE_BITS-1:0] tap_ch1_q;
    if (!rst_n) begin
      product_valid <= 1'b0;
      sum_valid <= 1'b0;
      result_valid <= 1'b0;
      for (pipeline_tap = 0; pipeline_tap < TAPS-1; pipeline_tap = pipeline_tap + 1) begin
        history_ch0_i[pipeline_tap] <= '0;
        history_ch0_q[pipeline_tap] <= '0;
        history_ch1_i[pipeline_tap] <= '0;
        history_ch1_q[pipeline_tap] <= '0;
      end
    end else begin
      if (result_ready) begin
        result_valid <= sum_valid;
        if (sum_valid) begin
          result_data <= {
            sum_bypass[1] ? sum_raw_data[(4*SAMPLE_BITS)-1:(3*SAMPLE_BITS)] : filtered_ch1_q,
            sum_bypass[1] ? sum_raw_data[(3*SAMPLE_BITS)-1:(2*SAMPLE_BITS)] : filtered_ch1_i,
            sum_bypass[0] ? sum_raw_data[(2*SAMPLE_BITS)-1:SAMPLE_BITS] : filtered_ch0_q,
            sum_bypass[0] ? sum_raw_data[SAMPLE_BITS-1:0] : filtered_ch0_i
          };
          result_clipping <= {
            sum_bypass[1] ? 2'b00 : filtered_clipping[3:2],
            sum_bypass[0] ? 2'b00 : filtered_clipping[1:0]
          };
          result_timestamp <= sum_timestamp;
          result_fraction_q32 <= sum_fraction_q32;
          result_config_revision <= sum_config_revision;
          result_calibration_revision <= sum_calibration_revision;
          result_equalizer_revision <= sum_equalizer_revision;
          result_channel_mask <= sum_channel_mask;
          result_flags <= sum_flags;
          result_discontinuity <= sum_discontinuity;
          result_block_boundary <= sum_block_boundary;
        end
      end

      if (sum_ready) begin
        sum_valid <= product_valid;
        if (product_valid) begin
          sum_accumulator_ch0_i <= sum_ch0_i;
          sum_accumulator_ch0_q <= sum_ch0_q;
          sum_accumulator_ch1_i <= sum_ch1_i;
          sum_accumulator_ch1_q <= sum_ch1_q;
          sum_raw_data <= product_raw_data;
          sum_bypass <= product_bypass;
          sum_timestamp <= product_timestamp;
          sum_fraction_q32 <= product_fraction_q32;
          sum_config_revision <= product_config_revision;
          sum_calibration_revision <= product_calibration_revision;
          sum_equalizer_revision <= product_equalizer_revision;
          sum_channel_mask <= product_channel_mask;
          sum_flags <= product_flags;
          sum_discontinuity <= product_discontinuity;
          sum_block_boundary <= product_block_boundary;
        end
      end

      if (product_ready) begin
        product_valid <= s_valid;
        if (s_valid) begin
          product_raw_data <= s_data;
          product_bypass <= s_bypass;
          product_timestamp <= s_timestamp;
          product_fraction_q32 <= s_fraction_q32;
          product_config_revision <= s_config_revision;
          product_calibration_revision <= s_calibration_revision;
          product_equalizer_revision <= effective_revision;
          product_channel_mask <= s_channel_mask;
          product_flags <= s_flags;
          product_discontinuity <= s_discontinuity;
          product_block_boundary <= s_block_boundary;

          for (pipeline_tap = 0; pipeline_tap < TAPS; pipeline_tap = pipeline_tap + 1) begin
            tap_ch0_i = pipeline_tap == 0 ? $signed(s_data[SAMPLE_BITS-1:0]) :
                         s_discontinuity ? '0 :
                                             history_ch0_i[pipeline_tap-1];
            tap_ch0_q = pipeline_tap == 0 ? $signed(s_data[(2*SAMPLE_BITS)-1:SAMPLE_BITS]) :
                         s_discontinuity ? '0 :
                                             history_ch0_q[pipeline_tap-1];
            tap_ch1_i = pipeline_tap == 0 ? $signed(s_data[(3*SAMPLE_BITS)-1:(2*SAMPLE_BITS)]) :
                         s_discontinuity ? '0 :
                                             history_ch1_i[pipeline_tap-1];
            tap_ch1_q = pipeline_tap == 0 ? $signed(s_data[(4*SAMPLE_BITS)-1:(3*SAMPLE_BITS)]) :
                         s_discontinuity ? '0 :
                                             history_ch1_q[pipeline_tap-1];
            if (effective_bank) begin
              product_ch0_ii[pipeline_tap] <= tap_ch0_i * bank1_ch0_i[pipeline_tap];
              product_ch0_qq[pipeline_tap] <= tap_ch0_q * bank1_ch0_q[pipeline_tap];
              product_ch0_iq[pipeline_tap] <= tap_ch0_i * bank1_ch0_q[pipeline_tap];
              product_ch0_qi[pipeline_tap] <= tap_ch0_q * bank1_ch0_i[pipeline_tap];
              product_ch1_ii[pipeline_tap] <= tap_ch1_i * bank1_ch1_i[pipeline_tap];
              product_ch1_qq[pipeline_tap] <= tap_ch1_q * bank1_ch1_q[pipeline_tap];
              product_ch1_iq[pipeline_tap] <= tap_ch1_i * bank1_ch1_q[pipeline_tap];
              product_ch1_qi[pipeline_tap] <= tap_ch1_q * bank1_ch1_i[pipeline_tap];
            end else begin
              product_ch0_ii[pipeline_tap] <= tap_ch0_i * bank0_ch0_i[pipeline_tap];
              product_ch0_qq[pipeline_tap] <= tap_ch0_q * bank0_ch0_q[pipeline_tap];
              product_ch0_iq[pipeline_tap] <= tap_ch0_i * bank0_ch0_q[pipeline_tap];
              product_ch0_qi[pipeline_tap] <= tap_ch0_q * bank0_ch0_i[pipeline_tap];
              product_ch1_ii[pipeline_tap] <= tap_ch1_i * bank0_ch1_i[pipeline_tap];
              product_ch1_qq[pipeline_tap] <= tap_ch1_q * bank0_ch1_q[pipeline_tap];
              product_ch1_iq[pipeline_tap] <= tap_ch1_i * bank0_ch1_q[pipeline_tap];
              product_ch1_qi[pipeline_tap] <= tap_ch1_q * bank0_ch1_i[pipeline_tap];
            end
          end

          if (s_discontinuity) begin
            for (pipeline_tap = 1; pipeline_tap < TAPS-1; pipeline_tap = pipeline_tap + 1) begin
              history_ch0_i[pipeline_tap] <= '0;
              history_ch0_q[pipeline_tap] <= '0;
              history_ch1_i[pipeline_tap] <= '0;
              history_ch1_q[pipeline_tap] <= '0;
            end
          end else begin
            for (pipeline_tap = TAPS-2; pipeline_tap > 0; pipeline_tap = pipeline_tap - 1) begin
              history_ch0_i[pipeline_tap] <= history_ch0_i[pipeline_tap-1];
              history_ch0_q[pipeline_tap] <= history_ch0_q[pipeline_tap-1];
              history_ch1_i[pipeline_tap] <= history_ch1_i[pipeline_tap-1];
              history_ch1_q[pipeline_tap] <= history_ch1_q[pipeline_tap-1];
            end
          end
          history_ch0_i[0] <= s_data[SAMPLE_BITS-1:0];
          history_ch0_q[0] <= s_data[(2*SAMPLE_BITS)-1:SAMPLE_BITS];
          history_ch1_i[0] <= s_data[(3*SAMPLE_BITS)-1:(2*SAMPLE_BITS)];
          history_ch1_q[0] <= s_data[(4*SAMPLE_BITS)-1:(3*SAMPLE_BITS)];
        end
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      clipping_sticky <= 1'b0;
      clipped_sample_count <= 64'd0;
      saturated_component_count <= 64'd0;
    end else if (status_clear) begin
      clipping_sticky <= 1'b0;
      clipped_sample_count <= 64'd0;
      saturated_component_count <= 64'd0;
    end else if (m_valid && m_ready && |m_clipping) begin
      clipping_sticky <= 1'b1;
      clipped_sample_count <= clipped_sample_count + 64'd1;
      saturated_component_count <= saturated_component_count +
                                   clipping_component_increment;
    end
  end

  assign m_valid = result_valid;
  assign m_data = result_data;
  assign m_timestamp = result_timestamp;
  assign m_fraction_q32 = result_fraction_q32;
  assign m_config_revision = result_config_revision;
  assign m_calibration_revision = result_calibration_revision;
  assign m_equalizer_revision = result_equalizer_revision;
  assign m_channel_mask = result_channel_mask;
  assign m_flags = result_flags;
  assign m_discontinuity = result_discontinuity;
  assign m_block_boundary = result_block_boundary;
  assign m_clipping = result_clipping;
endmodule
