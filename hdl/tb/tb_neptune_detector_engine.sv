`timescale 1ns/1ps

module tb_neptune_detector_engine;
  localparam logic [7:0] EVENT_THRESHOLD     = 8'd1;
  localparam logic [7:0] EVENT_PEAK_HOLD     = 8'd2;
  localparam logic [7:0] EVENT_OCCUPIED      = 8'd3;
  localparam logic [7:0] EVENT_PULSE_START   = 8'd4;
  localparam logic [7:0] EVENT_PULSE_END     = 8'd5;
  localparam logic [7:0] EVENT_CLIPPING      = 8'd6;
  localparam logic [7:0] EVENT_DISCONTINUITY = 8'd7;

  logic clk;
  logic rst_n;
  logic s_observation_valid;
  logic s_valid_sample;
  logic s_safe_boundary;
  logic [63:0] s_timestamp;
  logic [7:0] s_channel;
  logic [31:0] s_bin;
  logic signed [63:0] s_frequency_hz;
  logic [63:0] s_magnitude;
  logic [31:0] s_config_revision;
  logic [31:0] s_calibration_revision;
  logic [31:0] s_detector_revision;
  logic s_discontinuity;
  logic s_clipped;

  logic cfg_valid;
  logic cfg_ready;
  logic [63:0] cfg_activation_timestamp;
  logic [31:0] cfg_detector_revision;
  logic [4:0] cfg_enable_mask;
  logic [63:0] cfg_threshold_high;
  logic [63:0] cfg_threshold_low;
  logic [15:0] cfg_peak_window;
  logic [15:0] cfg_energy_window;
  logic [63:0] cfg_energy_threshold;
  logic [63:0] cfg_pulse_high;
  logic [63:0] cfg_pulse_low;
  logic cfg_accept_pulse;
  logic cfg_reject_pulse;
  logic [3:0] cfg_reject_reason;
  logic cfg_pending;
  logic cfg_activation_missed_pulse;
  logic cfg_error_sticky;
  logic cfg_activation_missed_sticky;
  logic [31:0] active_detector_revision;
  logic cfg_applied_valid;
  logic cfg_applied_ready;
  logic [63:0] cfg_applied_timestamp;
  logic [31:0] cfg_applied_previous_revision;
  logic [31:0] cfg_applied_new_revision;

  logic m_event_valid;
  logic m_event_ready;
  logic [7:0] m_event_type;
  logic [63:0] m_event_timestamp;
  logic [7:0] m_event_channel;
  logic [31:0] m_event_bin;
  logic signed [63:0] m_event_frequency_hz;
  logic [63:0] m_event_magnitude;
  logic [31:0] m_event_duration;
  logic [31:0] m_event_config_revision;
  logic [31:0] m_event_calibration_revision;
  logic [31:0] m_event_detector_revision;
  logic [7:0] m_event_flags;

  logic clear_diagnostics;
  logic event_overflow_pulse;
  logic event_overflow_sticky;
  logic [3:0] event_overflow_dropped_this_cycle;
  logic [63:0] event_overflow_count;
  logic [63:0] event_overflow_first_timestamp;
  logic [7:0] event_overflow_first_type;
  logic detector_revision_mismatch_sticky;
  logic [63:0] clipping_event_count;
  logic [63:0] generated_event_count;
  logic [63:0] emitted_event_count;
  logic [31:0] event_queue_high_watermark;

  logic [7:0] event_types [0:127];
  logic [63:0] event_timestamps [0:127];
  logic [7:0] event_channels [0:127];
  logic [31:0] event_bins [0:127];
  logic signed [63:0] event_frequencies [0:127];
  logic [63:0] event_magnitudes [0:127];
  logic [31:0] event_durations [0:127];
  logic [31:0] event_config_revisions [0:127];
  logic [31:0] event_calibration_revisions [0:127];
  logic [31:0] event_detector_revisions [0:127];
  logic [7:0] event_flags [0:127];
  integer event_seen;

  logic [63:0] applied_timestamps [0:31];
  logic [31:0] applied_previous_revisions [0:31];
  logic [31:0] applied_new_revisions [0:31];
  integer applied_seen;

  logic [7:0] held_type;
  logic [63:0] held_timestamp;
  logic [63:0] held_magnitude;
  logic [31:0] held_revision;
  integer index;

  neptune_detector_engine #(
    .EVENT_QUEUE_DEPTH(8)
  ) dut (.*);

  always #5 clk = ~clk;

  always @(posedge clk) begin
    if (!rst_n) begin
      event_seen = 0;
      applied_seen = 0;
    end else begin
      if (m_event_valid && m_event_ready) begin
        event_types[event_seen] = m_event_type;
        event_timestamps[event_seen] = m_event_timestamp;
        event_channels[event_seen] = m_event_channel;
        event_bins[event_seen] = m_event_bin;
        event_frequencies[event_seen] = m_event_frequency_hz;
        event_magnitudes[event_seen] = m_event_magnitude;
        event_durations[event_seen] = m_event_duration;
        event_config_revisions[event_seen] = m_event_config_revision;
        event_calibration_revisions[event_seen] = m_event_calibration_revision;
        event_detector_revisions[event_seen] = m_event_detector_revision;
        event_flags[event_seen] = m_event_flags;
        event_seen = event_seen + 1;
      end
      if (cfg_applied_valid && cfg_applied_ready) begin
        applied_timestamps[applied_seen] = cfg_applied_timestamp;
        applied_previous_revisions[applied_seen] =
          cfg_applied_previous_revision;
        applied_new_revisions[applied_seen] = cfg_applied_new_revision;
        applied_seen = applied_seen + 1;
      end
    end
  end

  task automatic check(input logic condition, input string message);
    begin
      if (!condition)
        $fatal(1, "DETECTOR CHECK FAILED: %s", message);
    end
  endtask

  task automatic reset_dut;
    begin
      @(negedge clk);
      rst_n = 1'b0;
      s_observation_valid = 1'b0;
      cfg_valid = 1'b0;
      clear_diagnostics = 1'b0;
      m_event_ready = 1'b1;
      cfg_applied_ready = 1'b1;
      repeat (3) @(posedge clk);
      @(negedge clk);
      rst_n = 1'b1;
      repeat (2) @(posedge clk);
      @(negedge clk);
    end
  endtask

  task automatic program_config(
    input logic [31:0] revision,
    input logic [63:0] activation_timestamp,
    input logic [4:0] enables,
    input logic [63:0] threshold_high,
    input logic [63:0] threshold_low,
    input logic [15:0] peak_window,
    input logic [15:0] energy_window,
    input logic [63:0] energy_threshold,
    input logic [63:0] pulse_high,
    input logic [63:0] pulse_low
  );
    begin
      while (!cfg_ready)
        @(negedge clk);
      cfg_detector_revision = revision;
      cfg_activation_timestamp = activation_timestamp;
      cfg_enable_mask = enables;
      cfg_threshold_high = threshold_high;
      cfg_threshold_low = threshold_low;
      cfg_peak_window = peak_window;
      cfg_energy_window = energy_window;
      cfg_energy_threshold = energy_threshold;
      cfg_pulse_high = pulse_high;
      cfg_pulse_low = pulse_low;
      cfg_valid = 1'b1;
      @(posedge clk);
      #1;
      check(cfg_accept_pulse === 1'b1, "configuration was not accepted");
      check(cfg_reject_pulse === 1'b0, "valid configuration was rejected");
      @(negedge clk);
      cfg_valid = 1'b0;
    end
  endtask

  task automatic send_observation(
    input logic [63:0] timestamp,
    input logic [63:0] magnitude,
    input logic boundary,
    input logic valid_sample,
    input logic discontinuity,
    input logic clipped,
    input logic [31:0] detector_revision
  );
    begin
      @(negedge clk);
      s_timestamp = timestamp;
      s_channel = detector_revision[7:0];
      s_bin = timestamp[31:0];
      s_frequency_hz = $signed(64'd1000000 + timestamp);
      s_magnitude = magnitude;
      s_config_revision = 32'hcafe_0000 | detector_revision;
      s_calibration_revision = 32'hbeef_0000 | detector_revision;
      s_detector_revision = detector_revision;
      s_safe_boundary = boundary;
      s_valid_sample = valid_sample;
      s_discontinuity = discontinuity;
      s_clipped = clipped;
      s_observation_valid = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      s_observation_valid = 1'b0;
      s_discontinuity = 1'b0;
      s_clipped = 1'b0;
    end
  endtask

  task automatic activate_config(
    input logic [63:0] timestamp,
    input logic [31:0] detector_revision
  );
    begin
      send_observation(timestamp, 64'd0, 1'b1, 1'b0, 1'b0, 1'b0,
                       detector_revision);
      check(active_detector_revision === detector_revision,
            "configuration did not activate at boundary");
      check(cfg_applied_valid === 1'b1,
            "lossless applied-configuration record absent");
      check(cfg_applied_timestamp === timestamp,
            "applied-configuration timestamp mismatch");
    end
  endtask

  task automatic drain(input integer cycles);
    begin
      repeat (cycles) @(posedge clk);
      @(negedge clk);
    end
  endtask

  task automatic expect_event(
    input integer event_index,
    input logic [7:0] expected_type,
    input logic [63:0] expected_timestamp,
    input logic [63:0] expected_magnitude,
    input logic [31:0] expected_duration,
    input logic [31:0] expected_revision
  );
    begin
      check(event_types[event_index] === expected_type,
            "event type/order mismatch");
      check(event_timestamps[event_index] === expected_timestamp,
            "event timestamp mismatch");
      check(event_magnitudes[event_index] === expected_magnitude,
            "event magnitude mismatch");
      check(event_durations[event_index] === expected_duration,
            "event duration mismatch");
      check(event_detector_revisions[event_index] === expected_revision,
            "event detector revision mismatch");
    end
  endtask

  initial begin
    clk = 1'b0;
    rst_n = 1'b0;
    s_observation_valid = 1'b0;
    s_valid_sample = 1'b0;
    s_safe_boundary = 1'b0;
    s_timestamp = 64'd0;
    s_channel = 8'd0;
    s_bin = 32'd0;
    s_frequency_hz = 64'sd0;
    s_magnitude = 64'd0;
    s_config_revision = 32'd0;
    s_calibration_revision = 32'd0;
    s_detector_revision = 32'd0;
    s_discontinuity = 1'b0;
    s_clipped = 1'b0;
    cfg_valid = 1'b0;
    cfg_activation_timestamp = 64'd0;
    cfg_detector_revision = 32'd0;
    cfg_enable_mask = 5'd0;
    cfg_threshold_high = 64'd0;
    cfg_threshold_low = 64'd0;
    cfg_peak_window = 16'd1;
    cfg_energy_window = 16'd1;
    cfg_energy_threshold = 64'd0;
    cfg_pulse_high = 64'd0;
    cfg_pulse_low = 64'd0;
    cfg_applied_ready = 1'b1;
    m_event_ready = 1'b1;
    clear_diagnostics = 1'b0;

    // All detector bypasses suppress their corresponding event and count.
    reset_dut();
    program_config(32'd1, 64'd10, 5'b00000, 100, 50, 1, 1, 1, 100, 50);
    activate_config(64'd10, 32'd1);
    send_observation(64'd11, 64'd1000, 1'b0, 1'b1, 1'b0, 1'b1, 32'd1);
    drain(4);
    check(event_seen == 0, "disabled detectors emitted an event");
    check(clipping_event_count == 0, "disabled clipping detector counted");

    // Threshold hysteresis: a high level emits once, low re-arms exactly.
    reset_dut();
    program_config(32'd2, 64'd20, 5'b00001, 100, 50, 1, 1, 1, 100, 50);
    activate_config(64'd20, 32'd2);
    send_observation(64'd21, 64'd99, 1'b0, 1'b1, 1'b0, 1'b0, 32'd2);
    send_observation(64'd22, 64'd100, 1'b0, 1'b1, 1'b0, 1'b0, 32'd2);
    send_observation(64'd23, 64'd200, 1'b0, 1'b1, 1'b0, 1'b0, 32'd2);
    send_observation(64'd24, 64'd51, 1'b0, 1'b1, 1'b0, 1'b0, 32'd2);
    send_observation(64'd25, 64'd50, 1'b0, 1'b1, 1'b0, 1'b0, 32'd2);
    send_observation(64'd26, 64'd100, 1'b0, 1'b1, 1'b0, 1'b0, 32'd2);
    drain(6);
    check(event_seen == 2, "threshold crossing count mismatch");
    expect_event(0, EVENT_THRESHOLD, 64'd22, 64'd100, 32'd1, 32'd2);
    expect_event(1, EVENT_THRESHOLD, 64'd26, 64'd100, 32'd1, 32'd2);

    // Peak hold and occupied/energy integration share the same four-beat
    // window but emit independent, deterministically ordered records.
    reset_dut();
    program_config(32'd3, 64'd30, 5'b00110, 100, 50, 4, 4, 20, 100, 50);
    activate_config(64'd30, 32'd3);
    send_observation(64'd31, 64'd2, 1'b0, 1'b1, 1'b0, 1'b0, 32'd3);
    send_observation(64'd32, 64'd7, 1'b0, 1'b1, 1'b0, 1'b0, 32'd3);
    send_observation(64'd33, 64'd5, 1'b0, 1'b1, 1'b0, 1'b0, 32'd3);
    send_observation(64'd34, 64'd6, 1'b0, 1'b1, 1'b0, 1'b0, 32'd3);
    drain(8);
    check(event_seen == 2, "peak/energy event count mismatch");
    expect_event(0, EVENT_PEAK_HOLD, 64'd32, 64'd7, 32'd4, 32'd3);
    expect_event(1, EVENT_OCCUPIED, 64'd31, 64'd20, 32'd4, 32'd3);
    check(event_bins[0] == 32'd32 && event_bins[1] == 32'd31,
          "peak/energy identity was not anchored correctly");

    // Pulse start/end and the exact accepted-observation duration.
    reset_dut();
    program_config(32'd4, 64'd40, 5'b01000, 100, 50, 1, 1, 1, 100, 40);
    activate_config(64'd40, 32'd4);
    send_observation(64'd41, 64'd100, 1'b0, 1'b1, 1'b0, 1'b0, 32'd4);
    send_observation(64'd42, 64'd90, 1'b0, 1'b1, 1'b0, 1'b0, 32'd4);
    send_observation(64'd43, 64'd41, 1'b0, 1'b1, 1'b0, 1'b0, 32'd4);
    send_observation(64'd44, 64'd40, 1'b0, 1'b1, 1'b0, 1'b0, 32'd4);
    drain(8);
    check(event_seen == 2, "pulse event count mismatch");
    expect_event(0, EVENT_PULSE_START, 64'd41, 64'd100, 32'd0, 32'd4);
    expect_event(1, EVENT_PULSE_END, 64'd44, 64'd40, 32'd3, 32'd4);

    // Each clipped beat remains an independent event and increments the exact
    // lifetime count when that detector is enabled.
    reset_dut();
    program_config(32'd5, 64'd50, 5'b10000, 100, 50, 1, 1, 1, 100, 50);
    activate_config(64'd50, 32'd5);
    send_observation(64'd51, 64'd123, 1'b0, 1'b1, 1'b0, 1'b1, 32'd5);
    send_observation(64'd52, 64'd456, 1'b0, 1'b1, 1'b0, 1'b0, 32'd5);
    drain(6);
    check(event_seen == 1, "clipping event count mismatch");
    expect_event(0, EVENT_CLIPPING, 64'd51, 64'd123, 32'd1, 32'd5);
    check(clipping_event_count == 1, "clipping diagnostic count mismatch");

    // All five detector candidates on one observation use the published fixed
    // arbitration order and retain all source metadata.
    reset_dut();
    program_config(32'd6, 64'd60, 5'b11111, 100, 50, 1, 1, 100, 100, 50);
    activate_config(64'd60, 32'd6);
    send_observation(64'd61, 64'd200, 1'b1, 1'b1, 1'b0, 1'b1, 32'd6);
    drain(12);
    check(event_seen == 5, "simultaneous candidate count mismatch");
    expect_event(0, EVENT_THRESHOLD, 64'd61, 64'd200, 32'd1, 32'd6);
    expect_event(1, EVENT_PEAK_HOLD, 64'd61, 64'd200, 32'd1, 32'd6);
    expect_event(2, EVENT_OCCUPIED, 64'd61, 64'd200, 32'd1, 32'd6);
    expect_event(3, EVENT_PULSE_START, 64'd61, 64'd200, 32'd0, 32'd6);
    expect_event(4, EVENT_CLIPPING, 64'd61, 64'd200, 32'd1, 32'd6);
    for (index = 0; index < 5; index = index + 1) begin
      check(event_channels[index] == 8'd6, "event channel metadata mismatch");
      check(event_bins[index] == 32'd61, "event bin metadata mismatch");
      check(event_config_revisions[index] == 32'hcafe_0006,
            "event configuration revision mismatch");
      check(event_calibration_revisions[index] == 32'hbeef_0006,
            "event calibration revision mismatch");
    end

    // A discontinuity terminates partial integration and pulse state.  Its
    // record carries the abandoned pulse duration; no fabricated pulse end is
    // emitted across the gap.
    reset_dut();
    program_config(32'd7, 64'd70, 5'b01100, 100, 50, 1, 3, 0, 100, 40);
    activate_config(64'd70, 32'd7);
    send_observation(64'd71, 64'd100, 1'b0, 1'b1, 1'b0, 1'b0, 32'd7);
    send_observation(64'd72, 64'd80, 1'b0, 1'b1, 1'b0, 1'b0, 32'd7);
    send_observation(64'd73, 64'd0, 1'b0, 1'b1, 1'b1, 1'b0, 32'd7);
    send_observation(64'd74, 64'd80, 1'b0, 1'b1, 1'b0, 1'b0, 32'd7);
    send_observation(64'd75, 64'd80, 1'b0, 1'b1, 1'b0, 1'b0, 32'd7);
    send_observation(64'd76, 64'd80, 1'b0, 1'b1, 1'b0, 1'b0, 32'd7);
    drain(12);
    check(event_seen == 3, "discontinuity reset event count mismatch");
    expect_event(0, EVENT_PULSE_START, 64'd71, 64'd100, 32'd0, 32'd7);
    expect_event(1, EVENT_DISCONTINUITY, 64'd73, 64'd0, 32'd2, 32'd7);
    expect_event(2, EVENT_OCCUPIED, 64'd74, 64'd240, 32'd3, 32'd7);

    // Exact safe-boundary activation: the boundary beat uses the new policy,
    // its events carry the new revision, and a non-boundary exact target is
    // rejected rather than creating a mixed-timestamp transition.
    reset_dut();
    program_config(32'd8, 64'd80, 5'b00001, 100, 50, 1, 1, 1, 100, 50);
    activate_config(64'd80, 32'd8);
    drain(3);
    send_observation(64'd81, 64'd150, 1'b0, 1'b1, 1'b0, 1'b0, 32'd8);
    send_observation(64'd82, 64'd0, 1'b0, 1'b1, 1'b0, 1'b0, 32'd8);
    program_config(32'd9, 64'd85, 5'b00001, 200, 50, 1, 1, 1, 100, 50);
    send_observation(64'd85, 64'd150, 1'b1, 1'b1, 1'b0, 1'b0, 32'd9);
    check(active_detector_revision == 32'd9,
          "second detector revision did not activate");
    send_observation(64'd86, 64'd200, 1'b0, 1'b1, 1'b0, 1'b0, 32'd9);
    drain(8);
    check(event_seen == 2, "revision-boundary threshold count mismatch");
    expect_event(0, EVENT_THRESHOLD, 64'd81, 64'd150, 32'd1, 32'd8);
    expect_event(1, EVENT_THRESHOLD, 64'd86, 64'd200, 32'd1, 32'd9);
    check(applied_seen == 2, "applied configuration records were lost");
    check(applied_timestamps[1] == 64'd85 &&
          applied_previous_revisions[1] == 32'd8 &&
          applied_new_revisions[1] == 32'd9,
          "second applied configuration record is incorrect");
    program_config(32'd10, 64'd90, 5'b00001, 300, 50, 1, 1, 1, 100, 50);
    send_observation(64'd90, 64'd0, 1'b0, 1'b0, 1'b0, 1'b0, 32'd9);
    check(cfg_activation_missed_pulse === 1'b1,
          "non-boundary exact target did not fail closed");
    check(cfg_activation_missed_sticky === 1'b1 && cfg_error_sticky === 1'b1,
          "missed activation diagnostics absent");
    check(active_detector_revision == 32'd9,
          "missed activation changed active configuration");

    // Bounded-queue overflow under a stalled consumer.  Eight independent
    // clipping events remain queued, two are explicitly counted as dropped,
    // and the held output record never changes while !ready.
    reset_dut();
    program_config(32'd11, 64'd100, 5'b10000, 100, 50, 1, 1, 1, 100, 50);
    activate_config(64'd100, 32'd11);
    drain(3);
    @(negedge clk);
    m_event_ready = 1'b0;
    for (index = 101; index <= 110; index = index + 1)
      send_observation(index, index, 1'b0, 1'b1, 1'b0, 1'b1, 32'd11);
    // The final observation bundle crosses the explicit timing-isolation
    // register on this edge before its queue admission/drop is observable.
    @(posedge clk);
    #1;
    @(negedge clk);
    check(event_overflow_sticky === 1'b1, "queue overflow was not sticky");
    check(event_overflow_count == 64'd2, "queue drop count mismatch");
    check(event_overflow_first_timestamp == 64'd109,
          "first dropped-event timestamp mismatch");
    check(event_overflow_first_type == EVENT_CLIPPING,
          "first dropped-event type mismatch");
    check(event_overflow_pulse === 1'b1 &&
          event_overflow_dropped_this_cycle == 4'd1,
          "per-cycle overflow diagnostic mismatch");
    check(generated_event_count == 64'd10,
          "generated event count did not include drops");
    check(clipping_event_count == 64'd10,
          "clipping count did not include dropped records");
    check(event_queue_high_watermark == 32'd8,
          "queue high-water mark mismatch");
    check(m_event_valid === 1'b1, "full stalled queue has no output");
    held_type = m_event_type;
    held_timestamp = m_event_timestamp;
    held_magnitude = m_event_magnitude;
    held_revision = m_event_detector_revision;
    repeat (3) begin
      @(posedge clk);
      #1;
      check(m_event_type === held_type &&
            m_event_timestamp === held_timestamp &&
            m_event_magnitude === held_magnitude &&
            m_event_detector_revision === held_revision,
            "event output changed under backpressure");
    end
    @(negedge clk);
    m_event_ready = 1'b1;
    drain(12);
    check(event_seen == 8, "queued events were not drained losslessly");
    for (index = 0; index < 8; index = index + 1)
      expect_event(index, EVENT_CLIPPING, 101 + index, 101 + index,
                   32'd1, 32'd11);
    check(emitted_event_count == 64'd8, "emitted event count mismatch");
    check(detector_revision_mismatch_sticky === 1'b0,
          "unexpected detector revision mismatch");

    $display("tb_neptune_detector_engine PASS");
    $finish;
  end
endmodule
