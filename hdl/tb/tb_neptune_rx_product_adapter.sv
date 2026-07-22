`timescale 1ns/1ps
module tb_neptune_rx_product_adapter;
  logic clk = 0;
  logic rst_n = 0;
  logic [31:0] selected_sample_format = 3;
  logic [31:0] fixed_device_state_revision = 11;
  logic [31:0] fixed_state_flags = 32'h200;
  logic fixed_valid = 0;
  logic fixed_ready;
  logic [31:0] fixed_s16 = 32'hf830_03e8;
  logic [23:0] fixed_s12p = 24'habc123;
  logic [15:0] fixed_s8 = 16'h817f;
  logic [1:0] fixed_s8_clipping = 2'b10;
  logic [1:0] fixed_s12p_clipping = 2'b01;
  logic [63:0] fixed_timestamp = 100;
  logic [10:0] fixed_phase_numerator = 17;
  logic [31:0] fixed_config_revision = 7;
  logic [31:0] fixed_calibration_revision = 9;
  logic fixed_discontinuity = 1;
  logic s8bf_valid = 0;
  logic s8bf_ready;
  logic signed [7:0] s8bf_i = -8'sd12;
  logic signed [7:0] s8bf_q = 8'sd34;
  logic s8bf_block_start = 1;
  logic s8bf_block_end = 0;
  logic signed [5:0] s8bf_reconstruction_exponent = -3;
  logic [31:0] s8bf_block_sample_count = 4;
  logic [31:0] s8bf_block_rms_q16_16 = 32'h0012_3456;
  logic [31:0] s8bf_block_peak_q16_16 = 32'h0060_0000;
  logic [31:0] s8bf_block_clipping_count = 2;
  logic [63:0] s8bf_timestamp = 200;
  logic [10:0] s8bf_phase_numerator = 500;
  logic [31:0] s8bf_config_revision = 8;
  logic [31:0] s8bf_calibration_revision = 10;
  logic [31:0] s8bf_device_state_revision = 12;
  logic [31:0] s8bf_state_flags = 32'h400;
  logic s8bf_discontinuity = 0;
  logic m_valid;
  logic m_ready = 0;
  logic [63:0] m_data;
  logic [31:0] m_packet_type;
  logic [31:0] m_sample_format;
  logic [31:0] m_channel_mask;
  logic [63:0] m_sample_timestamp;
  logic [31:0] m_config_revision;
  logic [31:0] m_calibration_revision;
  logic [31:0] m_device_state_revision;
  logic [31:0] m_flags;
  logic [10:0] m_resampler_phase_numerator;
  logic [3:0] m_clipping_components;
  logic [31:0] m_sample_peak_q16;
  logic m_block_start;
  logic m_block_end;
  logic m_stats_valid;
  logic signed [31:0] m_quantization_exponent;
  logic [31:0] m_block_rms_q16;
  logic [31:0] m_block_peak_q16;
  logic [31:0] m_block_clipping_count;
  logic [31:0] m_stats_sample_count;
  logic clear_diagnostics = 0;
  logic invalid_format_sticky;
  logic source_conflict_sticky;
  logic [561:0] held_bundle;

  wire [561:0] output_bundle = {
    m_data, m_packet_type, m_sample_format, m_channel_mask,
    m_sample_timestamp, m_config_revision, m_calibration_revision,
    m_device_state_revision, m_flags, m_resampler_phase_numerator,
    m_clipping_components, m_sample_peak_q16, m_block_start, m_block_end,
    m_stats_valid, m_quantization_exponent, m_block_rms_q16,
    m_block_peak_q16, m_block_clipping_count, m_stats_sample_count
  };

  always #5 clk = ~clk;
  neptune_rx_product_adapter dut (.*);

  initial begin
    #100000;
    $fatal(1, "tb_neptune_rx_product_adapter timeout");
  end

  initial begin
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1;

    // Capture a fixed S8 beat, then mutate every live input while stalled.
    fixed_valid = 1;
    wait (fixed_ready);
    @(posedge clk);
    @(negedge clk);
    fixed_valid = 0;
    if (!m_valid || m_data !== 64'h0000_0000_0000_817f ||
        m_packet_type !== 3 || m_sample_format !== 3 || m_channel_mask !== 1 ||
        m_sample_timestamp !== 100 || m_config_revision !== 7 ||
        m_calibration_revision !== 9 || m_device_state_revision !== 11 ||
        m_flags !== 32'h202 || m_resampler_phase_numerator !== 17 ||
        m_clipping_components !== 4'b0010 ||
        m_sample_peak_q16 !== 32'h07d0_0000 || m_stats_valid ||
        m_quantization_exponent !== 0)
      $fatal(1, "fixed S8 mapping mismatch");
    held_bundle = output_bundle;
    selected_sample_format = 4;
    fixed_s16 = 0;
    fixed_timestamp = 999;
    repeat (4) begin
      @(negedge clk);
      if (!m_valid || output_bundle !== held_bundle)
        $fatal(1, "adapter output changed under backpressure");
    end
    m_ready = 1;
    @(posedge clk);
    @(negedge clk);
    m_ready = 0;

    // S8BF maps final block statistics and the exact first-sample phase.
    s8bf_valid = 1;
    wait (s8bf_ready);
    @(posedge clk);
    @(negedge clk);
    s8bf_valid = 0;
    if (!m_valid || m_data !== 64'h0000_0000_0000_22f4 ||
        m_packet_type !== 3 || m_sample_format !== 4 ||
        m_sample_timestamp !== 200 || m_config_revision !== 8 ||
        m_calibration_revision !== 10 || m_device_state_revision !== 12 ||
        m_flags !== 32'h400 ||
        m_resampler_phase_numerator !== 500 || !m_block_start ||
        m_block_end || !m_stats_valid || m_quantization_exponent !== -3 ||
        m_block_rms_q16 !== 32'h0012_3456 ||
        m_block_peak_q16 !== 32'h0060_0000 ||
        m_block_clipping_count !== 2 || m_stats_sample_count !== 4)
      $fatal(1, "S8BF mapping mismatch");
    // While that S8BF beat occupies the elastic output, present a fixed beat
    // under S8 and then flip the live selection to S8BF. The fixed beat must
    // retain S8 identity and drain after the older S8BF beat.
    selected_sample_format = 3;
    fixed_timestamp = 64'd300;
    fixed_s8 = 16'h12ef;
    fixed_valid = 1;
    @(posedge clk);
    @(negedge clk);
    if (fixed_ready || !dut.fixed_format_locked)
      $fatal(1, "held fixed beat did not snapshot its old format");
    selected_sample_format = 4;
    m_ready = 1;
    #1;
    if (!fixed_ready)
      $fatal(1, "snapshotted fixed beat wedged after format flip");
    @(posedge clk);
    @(negedge clk);
    m_ready = 0;
    fixed_valid = 0;
    if (!m_valid || m_sample_format !== 3 || m_packet_type !== 3 ||
        m_sample_timestamp !== 300 || m_data[15:0] !== 16'h12ef)
      $fatal(1, "snapshotted fixed beat lost old format metadata");
    m_ready = 1;
    @(posedge clk);
    @(negedge clk);
    m_ready = 0;

    // Also cover the atomic boundary: fixed_valid first appears in the same
    // cycle that the live selection flips to S8BF. The prior selected format
    // is the only truthful tag for that already-produced fixed beat.
    selected_sample_format = 3;
    @(posedge clk);
    @(negedge clk);
    fixed_timestamp = 64'd301;
    fixed_s8 = 16'h34cd;
    fixed_valid = 1;
    selected_sample_format = 4;
    #1;
    if (!fixed_ready)
      $fatal(1, "atomic fixed-to-S8BF transition wedged fixed beat");
    @(posedge clk);
    @(negedge clk);
    fixed_valid = 0;
    if (!m_valid || m_sample_format !== 3 || m_sample_timestamp !== 301 ||
        m_data[15:0] !== 16'h34cd)
      $fatal(1, "atomic transition lost prior fixed format");
    m_ready = 1;
    @(posedge clk);
    @(negedge clk);
    m_ready = 0;

    // A delayed S8BF result receives drain priority over a simultaneous fixed
    // beat. The conflict remains sticky, but both sources cannot deadlock.
    selected_sample_format = 3;
    fixed_valid = 1;
    s8bf_valid = 1;
    #1;
    if (fixed_ready || !s8bf_ready)
      $fatal(1, "S8BF drain priority mismatch");
    @(posedge clk);
    @(negedge clk);
    fixed_valid = 0;
    s8bf_valid = 0;
    if (!m_valid || m_sample_format != 4 ||
        m_device_state_revision != 12 || m_flags != 32'h400)
      $fatal(1, "delayed S8BF result was not retained");
    m_ready = 1;
    @(posedge clk);
    @(negedge clk);
    m_ready = 0;

    // Unsupported formats remain fail-closed and sticky.
    selected_sample_format = 99;
    fixed_valid = 1;
    @(posedge clk);
    @(negedge clk);
    fixed_valid = 0;
    if (!source_conflict_sticky || !invalid_format_sticky || m_valid)
      $fatal(1, "adapter fail-closed diagnostics mismatch");

    clear_diagnostics = 1;
    @(posedge clk);
    @(negedge clk);
    clear_diagnostics = 0;
    if (source_conflict_sticky || invalid_format_sticky)
      $fatal(1, "adapter diagnostics did not clear");

    $display("tb_neptune_rx_product_adapter PASS");
    $finish;
  end
endmodule
