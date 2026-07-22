`timescale 1ns/1ps
module tb_neptune_rx_dma_endpoint;
  logic clk = 0;
  logic rst_n = 0;
  logic stream_enable = 1;
  logic stream_restart = 0;
  logic [31:0] stream_id = 32'h1234_5678;
  logic [31:0] packet_type = 3;
  logic [31:0] sample_format = 4;
  logic [31:0] channel_mask = 1;
  logic [31:0] samples_per_slot = 3;
  logic s_valid = 0;
  logic s_ready;
  logic [63:0] s_data = 0;
  logic [63:0] s_sample_timestamp = 0;
  logic [31:0] s_config_revision = 7;
  logic [31:0] s_calibration_revision = 9;
  logic [31:0] s_device_state_revision = 11;
  logic [31:0] s_flags = 0;
  logic [10:0] s_resampler_phase_numerator = 0;
  logic [3:0] s_clipping_components = 0;
  logic [31:0] s_sample_peak_q16 = 0;
  logic s_block_start = 0;
  logic s_block_end = 0;
  logic s_stats_valid = 0;
  logic signed [31:0] s_quantization_exponent = 0;
  logic [31:0] s_block_rms_q16 = 0;
  logic [31:0] s_block_peak_q16 = 0;
  logic [31:0] s_block_clipping_count = 0;
  logic [31:0] s_stats_sample_count = 0;
  logic source_overflow_event = 0;
  logic clear_diagnostics = 0;
  logic m_axis_tvalid;
  logic m_axis_tready = 0;
  logic [31:0] m_axis_tdata;
  logic [3:0] m_axis_tkeep;
  logic m_axis_tlast;
  logic [63:0] stream_sequence;
  logic [63:0] accepted_samples;
  logic [63:0] completed_blocks;
  logic [63:0] source_overflow_count;
  logic [31:0] discontinuity_revision;
  logic [31:0] fifo_high_watermark;
  logic [31:0] descriptor_starvation_count;
  logic overflow_sticky;
  logic metadata_error_sticky;
  logic revision_exhausted;
  logic busy;

  logic [31:0] observed_word [0:5][0:33];
  logic [3:0] observed_keep [0:5][0:33];
  logic observed_last [0:5][0:33];
  integer observed_frame = 0;
  integer observed_index = 0;
  logic [31:0] stalled_data;
  logic [3:0] stalled_keep;
  logic stalled_last;

  always #5 clk = ~clk;

  neptune_rx_dma_endpoint #(
    .MAX_SAMPLES_PER_SLOT(4),
    .MAX_PAYLOAD_BYTES(32)
  ) dut (.*);

  always @(posedge clk) begin
    if (m_axis_tvalid && m_axis_tready) begin
      if (observed_frame >= 6 || observed_index >= 34)
        $fatal(1, "unexpected DMA output geometry");
      observed_word[observed_frame][observed_index] = m_axis_tdata;
      observed_keep[observed_frame][observed_index] = m_axis_tkeep;
      observed_last[observed_frame][observed_index] = m_axis_tlast;
      if (m_axis_tlast) begin
        if (observed_index != (observed_frame == 5 ? 32 : 33))
          $fatal(1, "DMA frame ended at word %0d", observed_index);
        observed_frame = observed_frame + 1;
        observed_index = 0;
      end else begin
        observed_index = observed_index + 1;
      end
    end
  end

  task automatic set_beat(
    input logic signed [7:0] value_i,
    input logic signed [7:0] value_q,
    input logic [63:0] timestamp,
    input logic first,
    input logic last,
    input logic [31:0] flags,
    input logic [10:0] phase,
    input logic [31:0] config_revision,
    input logic [31:0] calibration_revision,
    input logic [31:0] device_revision,
    input logic signed [31:0] exponent,
    input logic [31:0] rms,
    input logic [31:0] peak,
    input logic [31:0] clips
  );
    begin
      s_data = {48'd0, value_q[7:0], value_i[7:0]};
      s_sample_timestamp = timestamp;
      s_block_start = first;
      s_block_end = last;
      s_flags = flags;
      s_resampler_phase_numerator = phase;
      s_config_revision = config_revision;
      s_calibration_revision = calibration_revision;
      s_device_state_revision = device_revision;
      s_stats_valid = first;
      s_quantization_exponent = exponent;
      s_block_rms_q16 = rms;
      s_block_peak_q16 = peak;
      s_block_clipping_count = clips;
      s_stats_sample_count = 3;
      s_sample_peak_q16 = peak;
      s_clipping_components = 0;
    end
  endtask

  task automatic send_beat(
    input logic signed [7:0] value_i,
    input logic signed [7:0] value_q,
    input logic [63:0] timestamp,
    input logic first,
    input logic last,
    input logic [31:0] flags,
    input logic [10:0] phase,
    input logic [31:0] config_revision,
    input logic [31:0] calibration_revision,
    input logic [31:0] device_revision,
    input logic signed [31:0] exponent,
    input logic [31:0] rms,
    input logic [31:0] peak,
    input logic [31:0] clips
  );
    begin
      @(negedge clk);
      set_beat(value_i, value_q, timestamp, first, last, flags, phase,
               config_revision, calibration_revision, device_revision,
               exponent, rms, peak, clips);
      s_valid = 1;
      while (!s_ready)
        @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      s_valid = 0;
      s_block_start = 0;
      s_block_end = 0;
      s_stats_valid = 0;
      s_flags = 0;
    end
  endtask

  task automatic check_header(
    input integer frame,
    input logic [31:0] flags,
    input logic [63:0] sequence_value,
    input logic [63:0] timestamp,
    input logic [31:0] config_revision,
    input logic [31:0] calibration_revision,
    input logic [31:0] device_revision,
    input logic [31:0] discontinuity,
    input logic signed [31:0] exponent,
    input logic [31:0] rms,
    input logic [31:0] peak,
    input logic [31:0] clips,
    input logic [31:0] phase,
    input logic [63:0] output_index,
    input logic [31:0] payload0,
    input logic [15:0] payload1
  );
    integer word_index;
    begin
      if (observed_word[frame][0] !== 32'h4c42_534e ||
          observed_word[frame][1] !== 32'd128 ||
          observed_word[frame][2] !== flags ||
          observed_word[frame][3] !== 32'd6 ||
          observed_word[frame][4] !== 32'h1234_5678 ||
          observed_word[frame][5] !== 32'd1 ||
          observed_word[frame][6] !== 32'd4 ||
          observed_word[frame][7] !== 32'd3 ||
          observed_word[frame][8] !== sequence_value[31:0] ||
          observed_word[frame][9] !== sequence_value[63:32] ||
          observed_word[frame][10] !== timestamp[31:0] ||
          observed_word[frame][11] !== timestamp[63:32] ||
          observed_word[frame][12] !== config_revision ||
          observed_word[frame][13] !== calibration_revision ||
          observed_word[frame][14] !== device_revision ||
          observed_word[frame][15] !== discontinuity ||
          observed_word[frame][16] !== exponent ||
          observed_word[frame][17] !== rms ||
          observed_word[frame][18] !== peak ||
          observed_word[frame][19] !== clips ||
          observed_word[frame][20] !== 32'd3 ||
          observed_word[frame][21] !== phase ||
          observed_word[frame][22] !== output_index[31:0] ||
          observed_word[frame][23] !== output_index[63:32])
        $fatal(1, "DMA header mismatch in frame %0d", frame);
      for (word_index = 24; word_index < 32; word_index = word_index + 1)
        if (observed_word[frame][word_index] !== 0)
          $fatal(1, "reserved header word %0d is nonzero", word_index);
      if (observed_word[frame][32] !== payload0 ||
          observed_word[frame][33][15:0] !== payload1 ||
          observed_word[frame][33][31:16] !== 0)
        $fatal(1, "DMA payload mismatch in frame %0d", frame);
      for (word_index = 0; word_index < 33; word_index = word_index + 1)
        if (observed_keep[frame][word_index] !== 4'hf ||
            observed_last[frame][word_index])
          $fatal(1, "DMA framing mismatch at frame=%0d word=%0d",
                 frame, word_index);
      if (observed_keep[frame][33] !== 4'hf ||
          !observed_last[frame][33])
        $fatal(1, "DMA final keep/last mismatch in frame %0d", frame);
    end
  endtask

  task automatic send_fixed_s8(
    input logic signed [7:0] value_i,
    input logic signed [7:0] value_q,
    input logic [63:0] timestamp,
    input logic [10:0] phase,
    input logic [31:0] config_revision
  );
    begin
      @(negedge clk);
      s_data = {48'd0, value_q[7:0], value_i[7:0]};
      s_sample_timestamp = timestamp;
      s_resampler_phase_numerator = phase;
      s_config_revision = config_revision;
      s_calibration_revision = 10;
      s_device_state_revision = 12;
      s_flags = 0;
      s_block_start = 0;
      s_block_end = 0;
      s_stats_valid = 0;
      s_clipping_components = 0;
      s_sample_peak_q16 = 0;
      s_valid = 1;
      while (!s_ready)
        @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      s_valid = 0;
    end
  endtask

  task automatic check_fixed_header(
    input integer frame,
    input logic [31:0] sample_count,
    input logic [31:0] payload_bytes,
    input logic [63:0] sequence_value,
    input logic [63:0] timestamp,
    input logic [31:0] config_revision,
    input logic [10:0] phase,
    input logic [63:0] output_index,
    input logic [31:0] payload0,
    input logic [31:0] payload1
  );
    integer word_index;
    begin
      if (observed_word[frame][0] !== 32'h4c42_534e ||
          observed_word[frame][1] !== 32'd128 ||
          observed_word[frame][2] !== 32'd1 ||
          observed_word[frame][3] !== payload_bytes ||
          observed_word[frame][4] !== 32'h1234_5678 ||
          observed_word[frame][5] !== 32'd1 ||
          observed_word[frame][6] !== 32'd3 ||
          observed_word[frame][7] !== sample_count ||
          observed_word[frame][8] !== sequence_value[31:0] ||
          observed_word[frame][9] !== sequence_value[63:32] ||
          observed_word[frame][10] !== timestamp[31:0] ||
          observed_word[frame][11] !== timestamp[63:32] ||
          observed_word[frame][12] !== config_revision ||
          observed_word[frame][13] !== 32'd10 ||
          observed_word[frame][14] !== 32'd12 ||
          observed_word[frame][15] !== 32'd1 ||
          observed_word[frame][16] !== 0 ||
          observed_word[frame][17] !== 0 ||
          observed_word[frame][18] !== 0 ||
          observed_word[frame][19] !== 0 ||
          observed_word[frame][20] !== 32'd3 ||
          observed_word[frame][21] !== phase ||
          observed_word[frame][22] !== output_index[31:0] ||
          observed_word[frame][23] !== output_index[63:32])
        $fatal(1, "fixed DMA header mismatch in frame %0d", frame);
      for (word_index = 24; word_index < 32; word_index = word_index + 1)
        if (observed_word[frame][word_index] !== 0)
          $fatal(1, "fixed reserved header mismatch in frame %0d", frame);
      if (observed_word[frame][32] !== payload0 ||
          observed_word[frame][33] !== payload1)
        $fatal(1, "fixed DMA payload/padding mismatch in frame %0d", frame);
      for (word_index = 0; word_index < 34; word_index = word_index + 1)
        if (observed_keep[frame][word_index] !== 4'hf ||
            observed_last[frame][word_index] !== (word_index == 33))
          $fatal(1, "fixed DMA framing mismatch frame=%0d word=%0d",
                 frame, word_index);
    end
  endtask

  initial begin
    #1000000;
    $fatal(1, "tb_neptune_rx_dma_endpoint timeout");
  end

  initial begin
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1;

    // Fill both banks while DMA is stopped. Metadata changes only on a slot
    // boundary and therefore remains exact for every sample in each frame.
    send_beat(8'sd1, -8'sd1, 64'd100, 1, 0, 32'h200, 11'd17,
              7, 9, 11, 3, 32'h0012_3456, 32'h0070_0000, 2);
    send_beat(8'sd2, -8'sd2, 64'd101, 0, 0, 0, 11'd0,
              7, 9, 11, 3, 0, 0, 0);
    send_beat(8'sd3, -8'sd3, 64'd102, 0, 1, 0, 11'd0,
              7, 9, 11, 3, 0, 0, 0);
    send_beat(8'sd4, -8'sd4, 64'd103, 1, 0, 32'h400, 11'd500,
              8, 10, 12, -2, 32'h0022_2222, 32'h0060_0000, 0);
    send_beat(8'sd5, -8'sd5, 64'd104, 0, 0, 0, 11'd0,
              8, 10, 12, -2, 0, 0, 0);
    send_beat(8'sd6, -8'sd6, 64'd105, 0, 1, 0, 11'd0,
              8, 10, 12, -2, 0, 0, 0);

    wait (dut.buffer_full == 2'b11 && m_axis_tvalid);
    @(negedge clk);
    stalled_data = m_axis_tdata;
    stalled_keep = m_axis_tkeep;
    stalled_last = m_axis_tlast;
    repeat (3) begin
      @(negedge clk);
      if (!m_axis_tvalid || m_axis_tdata !== stalled_data ||
          m_axis_tkeep !== stalled_keep || m_axis_tlast !== stalled_last)
        $fatal(1, "AXI output changed under backpressure");
    end

    // Hold the first beat of block 2 while both banks are full. The endpoint
    // must not accept or alter it. A separately proven ingress overflow is
    // latched and attached to this next block as a discontinuity.
    set_beat(8'sd7, -8'sd7, 64'd200, 1, 0, 0, 11'd0,
             8, 10, 12, 1, 32'h0033_3333, 32'h0050_0000, 0);
    s_valid = 1;
    source_overflow_event = 1;
    if (s_ready)
      $fatal(1, "full endpoint accepted a sample");
    @(posedge clk);
    @(negedge clk);
    source_overflow_event = 0;
    if (accepted_samples !== 6 || !overflow_sticky ||
        source_overflow_count !== 1 || discontinuity_revision !== 1)
      $fatal(1, "overflow was not latched without consuming the beat");

    m_axis_tready = 1;
    while (!s_ready)
      @(negedge clk);
    @(posedge clk);
    @(negedge clk);
    s_valid = 0;
    s_block_start = 0;
    s_stats_valid = 0;

    send_beat(8'sd8, -8'sd8, 64'd201, 0, 0, 0, 11'd0,
              8, 10, 12, 1, 0, 0, 0);
    send_beat(8'sd9, -8'sd9, 64'd202, 0, 1, 0, 11'd0,
              8, 10, 12, 1, 0, 0, 0);

    wait (observed_frame == 3);
    @(posedge clk);
    #1;
    check_header(0, 32'h0000_0301, 64'd0, 64'd100, 7, 9, 11, 0,
                 3, 32'h0012_3456, 32'h0070_0000, 2, 17, 0,
                 32'hfe02_ff01, 16'hfd03);
    check_header(1, 32'h0000_0401, 64'd1, 64'd103, 8, 10, 12, 0,
                 -2, 32'h0022_2222, 32'h0060_0000, 0, 500, 3,
                 32'hfb05_fc04, 16'hfa06);
    check_header(2, 32'h0000_0087, 64'd2, 64'd200, 8, 10, 12, 1,
                 1, 32'h0033_3333, 32'h0050_0000, 0, 0, 6,
                 32'hf808_f907, 16'hf709);
    if (accepted_samples !== 9 || completed_blocks !== 3 ||
        stream_sequence !== 3 || fifo_high_watermark !== 2 ||
        descriptor_starvation_count == 0 || metadata_error_sticky ||
        revision_exhausted || busy)
      $fatal(1, "DMA endpoint status/counters mismatch");

    // A normal revision boundary closes the partial fixed slot without
    // consuming the first new-revision beat. Keep DMA backpressured across the
    // split so descriptor lifetime and zero padding are exercised as well.
    sample_format = 3;
    packet_type = 3;
    samples_per_slot = 3;
    m_axis_tready = 0;
    send_fixed_s8(8'sd10, -8'sd10, 64'd203, 11'd608, 20);
    @(negedge clk);
    s_data = {48'd0, 8'hf5, 8'h0b};
    s_sample_timestamp = 64'd204;
    s_resampler_phase_numerator = 11'd609;
    s_config_revision = 21;
    s_calibration_revision = 10;
    s_device_state_revision = 12;
    s_stats_valid = 0;
    s_block_start = 0;
    s_block_end = 0;
    s_valid = 1;
    #1;
    if (s_ready)
      $fatal(1, "revision-boundary beat was consumed into old slot");
    @(posedge clk);
    #1;
    if (metadata_error_sticky || accepted_samples !== 10 ||
        dut.desc_sample_count[!dut.write_bank] !== 1 ||
        dut.desc_payload_bytes[!dut.write_bank] !== 2)
      $fatal(1, "partial revision boundary did not close exactly");
    @(negedge clk);
    while (!s_ready)
      @(negedge clk);
    @(posedge clk);
    @(negedge clk);
    s_valid = 0;
    send_fixed_s8(8'sd12, -8'sd12, 64'd205, 11'd610, 21);
    send_fixed_s8(8'sd13, -8'sd13, 64'd206, 11'd611, 21);

    // Both banks now contain fixed-capacity frames. Every payload transfer is
    // full-valid; bytes beyond each header's actual payload length are zero.
    if (dut.buffer_full != 2'b11)
      $fatal(1, "boundary-under-backpressure did not retain both banks");
    m_axis_tready = 1;
    wait (observed_frame == 5);
    @(posedge clk);
    #1;
    check_fixed_header(3, 1, 2, 3, 203, 20, 608, 9,
                       32'h0000_f60a, 32'h0000_0000);
    check_fixed_header(4, 3, 6, 4, 204, 21, 609, 10,
                       32'hf40c_f50b, 32'h0000_f30d);
    if (accepted_samples !== 13 || completed_blocks !== 5 ||
        stream_sequence !== 5 || metadata_error_sticky ||
        revision_exhausted || busy)
      $fatal(1, "revision-split endpoint status mismatch");

    // S12P can have a configured capacity that is not AXI-word aligned. A
    // one-sample/three-byte logical payload therefore transfers one full-valid
    // word with an explicit zero pad byte and an aligned four-byte descriptor.
    sample_format = 2;
    packet_type = 2;
    samples_per_slot = 1;
    @(negedge clk);
    s_data = {40'd0, 24'ha1b2c3};
    s_sample_timestamp = 64'd207;
    s_resampler_phase_numerator = 0;
    s_config_revision = 40;
    s_calibration_revision = 10;
    s_device_state_revision = 12;
    s_flags = 0;
    s_stats_valid = 0;
    s_block_start = 0;
    s_block_end = 0;
    s_valid = 1;
    while (!s_ready)
      @(negedge clk);
    @(posedge clk);
    @(negedge clk);
    s_valid = 0;
    wait (observed_frame == 6);
    @(posedge clk);
    #1;
    if (observed_word[5][2] !== 1 || observed_word[5][3] !== 3 ||
        observed_word[5][6] !== 2 || observed_word[5][7] !== 1 ||
        observed_word[5][8] !== 5 || observed_word[5][10] !== 207 ||
        observed_word[5][12] !== 40 || observed_word[5][13] !== 10 ||
        observed_word[5][14] !== 12 || observed_word[5][15] !== 1 ||
        observed_word[5][20] !== 2 || observed_word[5][21] !== 0 ||
        observed_word[5][22] !== 13 ||
        observed_word[5][32] !== 32'h00a1_b2c3 ||
        observed_keep[5][32] !== 4'hf || !observed_last[5][32])
      $fatal(1, "S12P aligned-capacity padding mismatch");
    if (accepted_samples !== 14 || completed_blocks !== 6 ||
        stream_sequence !== 6 || busy)
      $fatal(1, "S12P aligned-capacity status mismatch");

    // S8BF is self-framing. A new identity before its declared block_end must
    // fail closed rather than publishing statistics for a truncated block.
    sample_format = 4;
    packet_type = 3;
    samples_per_slot = 3;
    send_beat(8'sd14, -8'sd14, 64'd208, 1, 0, 0, 11'd772,
              30, 10, 12, 1, 32'h1000, 32'h2000, 0);
    @(negedge clk);
    sample_format = 3;
    s_data = {48'd0, 8'hf1, 8'h0f};
    s_sample_timestamp = 64'd209;
    s_resampler_phase_numerator = 11'd773;
    s_config_revision = 31;
    s_stats_valid = 0;
    s_block_start = 0;
    s_block_end = 0;
    s_valid = 1;
    #1;
    if (s_ready)
      $fatal(1, "incomplete S8BF accepted a new-identity beat");
    @(posedge clk);
    #1;
    if (!metadata_error_sticky || accepted_samples !== 15 ||
        completed_blocks !== 6 || stream_sequence !== 6 ||
        dut.buffer_full != 0 || dut.write_sample_count !== 1)
      $fatal(1, "incomplete S8BF did not fail closed");

    $display("tb_neptune_rx_dma_endpoint PASS");
    $finish;
  end
endmodule
