`timescale 1ns/1ps

module tb_neptune_tx_datapath;
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic [63:0] sample_timestamp = 64'd0;
  logic persistent_inhibit = 1'b1;
  logic hard_disable = 1'b0;
  logic thermal_fault = 1'b0;
  logic watchdog_fault = 1'b0;
  logic rf_pll_locked = 1'b1;
  logic authenticated_arm_pulse = 1'b0;
  logic authenticated_disarm_pulse = 1'b0;
  logic clear_faults_pulse = 1'b0;
  logic schedule_valid = 1'b0;
  logic schedule_ready;
  logic schedule_explicit_enable = 1'b1;
  logic schedule_source_generated = 1'b0;
  logic schedule_continuous = 1'b0;
  logic [1:0] schedule_channel_enable = 2'b11;
  logic [63:0] schedule_start_timestamp = 64'd0;
  logic [63:0] schedule_burst_sample_count = 64'd1;
  logic [7:0] schedule_interpolation_factor = 8'd1;
  logic signed [4:0] schedule_scale_power = 5'sd0;
  logic [1:0] schedule_calibration_enable = 2'b00;
  logic signed [17:0] schedule_cal_real_ch0 = 18'sd65536;
  logic signed [17:0] schedule_cal_imag_ch0 = 18'sd0;
  logic signed [17:0] schedule_cal_real_ch1 = 18'sd65536;
  logic signed [17:0] schedule_cal_imag_ch1 = 18'sd0;
  logic s_host_valid = 1'b0;
  logic s_host_ready;
  logic [63:0] s_host_data = 64'd0;
  logic s_generated_valid = 1'b0;
  logic s_generated_ready;
  logic [63:0] s_generated_data = 64'd0;
  logic m_tx_valid;
  logic m_tx_ready = 1'b1;
  logic [63:0] m_tx_timestamp;
  logic [1:0] m_tx_channel_enable;
  logic signed [15:0] m_tx_i_ch0;
  logic signed [15:0] m_tx_q_ch0;
  logic signed [15:0] m_tx_i_ch1;
  logic signed [15:0] m_tx_q_ch1;
  logic [1:0] rf_tx_enable;
  logic tx_armed;
  logic schedule_pending;
  logic running;
  logic schedule_accepted_pulse;
  logic start_rejected_pulse;
  logic [3:0] last_start_reject_reason;
  logic burst_complete_pulse;
  logic underflow_sticky;
  logic malformed_start_sticky;
  logic late_start_sticky;
  logic datapath_fault_sticky;
  logic discontinuity_sticky;
  logic [31:0] discontinuity_revision;
  logic [31:0] tx_disarm_revision;
  logic [7:0] last_disarm_reason;
  logic [63:0] tx_sample_count;
  logic [63:0] session_sample_count;
  logic [63:0] burst_samples_remaining;
  logic [63:0] source_sample_count;
  logic [63:0] underflow_count;
  logic [63:0] backpressure_cycle_count;
  logic [63:0] scale_saturation_count;
  logic [63:0] calibration_saturation_count;

  integer capture_count = 0;
  logic [63:0] captured_timestamp [0:63];
  logic [1:0] captured_enable [0:63];
  logic signed [15:0] captured_i0 [0:63];
  logic signed [15:0] captured_q0 [0:63];
  logic signed [15:0] captured_i1 [0:63];
  logic signed [15:0] captured_q1 [0:63];

  always #5 clk = ~clk;

  neptune_tx_datapath dut (.*);

  function automatic [63:0] sample_word(
    input integer i0,
    input integer q0,
    input integer i1,
    input integer q1
  );
    begin
      sample_word = {q1[15:0], i1[15:0], q0[15:0], i0[15:0]};
    end
  endfunction

  always @(posedge clk) begin
    if (!rst_n) begin
      capture_count = 0;
    end else if (m_tx_valid && m_tx_ready) begin
      captured_timestamp[capture_count] = m_tx_timestamp;
      captured_enable[capture_count] = m_tx_channel_enable;
      captured_i0[capture_count] = m_tx_i_ch0;
      captured_q0[capture_count] = m_tx_q_ch0;
      captured_i1[capture_count] = m_tx_i_ch1;
      captured_q1[capture_count] = m_tx_q_ch1;
      capture_count = capture_count + 1;
    end
  end

  task automatic set_defaults;
    begin
      persistent_inhibit = 1'b1;
      hard_disable = 1'b0;
      thermal_fault = 1'b0;
      watchdog_fault = 1'b0;
      rf_pll_locked = 1'b1;
      authenticated_arm_pulse = 1'b0;
      authenticated_disarm_pulse = 1'b0;
      clear_faults_pulse = 1'b0;
      schedule_valid = 1'b0;
      schedule_explicit_enable = 1'b1;
      schedule_source_generated = 1'b0;
      schedule_continuous = 1'b0;
      schedule_channel_enable = 2'b11;
      schedule_start_timestamp = 64'd0;
      schedule_burst_sample_count = 64'd1;
      schedule_interpolation_factor = 8'd1;
      schedule_scale_power = 5'sd0;
      schedule_calibration_enable = 2'b00;
      schedule_cal_real_ch0 = 18'sd65536;
      schedule_cal_imag_ch0 = 18'sd0;
      schedule_cal_real_ch1 = 18'sd65536;
      schedule_cal_imag_ch1 = 18'sd0;
      s_host_valid = 1'b0;
      s_host_data = 64'd0;
      s_generated_valid = 1'b0;
      s_generated_data = 64'd0;
      m_tx_ready = 1'b1;
      sample_timestamp = 64'd0;
    end
  endtask

  task automatic reset_dut;
    begin
      @(negedge clk);
      set_defaults();
      rst_n = 1'b0;
      repeat (2) @(posedge clk);
      #1;
      if (tx_armed || m_tx_valid || rf_tx_enable != 0 ||
          m_tx_i_ch0 != 0 || m_tx_q_ch0 != 0 ||
          m_tx_i_ch1 != 0 || m_tx_q_ch1 != 0)
        $fatal(1, "TX was not disabled and zero during reset");
      if (tx_disarm_revision != 1 || discontinuity_revision != 1)
        $fatal(1, "reset revisions are not explicit");
      @(negedge clk);
      rst_n = 1'b1;
    end
  endtask

  task automatic pulse_arm;
    begin
      @(negedge clk);
      authenticated_arm_pulse = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      authenticated_arm_pulse = 1'b0;
    end
  endtask

  task automatic pulse_clear_faults;
    begin
      @(negedge clk);
      clear_faults_pulse = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      clear_faults_pulse = 1'b0;
    end
  endtask

  task automatic issue_schedule(input logic expect_accept,
                                input logic [3:0] reject_reason);
    begin
      if (!schedule_ready)
        $fatal(1, "schedule contact unexpectedly busy");
      @(negedge clk);
      schedule_valid = 1'b1;
      @(posedge clk);
      #1;
      if (expect_accept) begin
        if (!schedule_accepted_pulse || start_rejected_pulse ||
            !schedule_pending)
          $fatal(1, "valid schedule was not accepted");
      end else begin
        if (!start_rejected_pulse || schedule_accepted_pulse ||
            schedule_pending || last_start_reject_reason != reject_reason)
          $fatal(1, "schedule rejection mismatch: expected %0d got %0d",
                 reject_reason, last_start_reject_reason);
      end
      @(negedge clk);
      schedule_valid = 1'b0;
    end
  endtask

  task automatic advance_to(input logic [63:0] value);
    begin
      @(negedge clk);
      sample_timestamp = value;
    end
  endtask

  initial begin
    logic [63:0] held_timestamp;
    logic [1:0] held_enable;
    logic signed [15:0] held_i0;
    logic signed [15:0] held_q0;
    logic signed [15:0] held_i1;
    logic signed [15:0] held_q1;
    logic [63:0] source_before;
    integer first_count;
    integer cycle;

    // Reset and inhibit ordering: neither authentication nor a start command
    // can bypass the independently asserted persistent inhibit.
    reset_dut();
    pulse_arm();
    if (tx_armed)
      $fatal(1, "persistent inhibit allowed authenticated arm");
    sample_timestamp = 64'd10;
    schedule_start_timestamp = 64'd20;
    issue_schedule(1'b0, 4'd6);
    if (m_tx_valid || rf_tx_enable != 0)
      $fatal(1, "unsafe schedule exposed RF-facing state");

    // Explicitly malformed and late commands remain idle and observable.
    persistent_inhibit = 1'b0;
    schedule_channel_enable = 2'b00;
    schedule_start_timestamp = 64'd20;
    issue_schedule(1'b0, 4'd1);
    if (!malformed_start_sticky)
      $fatal(1, "malformed schedule was not sticky");
    schedule_channel_enable = 2'b11;
    schedule_start_timestamp = sample_timestamp;
    issue_schedule(1'b0, 4'd2);
    if (!late_start_sticky || tx_armed || m_tx_valid)
      $fatal(1, "late command did not fail closed");

    // Scheduling before authentication is allowed, but authentication must be
    // complete strictly before the exact start boundary.
    schedule_start_timestamp = 64'd30;
    schedule_burst_sample_count = 64'd1;
    schedule_channel_enable = 2'b01;
    issue_schedule(1'b1, 4'd0);
    s_host_data = sample_word(1, 2, 3, 4);
    s_host_valid = 1'b1;
    @(posedge clk); #1;
    s_host_valid = 1'b0;
    advance_to(64'd30);
    @(posedge clk); #1;
    if (!start_rejected_pulse || last_start_reject_reason != 4'd4 ||
        m_tx_valid || !datapath_fault_sticky || !discontinuity_sticky)
      $fatal(1, "unauthenticated exact start did not fail closed");
    pulse_clear_faults();
    if (datapath_fault_sticky || discontinuity_sticky)
      $fatal(1, "idle explicit fault clear failed");

    // Generated-source, dual-channel calibrated burst.  Hold the first beat
    // under backpressure across advancing device time: all AXI fields must be
    // stable and its logical timestamp must remain the requested boundary.
    sample_timestamp = 64'd100;
    pulse_arm();
    if (!tx_armed)
      $fatal(1, "safe authenticated arm failed");
    schedule_source_generated = 1'b1;
    schedule_continuous = 1'b0;
    schedule_channel_enable = 2'b11;
    schedule_start_timestamp = 64'd110;
    schedule_burst_sample_count = 64'd2;
    schedule_interpolation_factor = 8'd1;
    schedule_calibration_enable = 2'b11;
    schedule_cal_real_ch0 = 18'sd131071;
    schedule_cal_imag_ch0 = 18'sd0;
    schedule_cal_real_ch1 = 18'sd0;
    schedule_cal_imag_ch1 = 18'sd65536;
    s_host_valid = 1'b1;
    s_host_data = sample_word(7, 8, 9, 10);
    s_generated_valid = 1'b1;
    s_generated_data = sample_word(30000, -30000, 1000, -2000);
    source_before = source_sample_count;
    issue_schedule(1'b1, 4'd0);
    repeat (6) @(posedge clk);
    #1;
    if (s_host_ready || source_sample_count <= source_before)
      $fatal(1, "generated/host source selection was not exclusive");
    m_tx_ready = 1'b0;
    advance_to(64'd110);
    #1;
    if (!m_tx_valid || rf_tx_enable != 2'b11 ||
        m_tx_timestamp != 64'd110)
      $fatal(1, "TX valid did not assert at exact requested timestamp");
    held_timestamp = m_tx_timestamp;
    held_enable = m_tx_channel_enable;
    held_i0 = m_tx_i_ch0;
    held_q0 = m_tx_q_ch0;
    held_i1 = m_tx_i_ch1;
    held_q1 = m_tx_q_ch1;
    if (held_i0 != 16'sd32767 || held_q0 != -16'sd32768 ||
        held_i1 != 16'sd2000 || held_q1 != 16'sd1000)
      $fatal(1, "complex calibration or saturation mismatch");
    repeat (3) begin
      @(posedge clk); #1;
      @(negedge clk); sample_timestamp = sample_timestamp + 64'd1; #1;
      if (!m_tx_valid || m_tx_timestamp != held_timestamp ||
          m_tx_channel_enable != held_enable ||
          m_tx_i_ch0 != held_i0 || m_tx_q_ch0 != held_q0 ||
          m_tx_i_ch1 != held_i1 || m_tx_q_ch1 != held_q1)
        $fatal(1, "TX AXI payload changed under backpressure");
    end
    first_count = capture_count;
    @(negedge clk); m_tx_ready = 1'b1;
    @(posedge clk); #1;
    if (capture_count != first_count + 1 ||
        captured_timestamp[first_count] != 64'd110 ||
        captured_enable[first_count] != 2'b11)
      $fatal(1, "first burst beat did not transfer with exact timestamp");
    @(negedge clk); sample_timestamp = sample_timestamp + 64'd1;
    @(posedge clk); #1;
    if (capture_count != first_count + 2 || !burst_complete_pulse ||
        running || schedule_pending || tx_armed || m_tx_valid ||
        rf_tx_enable != 0 || session_sample_count != 2 ||
        calibration_saturation_count != 4)
      $fatal(1, "two-beat burst completion/accounting failed");

    // Integer interpolation seam: repeat one host source beat exactly three
    // times without breaking dual-channel alignment, then end mid-next-source
    // naturally at the requested output-sample count.
    schedule_source_generated = 1'b0;
    schedule_calibration_enable = 2'b00;
    schedule_cal_real_ch0 = 18'sd65536;
    schedule_cal_real_ch1 = 18'sd65536;
    schedule_channel_enable = 2'b11;
    schedule_interpolation_factor = 8'd3;
    schedule_burst_sample_count = 64'd3;
    schedule_start_timestamp = sample_timestamp + 64'd5;
    pulse_arm();
    s_generated_valid = 1'b0;
    s_host_data = sample_word(11, -12, 13, -14);
    s_host_valid = 1'b1;
    issue_schedule(1'b1, 4'd0);
    repeat (6) @(posedge clk);
    #1;
    first_count = capture_count;
    advance_to(schedule_start_timestamp);
    repeat (3) begin
      @(posedge clk); #1;
      @(negedge clk); sample_timestamp = sample_timestamp + 64'd1;
    end
    if (capture_count != first_count + 3 || !burst_complete_pulse || tx_armed)
      $fatal(1, "integer interpolation burst length failed");
    for (cycle = first_count; cycle < first_count + 3; cycle = cycle + 1) begin
      if (captured_i0[cycle] != 16'sd11 ||
          captured_q0[cycle] != -16'sd12 ||
          captured_i1[cycle] != 16'sd13 ||
          captured_q1[cycle] != -16'sd14 ||
          captured_timestamp[cycle] !=
            schedule_start_timestamp + (cycle - first_count))
        $fatal(1, "interpolation/alignment sample %0d mismatch", cycle);
    end

    // Continuous flow can accept a replacement source on the same edge that
    // its current factor-one sample transfers, so a continuously valid host
    // produces one aligned beat every ready clock.
    schedule_continuous = 1'b1;
    schedule_burst_sample_count = 64'd0;
    schedule_interpolation_factor = 8'd1;
    schedule_channel_enable = 2'b10;
    schedule_start_timestamp = sample_timestamp + 64'd5;
    pulse_arm();
    s_host_data = sample_word(101, 102, -103, 104);
    s_host_valid = 1'b1;
    issue_schedule(1'b1, 4'd0);
    repeat (6) @(posedge clk);
    #1;
    first_count = capture_count;
    advance_to(schedule_start_timestamp);
    repeat (4) begin
      @(posedge clk); #1;
      if (!running && capture_count != first_count + 4)
        $fatal(1, "continuous session stopped unexpectedly");
      @(negedge clk); sample_timestamp = sample_timestamp + 64'd1;
    end
    if (capture_count != first_count + 4)
      $fatal(1, "continuous source contained a throughput bubble");
    for (cycle = first_count; cycle < first_count + 4; cycle = cycle + 1) begin
      if (captured_enable[cycle] != 2'b10 ||
          captured_i0[cycle] != 0 || captured_q0[cycle] != 0 ||
          captured_i1[cycle] != -16'sd103 ||
          captured_q1[cycle] != 16'sd104)
        $fatal(1, "continuous channel mask/alignment mismatch");
    end
    @(negedge clk); authenticated_disarm_pulse = 1'b1;
    #1;
    if (m_tx_valid || rf_tx_enable != 0)
      $fatal(1, "explicit disarm did not dominate RF contact");
    @(posedge clk); #1;
    @(negedge clk); authenticated_disarm_pulse = 1'b0;
    if (running || tx_armed)
      $fatal(1, "explicit continuous stop did not clear state");

    // A missing replacement after the first continuous beat is an observable
    // underflow and an immediate, sticky fail-closed disarm.
    schedule_channel_enable = 2'b11;
    schedule_start_timestamp = sample_timestamp + 64'd5;
    pulse_arm();
    s_host_data = sample_word(21, 22, 23, 24);
    s_host_valid = 1'b1;
    issue_schedule(1'b1, 4'd0);
    @(posedge clk); #1;
    s_host_valid = 1'b0;
    repeat (5) @(posedge clk);
    #1;
    first_count = capture_count;
    advance_to(schedule_start_timestamp);
    @(posedge clk); #1;
    if (capture_count != first_count + 1)
      $fatal(1, "underflow scenario did not emit its prefetched sample");
    @(negedge clk); sample_timestamp = sample_timestamp + 64'd1;
    #1;
    if (m_tx_valid || rf_tx_enable != 0)
      $fatal(1, "empty running source exposed RF valid");
    @(posedge clk); #1;
    if (!underflow_sticky || underflow_count != 1 ||
        !datapath_fault_sticky || !discontinuity_sticky ||
        running || tx_armed || last_start_reject_reason != 4'd5)
      $fatal(1, "underflow telemetry/safe shutdown failed");
    pulse_clear_faults();

    // Hard disable dominates a valid stalled beat combinationally, clears the
    // planned session, and records a discontinuity without waiting for ready.
    schedule_start_timestamp = sample_timestamp + 64'd5;
    pulse_arm();
    s_host_valid = 1'b1;
    s_host_data = sample_word(31, 32, 33, 34);
    issue_schedule(1'b1, 4'd0);
    repeat (6) @(posedge clk);
    #1;
    m_tx_ready = 1'b0;
    advance_to(schedule_start_timestamp);
    #1;
    if (!m_tx_valid || !tx_armed)
      $fatal(1, "hard-disable scenario failed to reach held valid state");
    @(negedge clk); hard_disable = 1'b1; #1;
    if (m_tx_valid || rf_tx_enable != 0 ||
        m_tx_i_ch0 != 0 || m_tx_q_ch0 != 0 ||
        m_tx_i_ch1 != 0 || m_tx_q_ch1 != 0)
      $fatal(1, "hard disable did not immediately zero RF contact");
    @(posedge clk); #1;
    if (tx_armed || running || schedule_pending ||
        !discontinuity_sticky || last_disarm_reason != 8'h04)
      $fatal(1, "hard disable did not clear/record session");

    $display("tb_neptune_tx_datapath PASS");
    $finish;
  end
endmodule
