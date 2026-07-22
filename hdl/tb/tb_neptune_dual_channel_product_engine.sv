`timescale 1ns/1ps
module tb_neptune_dual_channel_product_engine;
  localparam logic [63:0] IMMEDIATE_TIMESTAMP = 64'hffff_ffff_ffff_ffff;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic s_ch0_valid = 1'b0;
  logic s_ch1_valid = 1'b0;
  logic s_ready;
  logic signed [15:0] s_ch0_i = 16'sd0;
  logic signed [15:0] s_ch0_q = 16'sd0;
  logic signed [15:0] s_ch1_i = 16'sd0;
  logic signed [15:0] s_ch1_q = 16'sd0;
  logic [63:0] s_ch0_timestamp = 64'd0;
  logic [63:0] s_ch1_timestamp = 64'd0;
  logic [31:0] s_ch0_fraction_q32 = 32'd0;
  logic [31:0] s_ch1_fraction_q32 = 32'd0;
  logic [31:0] s_ch0_config_revision = 32'd10;
  logic [31:0] s_ch1_config_revision = 32'd10;
  logic [31:0] s_ch0_calibration_revision = 32'd20;
  logic [31:0] s_ch1_calibration_revision = 32'd20;
  logic s_ch0_discontinuity = 1'b0;
  logic s_ch1_discontinuity = 1'b0;

  logic source_overflow_event = 1'b0;
  logic [63:0] source_overflow_timestamp = 64'd0;
  logic [31:0] source_overflow_fraction_q32 = 32'd0;

  logic cfg_valid = 1'b0;
  logic cfg_ready;
  logic [31:0] cfg_expected_product_revision = 32'd0;
  logic [31:0] cfg_block_samples = 32'd0;
  logic [63:0] cfg_activation_timestamp = 64'd0;
  logic cfg_accept_pulse;
  logic cfg_reject_pulse;
  logic [3:0] cfg_reject_reason;
  logic cfg_pending;
  logic cfg_activation_missed_pulse;
  logic cfg_error_sticky;
  logic cfg_activation_missed_sticky;
  logic [31:0] active_block_samples;
  logic [31:0] active_product_revision;
  logic cfg_applied_valid;
  logic cfg_applied_ready = 1'b0;
  logic [63:0] cfg_applied_timestamp;
  logic [31:0] cfg_applied_previous_product_revision;
  logic [31:0] cfg_applied_new_product_revision;
  logic [31:0] cfg_applied_block_samples;

  logic m_valid;
  logic m_ready = 1'b0;
  logic m_result_complete;
  logic [63:0] m_first_sample_timestamp;
  logic [31:0] m_first_sample_fraction_q32;
  logic [31:0] m_sample_count;
  logic [31:0] m_configured_block_samples;
  logic [31:0] m_config_revision;
  logic [31:0] m_calibration_revision;
  logic [31:0] m_product_revision;
  logic [63:0] m_ch0_power;
  logic [63:0] m_ch1_power;
  logic signed [63:0] m_cross_i;
  logic signed [63:0] m_cross_q;
  logic [3:0] m_saturation_flags;
  logic [31:0] m_saturated_add_count;
  logic [15:0] m_error_flags;

  logic clear_diagnostics = 1'b0;
  logic data_error_sticky;
  logic arithmetic_saturation_sticky;
  logic channel_validity_mismatch_sticky;
  logic discontinuity_sticky;
  logic [63:0] completed_block_count;
  logic [63:0] aborted_block_count;
  logic [63:0] error_result_count;
  logic [63:0] source_overflow_count;
  logic [63:0] arithmetic_saturated_add_count;
  logic [63:0] emitted_result_count;
  logic [63:0] input_backpressure_cycle_count;

  logic [564:0] held_record;
  logic [223:0] held_cfg_applied;

  always #5 clk = ~clk;

  neptune_dual_channel_product_engine #(
    .DEFAULT_BLOCK_SAMPLES(2),
    .MAX_BLOCK_SAMPLES(16)
  ) dut (.*);

  task automatic set_idle;
    begin
      s_ch0_valid = 1'b0;
      s_ch1_valid = 1'b0;
      s_ch0_discontinuity = 1'b0;
      s_ch1_discontinuity = 1'b0;
      source_overflow_event = 1'b0;
      cfg_valid = 1'b0;
    end
  endtask

  task automatic send_pair(
    input logic [63:0] timestamp,
    input integer ch0_i,
    input integer ch0_q,
    input integer ch1_i,
    input integer ch1_q,
    input logic [31:0] config_revision,
    input logic [31:0] calibration_revision
  );
    begin
      @(negedge clk);
      s_ch0_valid = 1'b1;
      s_ch1_valid = 1'b1;
      s_ch0_i = ch0_i;
      s_ch0_q = ch0_q;
      s_ch1_i = ch1_i;
      s_ch1_q = ch1_q;
      s_ch0_timestamp = timestamp;
      s_ch1_timestamp = timestamp;
      s_ch0_fraction_q32 = 32'd0;
      s_ch1_fraction_q32 = 32'd0;
      s_ch0_config_revision = config_revision;
      s_ch1_config_revision = config_revision;
      s_ch0_calibration_revision = calibration_revision;
      s_ch1_calibration_revision = calibration_revision;
      s_ch0_discontinuity = 1'b0;
      s_ch1_discontinuity = 1'b0;
      while (!s_ready)
        @(negedge clk);
      @(posedge clk);
      #1;
      @(negedge clk);
      s_ch0_valid = 1'b0;
      s_ch1_valid = 1'b0;
    end
  endtask

  task automatic consume_result;
    begin
      if (!m_valid)
        $fatal(1, "attempted to consume an absent result");
      @(negedge clk);
      m_ready = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      m_ready = 1'b0;
      if (m_valid)
        $fatal(1, "result did not leave after ready handshake");
    end
  endtask

  task automatic submit_config(
    input logic [31:0] expected_revision,
    input logic [31:0] block_samples,
    input logic [63:0] activation_timestamp
  );
    begin
      @(negedge clk);
      if (!cfg_ready)
        $fatal(1, "configuration contact unexpectedly busy");
      cfg_expected_product_revision = expected_revision;
      cfg_block_samples = block_samples;
      cfg_activation_timestamp = activation_timestamp;
      cfg_valid = 1'b1;
      @(posedge clk);
      #1;
      if (!cfg_accept_pulse || !cfg_pending)
        $fatal(1, "valid block configuration was not accepted");
      @(negedge clk);
      cfg_valid = 1'b0;
    end
  endtask

  function automatic logic [564:0] result_bundle;
    begin
      result_bundle = {
        m_result_complete, m_first_sample_timestamp,
        m_first_sample_fraction_q32, m_sample_count,
        m_configured_block_samples, m_config_revision,
        m_calibration_revision, m_product_revision, m_ch0_power,
        m_ch1_power, m_cross_i, m_cross_q, m_saturation_flags,
        m_saturated_add_count, m_error_flags
      };
    end
  endfunction

  initial begin
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    set_idle();

    // Compare-and-swap revision protection rejects a stale writer atomically.
    @(negedge clk);
    cfg_expected_product_revision = 32'd99;
    cfg_block_samples = 32'd4;
    cfg_activation_timestamp = IMMEDIATE_TIMESTAMP;
    cfg_valid = 1'b1;
    @(posedge clk);
    #1;
    if (!cfg_reject_pulse || cfg_reject_reason != 2 || cfg_pending ||
        active_product_revision != 1 || active_block_samples != 2)
      $fatal(1, "stale configuration writer was not rejected");
    @(negedge clk);
    cfg_valid = 1'b0;

    // Exact arithmetic, first-sample identity, and output backpressure.
    send_pair(64'd100, 1, 2, 3, 4, 32'd10, 32'd20);
    send_pair(64'd101, 1, 2, 3, 4, 32'd10, 32'd20);
    if (!m_valid || !m_result_complete || m_first_sample_timestamp != 100 ||
        m_first_sample_fraction_q32 != 0 || m_sample_count != 2 ||
        m_configured_block_samples != 2 || m_config_revision != 10 ||
        m_calibration_revision != 20 || m_product_revision != 1 ||
        m_ch0_power != 10 || m_ch1_power != 50 ||
        $signed(m_cross_i) != 22 || $signed(m_cross_q) != 4 ||
        m_saturation_flags != 0 || m_saturated_add_count != 0 ||
        m_error_flags != 0)
      $fatal(1, "exact two-channel accumulation mismatch");
    held_record = result_bundle();
    repeat (3) begin
      @(posedge clk);
      #1;
      if (!m_valid || s_ready || result_bundle() !== held_record)
        $fatal(1, "result changed or input reopened under backpressure");
    end
    consume_result();

    // A missing lane produces a fail-closed zeroed result.
    @(negedge clk);
    s_ch0_valid = 1'b1;
    s_ch1_valid = 1'b0;
    s_ch0_timestamp = 64'd110;
    s_ch0_fraction_q32 = 32'd0;
    s_ch0_config_revision = 32'd10;
    s_ch0_calibration_revision = 32'd20;
    @(posedge clk);
    #1;
    @(negedge clk);
    s_ch0_valid = 1'b0;
    if (!m_valid || m_result_complete || !m_error_flags[0] ||
        m_sample_count != 0 || m_ch0_power != 0 || m_cross_i != 0 ||
        !channel_validity_mismatch_sticky)
      $fatal(1, "channel-valid mismatch was not fail-closed");
    consume_result();

    // A signal-state revision transition cannot bisect a product block.
    send_pair(64'd120, 2, 1, 4, -1, 32'd10, 32'd20);
    send_pair(64'd121, 2, 1, 4, -1, 32'd11, 32'd20);
    if (!m_valid || !m_error_flags[6] || m_sample_count != 1 ||
        m_ch0_power != 0 || m_ch1_power != 0 || m_cross_i != 0 ||
        m_cross_q != 0 || m_config_revision != 10)
      $fatal(1, "mid-block revision change was not rejected");
    consume_result();

    // Independent source time is checked before any arithmetic is admitted.
    @(negedge clk);
    s_ch0_valid = 1'b1;
    s_ch1_valid = 1'b1;
    s_ch0_timestamp = 64'd130;
    s_ch1_timestamp = 64'd131;
    s_ch0_fraction_q32 = 32'd0;
    s_ch1_fraction_q32 = 32'd0;
    s_ch0_config_revision = 32'd10;
    s_ch1_config_revision = 32'd10;
    s_ch0_calibration_revision = 32'd20;
    s_ch1_calibration_revision = 32'd20;
    @(posedge clk);
    #1;
    @(negedge clk);
    s_ch0_valid = 1'b0;
    s_ch1_valid = 1'b0;
    if (!m_valid || !m_error_flags[1] || m_sample_count != 0)
      $fatal(1, "channel timestamp mismatch was not rejected");
    consume_result();

    // Channel-local calibration state may not be merged under one revision.
    @(negedge clk);
    s_ch0_valid = 1'b1;
    s_ch1_valid = 1'b1;
    s_ch0_timestamp = 64'd135;
    s_ch1_timestamp = 64'd135;
    s_ch0_config_revision = 32'd10;
    s_ch1_config_revision = 32'd10;
    s_ch0_calibration_revision = 32'd20;
    s_ch1_calibration_revision = 32'd21;
    @(posedge clk);
    #1;
    @(negedge clk);
    s_ch0_valid = 1'b0;
    s_ch1_valid = 1'b0;
    s_ch1_calibration_revision = 32'd20;
    if (!m_valid || !m_error_flags[5] || m_sample_count != 0)
      $fatal(1, "channel calibration mismatch was not rejected");
    consume_result();

    // Discontinuity is an explicit aborted descriptor, including lane skew.
    @(negedge clk);
    s_ch0_valid = 1'b1;
    s_ch1_valid = 1'b1;
    s_ch0_timestamp = 64'd140;
    s_ch1_timestamp = 64'd140;
    s_ch0_discontinuity = 1'b1;
    s_ch1_discontinuity = 1'b0;
    @(posedge clk);
    #1;
    @(negedge clk);
    s_ch0_valid = 1'b0;
    s_ch1_valid = 1'b0;
    s_ch0_discontinuity = 1'b0;
    if (!m_valid || !m_error_flags[2] || !m_error_flags[3] ||
        !discontinuity_sticky)
      $fatal(1, "discontinuity mismatch was not explicit");
    consume_result();

    // Immediate policy activation is atomic with the next block's first beat.
    submit_config(32'd1, 32'd1, IMMEDIATE_TIMESTAMP);
    send_pair(64'd200, 1, 2, 3, 4, 32'd10, 32'd20);
    if (!m_valid || !m_result_complete || m_sample_count != 1 ||
        m_configured_block_samples != 1 || m_product_revision != 2 ||
        active_product_revision != 2 || active_block_samples != 1 ||
        !cfg_applied_valid || cfg_applied_timestamp != 200 ||
        cfg_applied_previous_product_revision != 1 ||
        cfg_applied_new_product_revision != 2 ||
        cfg_applied_block_samples != 1)
      $fatal(1, "immediate atomic block configuration mismatch");
    held_cfg_applied = {
      cfg_applied_timestamp,
      cfg_applied_previous_product_revision,
      cfg_applied_new_product_revision,
      cfg_applied_block_samples,
      active_product_revision,
      active_block_samples
    };
    consume_result();
    repeat (2) begin
      @(posedge clk);
      #1;
      if (!cfg_applied_valid || {
          cfg_applied_timestamp,
          cfg_applied_previous_product_revision,
          cfg_applied_new_product_revision,
          cfg_applied_block_samples,
          active_product_revision,
          active_block_samples
        } !== held_cfg_applied)
        $fatal(1, "configuration event changed under backpressure");
    end
    @(negedge clk);
    cfg_applied_ready = 1'b1;
    @(posedge clk);
    #1;
    @(negedge clk);
    cfg_applied_ready = 1'b0;
    if (cfg_applied_valid)
      $fatal(1, "configuration event did not transfer");

    // A finite schedule also applies to the exact next block boundary.
    submit_config(32'd2, 32'd2, 64'd300);
    send_pair(64'd299, 1, 0, 1, 0, 32'd10, 32'd20);
    if (!m_valid || m_product_revision != 2 || m_sample_count != 1)
      $fatal(1, "old one-sample policy changed early");
    consume_result();
    send_pair(64'd300, 1, 0, 1, 0, 32'd10, 32'd20);
    if (m_valid || active_product_revision != 3 ||
        active_block_samples != 2)
      $fatal(1, "finite policy did not activate on exact boundary");
    // Consume its held state-change event before later requests.
    @(negedge clk);
    cfg_applied_ready = 1'b1;
    @(posedge clk);
    #1;
    @(negedge clk);
    cfg_applied_ready = 1'b0;
    send_pair(64'd301, 1, 0, 1, 0, 32'd10, 32'd20);
    if (!m_valid || !m_result_complete || m_sample_count != 2 ||
        m_first_sample_timestamp != 300 || m_product_revision != 3)
      $fatal(1, "new two-sample policy result mismatch");
    consume_result();

    // A target that lands inside a block is rejected, never applied late.
    submit_config(32'd3, 32'd1, 64'd400);
    send_pair(64'd399, 1, 0, 1, 0, 32'd10, 32'd20);
    send_pair(64'd400, 1, 0, 1, 0, 32'd10, 32'd20);
    if (!m_valid || m_product_revision != 3 ||
        !cfg_activation_missed_pulse || !cfg_activation_missed_sticky ||
        cfg_pending || active_product_revision != 3 ||
        active_block_samples != 2)
      $fatal(1, "off-boundary finite activation did not fail closed");
    consume_result();

    // Saturating arithmetic is usable only as explicitly flagged metadata.
    send_pair(64'd500, 1, 0, 1, 0, 32'd10, 32'd20);
    force dut.power0_acc = 64'hffff_ffff_ffff_ffff;
    send_pair(64'd501, 1, 0, 1, 0, 32'd10, 32'd20);
    release dut.power0_acc;
    if (!m_valid || m_result_complete || !m_saturation_flags[0] ||
        m_saturated_add_count != 1 || !m_error_flags[9] ||
        m_ch0_power != 64'hffff_ffff_ffff_ffff ||
        !arithmetic_saturation_sticky ||
        arithmetic_saturated_add_count == 0)
      $fatal(1, "arithmetic saturation metadata mismatch");

    // Upstream loss while a result is held cannot overwrite that result.
    held_record = result_bundle();
    @(negedge clk);
    source_overflow_timestamp = 64'd600;
    source_overflow_fraction_q32 = 32'd0;
    source_overflow_event = 1'b1;
    @(posedge clk);
    #1;
    if (!m_valid || result_bundle() !== held_record ||
        source_overflow_count != 1)
      $fatal(1, "source overflow overwrote a backpressured result");
    @(negedge clk);
    source_overflow_event = 1'b0;
    m_ready = 1'b1;
    @(posedge clk);
    #1;
    if (!m_valid || m_result_complete || !m_error_flags[8] ||
        m_first_sample_timestamp != 600 || m_sample_count != 0 ||
        m_ch0_power != 0 || m_ch1_power != 0 || m_cross_i != 0 ||
        m_cross_q != 0)
      $fatal(1, "deferred source-overflow descriptor mismatch");
    @(posedge clk);
    #1;
    if (m_valid)
      $fatal(1, "deferred source-overflow descriptor did not transfer");
    @(negedge clk);
    m_ready = 1'b0;

    if (completed_block_count != 6 || aborted_block_count != 1 ||
        error_result_count != 7 || emitted_result_count != 12 ||
        !data_error_sticky)
      $fatal(1,
        "diagnostic totals mismatch complete=%0d abort=%0d errors=%0d emitted=%0d",
        completed_block_count, aborted_block_count, error_result_count,
        emitted_result_count);

    $display("tb_neptune_dual_channel_product_engine PASS");
    $finish;
  end
endmodule
