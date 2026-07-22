`timescale 1ns/1ps
module tb_neptune_dual_correction_pipeline;
  localparam integer TOTAL_BEATS = 600;
  localparam integer FULL_RATE_BEATS = 80;

  logic clk = 0;
  logic rst_n = 0;
  logic s_valid = 0;
  logic s_ready;
  logic [63:0] s_data = 0;
  logic [63:0] s_timestamp = 0;
  logic [31:0] s_fraction_q32 = 0;
  logic [31:0] s_config_revision = 0;
  logic [31:0] s_calibration_revision = 0;
  logic [31:0] s_device_state_revision = 0;
  logic [31:0] s_state_flags = 0;
  logic [3:0] s_channel_mask = 0;
  logic [3:0] s_flags = 0;
  logic s_discontinuity = 0;
  logic s_egress_channel = 0;

  logic [1:0] dc_bypass = 0;
  logic signed [15:0] rx0_dc_i = 0;
  logic signed [15:0] rx0_dc_q = 0;
  logic signed [15:0] rx1_dc_i = 0;
  logic signed [15:0] rx1_dc_q = 0;
  logic [1:0] iq_bypass = 0;
  logic signed [15:0] rx0_a_i = 0;
  logic signed [15:0] rx0_a_q = 0;
  logic signed [15:0] rx0_b_i = 0;
  logic signed [15:0] rx0_b_q = 0;
  logic signed [15:0] rx1_a_i = 0;
  logic signed [15:0] rx1_a_q = 0;
  logic signed [15:0] rx1_b_i = 0;
  logic signed [15:0] rx1_b_q = 0;
  logic [1:0] channel_cal_bypass = 0;
  logic signed [15:0] rx0_gain_i = 0;
  logic signed [15:0] rx0_gain_q = 0;
  logic signed [15:0] rx1_gain_i = 0;
  logic signed [15:0] rx1_gain_q = 0;

  logic m_valid;
  logic m_ready = 0;
  logic [63:0] m_data;
  logic [63:0] m_timestamp;
  logic [31:0] m_fraction_q32;
  logic [31:0] m_config_revision;
  logic [31:0] m_calibration_revision;
  logic [31:0] m_device_state_revision;
  logic [31:0] m_state_flags;
  logic [3:0] m_channel_mask;
  logic [3:0] m_flags;
  logic m_discontinuity;
  logic m_egress_channel;
  logic [3:0] m_clipping;

  logic signed [15:0] ref_dc0_i;
  logic signed [15:0] ref_dc0_q;
  logic signed [15:0] ref_dc1_i;
  logic signed [15:0] ref_dc1_q;
  logic [1:0] ref_dc0_clipping;
  logic [1:0] ref_dc1_clipping;
  logic signed [15:0] ref_iq0_i;
  logic signed [15:0] ref_iq0_q;
  logic signed [15:0] ref_iq1_i;
  logic signed [15:0] ref_iq1_q;
  logic [1:0] ref_iq0_clipping;
  logic [1:0] ref_iq1_clipping;
  logic signed [15:0] ref_cal0_i;
  logic signed [15:0] ref_cal0_q;
  logic signed [15:0] ref_cal1_i;
  logic signed [15:0] ref_cal1_q;
  logic [1:0] ref_cal0_clipping;
  logic [1:0] ref_cal1_clipping;
  logic [3:0] ref_dc_clipping;
  logic [3:0] ref_iq_clipping;
  logic [3:0] ref_cal_clipping;
  logic [3:0] ref_clipping;
  logic [63:0] ref_data;

  // These packed bundles make every payload, metadata, and configuration
  // stability comparison a single four-state equality check.
  wire [559:0] source_bundle = {
    s_data, s_timestamp, s_fraction_q32, s_config_revision,
    s_calibration_revision, s_device_state_revision, s_state_flags,
    s_channel_mask, s_flags, s_discontinuity,
    s_egress_channel,
    dc_bypass, rx0_dc_i, rx0_dc_q, rx1_dc_i, rx1_dc_q,
    iq_bypass, rx0_a_i, rx0_a_q, rx0_b_i, rx0_b_q,
    rx1_a_i, rx1_a_q, rx1_b_i, rx1_b_q,
    channel_cal_bypass, rx0_gain_i, rx0_gain_q, rx1_gain_i, rx1_gain_q
  };
  wire [301:0] output_bundle = {
    m_data, m_timestamp, m_fraction_q32, m_config_revision,
    m_calibration_revision, m_device_state_revision, m_state_flags,
    m_channel_mask, m_flags, m_discontinuity,
    m_egress_channel,
    m_clipping
  };
  wire [301:0] reference_bundle = {
    ref_data, s_timestamp, s_fraction_q32, s_config_revision,
    s_calibration_revision, s_device_state_revision, s_state_flags,
    s_channel_mask, s_flags, s_discontinuity,
    s_egress_channel,
    ref_clipping
  };

  logic [301:0] expected_bundle [0:TOTAL_BEATS-1];
  integer expected_accept_cycle [0:TOTAL_BEATS-1];
  logic [559:0] held_source_bundle;
  logic [301:0] held_output_bundle;
  logic previous_source_stall = 0;
  logic previous_output_stall = 0;
  logic input_accepted = 0;
  integer write_count = 0;
  integer read_count = 0;
  integer cycle_count = 0;
  integer next_source = 0;
  integer stalled_cycles = 0;
  integer held_output_checks = 0;
  integer expected_clipping_components = 0;
  integer observed_clipping_components = 0;
  logic saw_input_backpressure = 0;
  logic saw_clipped_output_stall = 0;
  logic saw_dc_clipping = 0;
  logic saw_iq_clipping = 0;
  logic saw_cal_clipping = 0;
  logic [31:0] source_lfsr = 32'h1ace_b00c;
  logic [31:0] sink_lfsr = 32'hc001_d00d;

  always #5 clk = ~clk;

  neptune_dual_correction_pipeline dut (.*);

  // The reference is exactly the original combinational correction chain.
  // Its value is queued only when the DUT accepts an input beat.
  neptune_dc_correct reference_dc0 (
    .bypass(dc_bypass[0]),
    .sample_i(s_data[15:0]), .sample_q(s_data[31:16]),
    .dc_i(rx0_dc_i), .dc_q(rx0_dc_q),
    .corrected_i(ref_dc0_i), .corrected_q(ref_dc0_q),
    .clipping(ref_dc0_clipping), .clipped()
  );
  neptune_dc_correct reference_dc1 (
    .bypass(dc_bypass[1]),
    .sample_i(s_data[47:32]), .sample_q(s_data[63:48]),
    .dc_i(rx1_dc_i), .dc_q(rx1_dc_q),
    .corrected_i(ref_dc1_i), .corrected_q(ref_dc1_q),
    .clipping(ref_dc1_clipping), .clipped()
  );
  neptune_widely_linear_correct reference_iq0 (
    .bypass(iq_bypass[0]),
    .sample_i(ref_dc0_i), .sample_q(ref_dc0_q),
    .a_i(rx0_a_i), .a_q(rx0_a_q), .b_i(rx0_b_i), .b_q(rx0_b_q),
    .corrected_i(ref_iq0_i), .corrected_q(ref_iq0_q),
    .clipping(ref_iq0_clipping), .clipped()
  );
  neptune_widely_linear_correct reference_iq1 (
    .bypass(iq_bypass[1]),
    .sample_i(ref_dc1_i), .sample_q(ref_dc1_q),
    .a_i(rx1_a_i), .a_q(rx1_a_q), .b_i(rx1_b_i), .b_q(rx1_b_q),
    .corrected_i(ref_iq1_i), .corrected_q(ref_iq1_q),
    .clipping(ref_iq1_clipping), .clipped()
  );
  neptune_widely_linear_correct reference_cal0 (
    .bypass(channel_cal_bypass[0]),
    .sample_i(ref_iq0_i), .sample_q(ref_iq0_q),
    .a_i(rx0_gain_i), .a_q(rx0_gain_q), .b_i(16'sd0), .b_q(16'sd0),
    .corrected_i(ref_cal0_i), .corrected_q(ref_cal0_q),
    .clipping(ref_cal0_clipping), .clipped()
  );
  neptune_widely_linear_correct reference_cal1 (
    .bypass(channel_cal_bypass[1]),
    .sample_i(ref_iq1_i), .sample_q(ref_iq1_q),
    .a_i(rx1_gain_i), .a_q(rx1_gain_q), .b_i(16'sd0), .b_q(16'sd0),
    .corrected_i(ref_cal1_i), .corrected_q(ref_cal1_q),
    .clipping(ref_cal1_clipping), .clipped()
  );

  assign ref_dc_clipping = {
    ref_dc1_clipping[1], ref_dc1_clipping[0],
    ref_dc0_clipping[1], ref_dc0_clipping[0]
  };
  assign ref_iq_clipping = {
    ref_iq1_clipping[1], ref_iq1_clipping[0],
    ref_iq0_clipping[1], ref_iq0_clipping[0]
  };
  assign ref_cal_clipping = {
    ref_cal1_clipping[1], ref_cal1_clipping[0],
    ref_cal0_clipping[1], ref_cal0_clipping[0]
  };
  assign ref_clipping = ref_dc_clipping | ref_iq_clipping |
                        ref_cal_clipping;
  assign ref_data = {ref_cal1_q, ref_cal1_i, ref_cal0_q, ref_cal0_i};

  function automatic integer popcount4(input logic [3:0] value);
    begin
      popcount4 = value[0] + value[1] + value[2] + value[3];
    end
  endfunction

  task automatic load_beat(input integer beat);
    begin
      s_data[15:0] = beat * 16'd7919 + 16'h1234;
      s_data[31:16] = beat * 16'd3571 + 16'h8a51;
      s_data[47:32] = beat * 16'd6151 + 16'h4c3d;
      s_data[63:48] = beat * 16'd2377 + 16'he197;
      s_timestamp = 64'h0123_4567_0000_0000 + beat * 64'd97;
      s_fraction_q32 = 32'h9e37_79b9 * beat + 32'h1357_9bdf;
      s_config_revision = 32'h1000_0000 + beat;
      s_calibration_revision = 32'h8000_0000 + beat * 3;
      s_channel_mask = (beat % 15) + 1;
      s_flags = (beat ^ (beat >> 4)) & 15;
      s_discontinuity = (beat % 17) == 0 || (beat % 41) == 7;
      s_egress_channel = beat[0];

      dc_bypass = beat % 4;
      rx0_dc_i = ((beat * 3253) % 65536) - 32768;
      rx0_dc_q = ((beat * 5197 + 73) % 65536) - 32768;
      rx1_dc_i = ((beat * 7187 + 151) % 65536) - 32768;
      rx1_dc_q = ((beat * 9109 + 313) % 65536) - 32768;

      iq_bypass = (beat / 2) % 4;
      rx0_a_i = ((beat * 1871 + 32767) % 65536) - 32768;
      rx0_a_q = ((beat * 2381 + 16384) % 65536) - 32768;
      rx0_b_i = ((beat * 3469 + 8192) % 65536) - 32768;
      rx0_b_q = ((beat * 4567 + 4096) % 65536) - 32768;
      rx1_a_i = ((beat * 5651 + 32767) % 65536) - 32768;
      rx1_a_q = ((beat * 6761 + 16384) % 65536) - 32768;
      rx1_b_i = ((beat * 7873 + 8192) % 65536) - 32768;
      rx1_b_q = ((beat * 8923 + 4096) % 65536) - 32768;

      channel_cal_bypass = (beat / 3) % 4;
      rx0_gain_i = ((beat * 1091 + 32767) % 65536) - 32768;
      rx0_gain_q = ((beat * 2081 + 24576) % 65536) - 32768;
      rx1_gain_i = ((beat * 3083 + 32767) % 65536) - 32768;
      rx1_gain_q = ((beat * 4091 + 24576) % 65536) - 32768;

      case (beat)
        0: begin
          // Exact raw bypass on both channels.
          dc_bypass = 2'b11;
          iq_bypass = 2'b11;
          channel_cal_bypass = 2'b11;
          s_data = 64'h8000_7fff_ffff_0001;
        end
        1: begin
          // Force all four scalar components to clip in the DC stage.
          dc_bypass = 2'b00;
          iq_bypass = 2'b11;
          channel_cal_bypass = 2'b11;
          s_data = 64'h8000_7fff_8000_7fff;
          rx0_dc_i = 16'sh8000;
          rx0_dc_q = 16'sh7fff;
          rx1_dc_i = 16'sh8000;
          rx1_dc_q = 16'sh7fff;
        end
        2: begin
          // Force clipping in the widely-linear IQ stage only.
          dc_bypass = 2'b11;
          iq_bypass = 2'b00;
          channel_cal_bypass = 2'b11;
          s_data = {16'sd30000, 16'sd30000,
                    -16'sd30000, 16'sd30000};
          rx0_a_i = 16'sh7fff;
          rx0_a_q = 16'sd0;
          rx0_b_i = 16'sh7fff;
          rx0_b_q = 16'sd0;
          rx1_a_i = 16'sh7fff;
          rx1_a_q = 16'sd0;
          rx1_b_i = 16'sh7fff;
          rx1_b_q = 16'sd0;
        end
        3: begin
          // Force clipping in channel calibration only.
          dc_bypass = 2'b11;
          iq_bypass = 2'b11;
          channel_cal_bypass = 2'b00;
          s_data = {16'sd30000, -16'sd30000,
                    -16'sd30000, 16'sd30000};
          rx0_gain_i = 16'sh7fff;
          rx0_gain_q = 16'sh7fff;
          rx1_gain_i = 16'sh7fff;
          rx1_gain_q = -16'sd32767;
        end
        default: begin end
      endcase
    end
  endtask

  // Protocol-correct source.  Once valid is asserted, the complete sample,
  // metadata, and coefficient bundle remains unchanged until acceptance.
  always @(negedge clk) begin
    if (!rst_n) begin
      s_valid = 1'b0;
      next_source = 0;
      source_lfsr = 32'h1ace_b00c;
    end else begin
      source_lfsr = {source_lfsr[30:0],
                     source_lfsr[31] ^ source_lfsr[21] ^
                     source_lfsr[1] ^ source_lfsr[0]};
      if (input_accepted) begin
        next_source = next_source + 1;
        s_valid = 1'b0;
      end
      if (!s_valid && next_source < TOTAL_BEATS &&
          (next_source < FULL_RATE_BEATS || source_lfsr[2:0] != 3'b000)) begin
        load_beat(next_source);
        s_valid = 1'b1;
      end
    end
  end

  // Guaranteed full-rate opening followed by pseudo-random and eleven-cycle
  // deterministic stalls.  Once all inputs are accepted, drain without delay.
  always @(negedge clk) begin
    if (!rst_n) begin
      m_ready = 1'b0;
      sink_lfsr = 32'hc001_d00d;
    end else begin
      sink_lfsr = {sink_lfsr[30:0],
                   sink_lfsr[31] ^ sink_lfsr[28] ^
                   sink_lfsr[3] ^ sink_lfsr[0]};
      if (write_count == TOTAL_BEATS)
        m_ready = 1'b1;
      else if (cycle_count < 100)
        m_ready = 1'b1;
      else if ((cycle_count % 43) < 11)
        m_ready = 1'b0;
      else
        m_ready = |sink_lfsr[2:0];
    end
  end

  always @(posedge clk) begin
    if (!rst_n) begin
      write_count = 0;
      read_count = 0;
      cycle_count = 0;
      previous_source_stall = 1'b0;
      previous_output_stall = 1'b0;
      input_accepted = 1'b0;
      stalled_cycles = 0;
      held_output_checks = 0;
      expected_clipping_components = 0;
      observed_clipping_components = 0;
      saw_input_backpressure = 1'b0;
      saw_clipped_output_stall = 1'b0;
      saw_dc_clipping = 1'b0;
      saw_iq_clipping = 1'b0;
      saw_cal_clipping = 1'b0;
    end else begin
      cycle_count = cycle_count + 1;
      // Capture the pre-edge ready/valid decision for the source driver.  The
      // combinational ready chain can legitimately change after this edge as
      // pipeline registers advance.
      input_accepted = s_valid && s_ready;

      if (previous_source_stall && source_bundle !== held_source_bundle)
        $fatal(1, "source changed while backpressured at cycle %0d", cycle_count);
      if (previous_output_stall) begin
        if (!m_valid || output_bundle !== held_output_bundle)
          $fatal(1, "output changed while backpressured at cycle %0d", cycle_count);
        held_output_checks = held_output_checks + 1;
      end

      previous_source_stall = s_valid && !s_ready;
      if (previous_source_stall) begin
        held_source_bundle = source_bundle;
        saw_input_backpressure = 1'b1;
      end
      previous_output_stall = m_valid && !m_ready;
      if (previous_output_stall) begin
        held_output_bundle = output_bundle;
        stalled_cycles = stalled_cycles + 1;
        if (|m_clipping)
          saw_clipped_output_stall = 1'b1;
      end

      if (s_valid && s_ready) begin
        if (write_count >= TOTAL_BEATS)
          $fatal(1, "accepted too many input beats");
        expected_bundle[write_count] = reference_bundle;
        expected_accept_cycle[write_count] = cycle_count;
        expected_clipping_components = expected_clipping_components +
                                       popcount4(ref_clipping);
        if (|ref_dc_clipping) saw_dc_clipping = 1'b1;
        if (|ref_iq_clipping) saw_iq_clipping = 1'b1;
        if (|ref_cal_clipping) saw_cal_clipping = 1'b1;
        if (write_count > 0 && write_count < FULL_RATE_BEATS &&
            cycle_count != expected_accept_cycle[write_count - 1] + 1)
          $fatal(1, "input did not sustain one beat per clock at beat %0d",
                 write_count);
        write_count = write_count + 1;
      end

      if (m_valid && m_ready) begin
        if (read_count >= write_count)
          $fatal(1, "output beat had no accepted input");
        if (output_bundle !== expected_bundle[read_count])
          $fatal(1, "equivalence/metadata mismatch at output beat %0d",
                 read_count);
        if (read_count < FULL_RATE_BEATS &&
            cycle_count != expected_accept_cycle[read_count] + 3)
          $fatal(1, "unexpected no-stall latency at beat %0d: got %0d cycles",
                 read_count,
                 cycle_count - expected_accept_cycle[read_count]);
        observed_clipping_components = observed_clipping_components +
                                       popcount4(m_clipping);
        read_count = read_count + 1;
      end

      if (write_count - read_count > 3)
        $fatal(1, "elastic pipeline accepted more than three resident beats");
    end
  end

  initial begin
    #200000;
    $fatal(1, "tb_neptune_dual_correction_pipeline timeout");
  end

  initial begin
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    wait (read_count == TOTAL_BEATS);
    @(negedge clk);
    if (write_count != TOTAL_BEATS)
      $fatal(1, "not all inputs were accepted");
    if (expected_clipping_components != observed_clipping_components)
      $fatal(1, "clipping counter must advance only at output handshake");
    if (!saw_input_backpressure || stalled_cycles < 100 ||
        held_output_checks < 100)
      $fatal(1, "backpressure coverage was not aggressive enough");
    if (!saw_clipped_output_stall)
      $fatal(1, "no clipped output was held under backpressure");
    if (!saw_dc_clipping || !saw_iq_clipping || !saw_cal_clipping)
      $fatal(1, "not every correction stage exercised clipping");
    $display("tb_neptune_dual_correction_pipeline PASS: beats=%0d stalls=%0d clipping_components=%0d",
             read_count, stalled_cycles, observed_clipping_components);
    $finish;
  end
endmodule
