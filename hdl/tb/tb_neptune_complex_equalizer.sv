`timescale 1ns/1ps
module tb_neptune_complex_equalizer;
  localparam integer TAPS = 4;
  localparam integer TOTAL_BEATS = 51;

  logic clk = 0;
  logic rst_n = 0;
  logic s_valid = 0;
  logic s_ready;
  logic [63:0] s_data = 0;
  logic [63:0] s_timestamp = 0;
  logic [31:0] s_fraction_q32 = 0;
  logic [31:0] s_config_revision = 0;
  logic [31:0] s_calibration_revision = 0;
  logic [3:0] s_channel_mask = 0;
  logic [3:0] s_flags = 0;
  logic s_discontinuity = 0;
  logic s_block_boundary = 0;
  logic [1:0] s_bypass = 0;

  logic m_valid;
  logic m_ready = 0;
  logic [63:0] m_data;
  logic [63:0] m_timestamp;
  logic [31:0] m_fraction_q32;
  logic [31:0] m_config_revision;
  logic [31:0] m_calibration_revision;
  logic [31:0] m_equalizer_revision;
  logic [3:0] m_channel_mask;
  logic [3:0] m_flags;
  logic m_discontinuity;
  logic m_block_boundary;
  logic [3:0] m_clipping;

  logic write_enable = 0;
  logic write_channel = 0;
  logic [1:0] write_address = 0;
  logic signed [17:0] write_i = 0;
  logic signed [17:0] write_q = 0;
  logic write_accepted;
  logic write_rejected;
  logic [3:0] write_reject_reason;
  logic write_error_sticky;
  logic [31:0] policy_reject_count;

  logic commit_request = 0;
  logic [31:0] expected_revision = 0;
  logic [63:0] requested_activation_timestamp = 0;
  logic commit_ready;
  logic commit_pending;
  logic commit_accepted;
  logic commit_rejected;
  logic [3:0] commit_reject_reason;
  logic [31:0] commit_status;
  logic active_bank;
  logic [31:0] active_revision;
  logic activation_event;
  logic [63:0] activation_timestamp;
  logic state_change_valid;
  logic state_change_ready = 0;
  logic [31:0] state_change_previous_revision;
  logic [31:0] state_change_new_revision;
  logic [63:0] state_change_activation_timestamp;
  logic status_clear = 0;
  logic clipping_sticky;
  logic [63:0] clipped_sample_count;
  logic [63:0] saturated_component_count;

  logic signed [17:0] reference_i [0:1][0:1][0:TAPS-1];
  logic signed [17:0] reference_q [0:1][0:1][0:TAPS-1];
  logic signed [15:0] reference_history_i [0:1][0:TAPS-2];
  logic signed [15:0] reference_history_q [0:1][0:TAPS-2];
  logic reference_bank = 0;
  logic [31:0] reference_revision = 0;
  logic reference_pending = 0;
  logic reference_immediate = 0;
  logic [63:0] reference_target = 0;

  wire [235:0] source_bundle = {
    s_data, s_timestamp, s_fraction_q32, s_config_revision,
    s_calibration_revision, s_channel_mask, s_flags, s_discontinuity,
    s_block_boundary, s_bypass
  };
  wire [269:0] output_bundle = {
    m_data, m_timestamp, m_fraction_q32, m_config_revision,
    m_calibration_revision, m_equalizer_revision, m_channel_mask, m_flags,
    m_discontinuity, m_block_boundary, m_clipping
  };
  logic [269:0] expected_bundle [0:TOTAL_BEATS-1];
  logic [235:0] held_source_bundle;
  logic [269:0] held_output_bundle;
  logic [127:0] held_state_event;
  logic previous_source_stall = 0;
  logic previous_output_stall = 0;
  integer write_count = 0;
  integer read_count = 0;
  integer activation_count = 0;
  integer held_source_checks = 0;
  integer held_output_checks = 0;
  integer expected_clipped_samples = 0;
  integer expected_clipped_components = 0;
  integer event_hold_checks = 0;
  integer sink_cycle = 0;
  logic sink_enable = 1'b0;

  always #5 clk = ~clk;

  neptune_complex_equalizer #(.TAPS(TAPS)) dut (.*);

  function automatic integer popcount4(input logic [3:0] value);
    begin
      popcount4 = value[0] + value[1] + value[2] + value[3];
    end
  endfunction

  function automatic signed [63:0] reference_round(
    input signed [63:0] value
  );
    logic negative;
    logic [63:0] magnitude;
    logic [63:0] quotient;
    logic [63:0] remainder;
    begin
      negative = value < 0;
      magnitude = negative ? (~$unsigned(value) + 1'b1) : $unsigned(value);
      quotient = magnitude >> 16;
      remainder = magnitude & 64'hffff;
      if (remainder > 64'h8000 ||
          (remainder == 64'h8000 && quotient[0]))
        quotient = quotient + 1'b1;
      reference_round = negative ? -$signed(quotient) : $signed(quotient);
    end
  endfunction

  task automatic reference_accept(output logic [63:0] data,
                                  output logic [3:0] clipping);
    integer channel;
    integer tap;
    integer shift_tap;
    logic signed [15:0] sample_i;
    logic signed [15:0] sample_q;
    logic signed [15:0] tap_i;
    logic signed [15:0] tap_q;
    logic signed [63:0] accumulator_i;
    logic signed [63:0] accumulator_q;
    logic signed [63:0] rounded_i;
    logic signed [63:0] rounded_q;
    logic signed [15:0] result_i [0:1];
    logic signed [15:0] result_q [0:1];
    begin
      clipping = 4'd0;
      if (s_discontinuity) begin
        for (channel = 0; channel < 2; channel = channel + 1) begin
          for (tap = 0; tap < TAPS-1; tap = tap + 1) begin
            reference_history_i[channel][tap] = 16'sd0;
            reference_history_q[channel][tap] = 16'sd0;
          end
        end
      end
      for (channel = 0; channel < 2; channel = channel + 1) begin
        accumulator_i = 0;
        accumulator_q = 0;
        for (tap = 0; tap < TAPS; tap = tap + 1) begin
          if (tap == 0) begin
            if (channel == 0) begin
              tap_i = $signed(s_data[15:0]);
              tap_q = $signed(s_data[31:16]);
            end else begin
              tap_i = $signed(s_data[47:32]);
              tap_q = $signed(s_data[63:48]);
            end
          end else begin
            tap_i = reference_history_i[channel][tap-1];
            tap_q = reference_history_q[channel][tap-1];
          end
          accumulator_i = accumulator_i +
            tap_i * reference_i[reference_bank][channel][tap] -
            tap_q * reference_q[reference_bank][channel][tap];
          accumulator_q = accumulator_q +
            tap_i * reference_q[reference_bank][channel][tap] +
            tap_q * reference_i[reference_bank][channel][tap];
        end
        rounded_i = reference_round(accumulator_i);
        rounded_q = reference_round(accumulator_q);
        if (s_bypass[channel]) begin
          result_i[channel] = channel == 0 ? s_data[15:0] : s_data[47:32];
          result_q[channel] = channel == 0 ? s_data[31:16] : s_data[63:48];
        end else begin
          if (rounded_i > 32767) begin
            result_i[channel] = 16'sh7fff;
            clipping[channel*2] = 1'b1;
          end else if (rounded_i < -32768) begin
            result_i[channel] = -16'sd32768;
            clipping[channel*2] = 1'b1;
          end else begin
            result_i[channel] = rounded_i[15:0];
          end
          if (rounded_q > 32767) begin
            result_q[channel] = 16'sh7fff;
            clipping[channel*2+1] = 1'b1;
          end else if (rounded_q < -32768) begin
            result_q[channel] = -16'sd32768;
            clipping[channel*2+1] = 1'b1;
          end else begin
            result_q[channel] = rounded_q[15:0];
          end
        end
      end
      data = {result_q[1], result_i[1], result_q[0], result_i[0]};
      for (channel = 0; channel < 2; channel = channel + 1) begin
        for (shift_tap = TAPS-2; shift_tap > 0; shift_tap = shift_tap - 1) begin
          reference_history_i[channel][shift_tap] =
            reference_history_i[channel][shift_tap-1];
          reference_history_q[channel][shift_tap] =
            reference_history_q[channel][shift_tap-1];
        end
        if (channel == 0) begin
          reference_history_i[channel][0] = s_data[15:0];
          reference_history_q[channel][0] = s_data[31:16];
        end else begin
          reference_history_i[channel][0] = s_data[47:32];
          reference_history_q[channel][0] = s_data[63:48];
        end
      end
    end
  endtask

  task automatic load_beat(input integer beat);
    logic signed [15:0] ch0_i;
    logic signed [15:0] ch0_q;
    logic signed [15:0] ch1_i;
    logic signed [15:0] ch1_q;
    begin
      ch0_i = ((beat * 3253 + 101) % 50001) - 25000;
      ch0_q = ((beat * 5197 + 307) % 50001) - 25000;
      ch1_i = ((beat * 7187 + 509) % 50001) - 25000;
      ch1_q = ((beat * 9109 + 701) % 50001) - 25000;
      if (beat >= 29 && beat <= 32) begin
        ch0_i = 16'sd30000;
        ch0_q = 16'sd30000;
        ch1_i = 16'sd30000;
        ch1_q = 16'sd30000;
      end
      s_data = {ch1_q, ch1_i, ch0_q, ch0_i};
      s_timestamp = 64'd1000 + beat;
      s_fraction_q32 = 32'h9e37_79b9 * beat + 32'h1357_9bdf;
      s_config_revision = 32'h1000_0000 + beat;
      s_calibration_revision = 32'h8000_0000 + beat * 3;
      s_channel_mask = (beat % 15) + 1;
      s_flags = (beat ^ (beat >> 2)) & 15;
      s_discontinuity = beat == 7 || beat == 33;
      s_block_boundary = (beat % 8) == 0;
      s_bypass = beat % 4;
      if (beat == 16 || beat == 32 || beat == 33 || beat == 34)
        s_bypass = 2'b00;
    end
  endtask

  task automatic write_coefficient(
    input logic channel,
    input logic [1:0] address,
    input logic signed [17:0] i_value,
    input logic signed [17:0] q_value,
    input logic should_accept,
    input logic [3:0] rejection
  );
    logic target_bank;
    begin
      @(negedge clk);
      write_channel = channel;
      write_address = address;
      write_i = i_value;
      write_q = q_value;
      write_enable = 1'b1;
      @(posedge clk); #1;
      if (should_accept) begin
        if (!write_accepted || write_rejected)
          $fatal(1, "legal coefficient write was rejected");
        target_bank = !active_bank;
        reference_i[target_bank][channel][address] = i_value;
        reference_q[target_bank][channel][address] = q_value;
      end else if (!write_rejected || write_accepted ||
                   write_reject_reason != rejection) begin
        $fatal(1, "coefficient write rejection mismatch: got %0d expected %0d",
               write_reject_reason, rejection);
      end
      @(negedge clk);
      write_enable = 1'b0;
    end
  endtask

  task automatic request_swap(input logic [31:0] revision,
                              input logic [63:0] target,
                              input logic should_accept,
                              input logic [3:0] rejection);
    begin
      @(negedge clk);
      expected_revision = revision;
      requested_activation_timestamp = target;
      commit_request = 1'b1;
      @(posedge clk); #1;
      if (should_accept) begin
        if (!commit_accepted || commit_rejected || !commit_pending)
          $fatal(1, "legal equalizer commit was rejected");
        reference_pending = 1'b1;
        reference_immediate = target == 64'hffff_ffff_ffff_ffff;
        reference_target = target;
      end else if (!commit_rejected || commit_accepted ||
                   commit_reject_reason != rejection) begin
        $fatal(1, "equalizer commit rejection mismatch: got %0d expected %0d",
               commit_reject_reason, rejection);
      end
      @(negedge clk);
      commit_request = 1'b0;
    end
  endtask

  task automatic clear_status_registers;
    begin
      @(negedge clk); status_clear = 1'b1;
      @(posedge clk); #1;
      @(negedge clk); status_clear = 1'b0;
    end
  endtask

  task automatic acknowledge_state_event;
    begin
      if (!state_change_valid)
        $fatal(1, "expected equalizer state-change event is absent");
      held_state_event = {
        state_change_previous_revision,
        state_change_new_revision,
        state_change_activation_timestamp
      };
      repeat (5) begin
        @(posedge clk); #1;
        if (!state_change_valid || {
              state_change_previous_revision,
              state_change_new_revision,
              state_change_activation_timestamp
            } !== held_state_event)
          $fatal(1, "backpressured state-change event changed or vanished");
        event_hold_checks = event_hold_checks + 1;
      end
      @(negedge clk); state_change_ready = 1'b1;
      @(posedge clk); #1;
      @(negedge clk); state_change_ready = 1'b0;
      @(posedge clk); #1;
      if (state_change_valid)
        $fatal(1, "state-change event did not complete its handshake");
    end
  endtask

  task automatic send_beat(input integer beat);
    logic accepted;
    begin
      repeat ((beat * 7) % 3) @(negedge clk);
      @(negedge clk);
      load_beat(beat);
      s_valid = 1'b1;
      accepted = 1'b0;
      while (!accepted) begin
        @(posedge clk);
        accepted = s_ready;
      end
      @(negedge clk);
      s_valid = 1'b0;
    end
  endtask

  task automatic send_range(input integer first_beat,
                            input integer last_beat);
    integer beat;
    begin
      for (beat = first_beat; beat <= last_beat; beat = beat + 1)
        send_beat(beat);
    end
  endtask

  task automatic drain_outputs;
    integer timeout;
    begin
      timeout = 0;
      while (read_count != write_count && timeout < 1000) begin
        @(posedge clk);
        timeout = timeout + 1;
      end
      if (read_count != write_count)
        $fatal(1, "equalizer output drain timed out");
      @(posedge clk); #1;
    end
  endtask

  // Deterministic but adversarial sink backpressure. Long hold intervals make
  // both elastic stages fill, exercising source backpressure and stability.
  always @(negedge clk) begin
    if (!rst_n || !sink_enable) begin
      m_ready <= 1'b0;
      sink_cycle <= 0;
    end else begin
      sink_cycle <= sink_cycle + 1;
      m_ready <= (sink_cycle % 17) >= 12;
    end
  end

  always @(posedge clk) begin : scoreboard
    logic [63:0] reference_data;
    logic [3:0] reference_clipping;
    logic [269:0] next_expected;
    if (rst_n) begin
      if (previous_source_stall) begin
        if (source_bundle !== held_source_bundle)
          $fatal(1, "source payload/control changed under backpressure");
        held_source_checks = held_source_checks + 1;
      end
      if (previous_output_stall) begin
        if (output_bundle !== held_output_bundle)
          $fatal(1, "equalizer output changed under backpressure");
        held_output_checks = held_output_checks + 1;
      end
      previous_source_stall = s_valid && !s_ready;
      previous_output_stall = m_valid && !m_ready;
      held_source_bundle = source_bundle;
      held_output_bundle = output_bundle;

      if (s_valid && s_ready) begin
        if (reference_pending &&
            (reference_immediate || s_timestamp >= reference_target)) begin
          if (!s_block_boundary ||
              (!reference_immediate && s_timestamp != reference_target)) begin
            reference_pending = 1'b0;
          end else begin
            reference_bank = !reference_bank;
            reference_revision = reference_revision + 32'd1;
            reference_pending = 1'b0;
          end
        end
        reference_accept(reference_data, reference_clipping);
        next_expected = {
          reference_data, s_timestamp, s_fraction_q32, s_config_revision,
          s_calibration_revision, reference_revision, s_channel_mask, s_flags,
          s_discontinuity, s_block_boundary, reference_clipping
        };
        if (write_count >= TOTAL_BEATS)
          $fatal(1, "scoreboard input overflow");
        expected_bundle[write_count] = next_expected;
        write_count = write_count + 1;
      end

      if (m_valid && m_ready) begin
        if (read_count >= write_count)
          $fatal(1, "equalizer emitted an unowned output beat");
        if (output_bundle !== expected_bundle[read_count]) begin
          $display("actual   = %h", output_bundle);
          $display("expected = %h", expected_bundle[read_count]);
          $fatal(1, "equalizer output mismatch at beat %0d", read_count);
        end
        if (m_timestamp == 64'd1032 &&
            (m_data !== 64'h7fff_7fff_7fff_7fff || m_clipping !== 4'b1111))
          $fatal(1, "maximum-gain clipping vector mismatch");
        // Beat 32 is a large pre-gap sample.  Beat 33 starts a new epoch while
        // the active bank has four half-scale taps.  These fixed values prove
        // that the boundary uses no pre-gap history and that beat 34 uses only
        // the boundary sample as its delayed contribution, for both channels.
        if (m_timestamp == 64'd1033 &&
            (m_data !== 64'hd1b2_18c2_f9c2_ddb8 || m_clipping !== 4'b0000 ||
             !m_discontinuity))
          $fatal(1, "discontinuity boundary retained pre-gap FIR history: data=%h clipping=%b discontinuity=%b",
                 m_data, m_clipping, m_discontinuity);
        if (m_timestamp == 64'd1034 &&
            (m_data !== 64'hb52e_3f8e_fdac_c1ca || m_clipping !== 4'b0000 ||
             m_discontinuity))
          $fatal(1, "post-discontinuity FIR warm-up retained pre-gap history: data=%h clipping=%b discontinuity=%b",
                 m_data, m_clipping, m_discontinuity);
        if (|m_clipping)
          expected_clipped_samples = expected_clipped_samples + 1;
        expected_clipped_components = expected_clipped_components +
                                       popcount4(m_clipping);
        read_count = read_count + 1;
      end

      if (activation_event)
        activation_count = activation_count + 1;
    end
  end

  initial begin : test
    integer bank;
    integer channel;
    integer tap;
    for (bank = 0; bank < 2; bank = bank + 1) begin
      for (channel = 0; channel < 2; channel = channel + 1) begin
        for (tap = 0; tap < TAPS; tap = tap + 1) begin
          reference_i[bank][channel][tap] = tap == 0 ? 18'sd65536 : 18'sd0;
          reference_q[bank][channel][tap] = 18'sd0;
        end
        for (tap = 0; tap < TAPS-1; tap = tap + 1) begin
          reference_history_i[channel][tap] = 16'sd0;
          reference_history_q[channel][tap] = 16'sd0;
        end
      end
    end

    repeat (3) @(posedge clk);
    @(negedge clk); rst_n = 1'b1;
    sink_enable = 1'b1;

    // Bounds are inclusive and are checked before an inactive-bank write.
    write_coefficient(0, 1, 18'sd70000, 0, 0, 3);
    write_coefficient(0, 1, 18'sd65536, 0, 1, 0);
    write_coefficient(0, 2, 18'sd1, 0, 0, 4);
    if (!write_error_sticky || policy_reject_count != 2)
      $fatal(1, "coefficient policy telemetry is incorrect");
    write_coefficient(0, 1, 0, 0, 1, 0);
    clear_status_registers();
    if (write_error_sticky || policy_reject_count != 0)
      $fatal(1, "coefficient policy telemetry did not clear");

    // Bank 1: RX0 moving average; RX1 has a delayed +j term.
    for (tap = 0; tap < TAPS; tap = tap + 1) begin
      write_coefficient(0, tap[1:0], 0, 0, 1, 0);
      write_coefficient(1, tap[1:0], 0, 0, 1, 0);
    end
    write_coefficient(0, 0, 18'sd32768, 0, 1, 0);
    write_coefficient(0, 1, 18'sd32768, 0, 1, 0);
    write_coefficient(1, 0, 18'sd32768, 0, 1, 0);
    write_coefficient(1, 1, 0, 18'sd32768, 1, 0);

    request_swap(1, 64'd1016, 0, 2);
    clear_status_registers();
    request_swap(0, 64'd1016, 1, 0);
    write_coefficient(0, 2, 18'sd1, 0, 0, 1);
    send_range(0, 23);
    drain_outputs();
    if (active_bank != 1 || active_revision != 1 || activation_timestamp != 1016)
      $fatal(1, "first exact-boundary bank swap failed");
    if (!state_change_valid || state_change_previous_revision != 0 ||
        state_change_new_revision != 1 ||
        state_change_activation_timestamp != 1016)
      $fatal(1, "first equalizer state-change event is incorrect");
    acknowledge_state_event();
    clear_status_registers();

    // Bank 0: four half-scale real taps reach the maximum admitted L1 gain.
    // Beats 29 through 32 force all four scalar outputs to saturate at the
    // swap, while beat 33 starts a clean FIR epoch for both channels.  The
    // fixed beat-34 check above also proves the deeper pre-gap entries were
    // cleared instead of merely ignored on the boundary beat.
    for (tap = 0; tap < TAPS; tap = tap + 1) begin
      write_coefficient(0, tap[1:0], 0, 0, 1, 0);
      write_coefficient(1, tap[1:0], 0, 0, 1, 0);
    end
    for (tap = 0; tap < TAPS; tap = tap + 1) begin
      write_coefficient(0, tap[1:0], 18'sd32768, 0, 1, 0);
      write_coefficient(1, tap[1:0], 18'sd32768, 0, 1, 0);
    end
    request_swap(1, 64'd1032, 1, 0);
    send_range(24, 47);
    drain_outputs();
    if (active_bank != 0 || active_revision != 2 || activation_timestamp != 1032)
      $fatal(1, "second exact-boundary bank swap failed");
    acknowledge_state_event();

    // A target that lands on a non-boundary sample fails closed and never
    // changes the active bank or the sample-side revision.
    request_swap(2, 64'd1049, 1, 0);
    send_range(48, 50);
    drain_outputs();
    if (commit_reject_reason != 3 || commit_pending ||
        active_bank != 0 || active_revision != 2 || !commit_status[5])
      $fatal(1, "missed equalizer boundary did not fail closed");
    request_swap(2, 64'd1050, 0, 3);

    if (write_count != TOTAL_BEATS || read_count != TOTAL_BEATS)
      $fatal(1, "equalizer lost or duplicated beats");
    if (activation_count != 2)
      $fatal(1, "equalizer activation pulse count mismatch: %0d", activation_count);
    if (!clipping_sticky || expected_clipped_samples == 0 ||
        clipped_sample_count != expected_clipped_samples ||
        saturated_component_count != expected_clipped_components)
      $fatal(1, "equalizer clipping counters mismatch");
    if (held_source_checks == 0 || held_output_checks == 0 || event_hold_checks != 10)
      $fatal(1, "adversarial backpressure coverage was not reached");

    $display("tb_neptune_complex_equalizer PASS beats=%0d source_holds=%0d output_holds=%0d clipped_samples=%0d clipped_components=%0d",
             read_count, held_source_checks, held_output_checks,
             expected_clipped_samples, expected_clipped_components);
    $finish;
  end
endmodule
