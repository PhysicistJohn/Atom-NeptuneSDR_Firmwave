`timescale 1ns/1ps
module tb_neptune_rx_dma_product_path;
  logic clk = 0;
  logic rst_n = 0;
  logic stream_enable = 0;
  logic stream_restart = 0;
  logic [31:0] stream_id = 32'h4455_6677;
  logic [31:0] selected_sample_format = 3;
  logic [31:0] samples_per_slot = 4;
  logic source_overflow_event = 0;
  logic clear_diagnostics = 0;
  logic fixed_valid = 0;
  logic fixed_ready;
  logic [31:0] fixed_s16 = 0;
  logic [23:0] fixed_s12p = 0;
  logic [15:0] fixed_s8 = 0;
  logic [1:0] fixed_s8_clipping = 0;
  logic [1:0] fixed_s12p_clipping = 0;
  logic [63:0] fixed_timestamp = 0;
  logic [10:0] fixed_phase_numerator = 0;
  logic [31:0] fixed_config_revision = 7;
  logic [31:0] fixed_calibration_revision = 9;
  logic [31:0] fixed_device_state_revision = 11;
  logic [31:0] fixed_state_flags = 0;
  logic fixed_discontinuity = 0;
  logic s8bf_valid = 0;
  logic s8bf_ready;
  logic signed [7:0] s8bf_i = 0;
  logic signed [7:0] s8bf_q = 0;
  logic s8bf_block_start = 0;
  logic s8bf_block_end = 0;
  logic signed [5:0] s8bf_reconstruction_exponent = -2;
  logic [31:0] s8bf_block_sample_count = 2;
  logic [31:0] s8bf_block_rms_q16_16 = 32'h0012_3456;
  logic [31:0] s8bf_block_peak_q16_16 = 32'h0060_0000;
  logic [31:0] s8bf_block_clipping_count = 1;
  logic [63:0] s8bf_timestamp = 102;
  logic [10:0] s8bf_phase_numerator = 17;
  logic [31:0] s8bf_config_revision = 8;
  logic [31:0] s8bf_calibration_revision = 9;
  logic [31:0] s8bf_device_state_revision = 12;
  logic [31:0] s8bf_state_flags = 32'h400;
  logic s8bf_discontinuity = 0;
  logic m_axis_tvalid;
  logic m_axis_tready = 1;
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
  logic adapter_invalid_format_sticky;
  logic adapter_source_conflict_sticky;
  logic busy;
  logic [31:0] words [0:2][0:33];
  integer frame_index = 0;
  integer word_index = 0;
  integer stage = 0;

  always #5 clk = ~clk;

  neptune_rx_dma_product_path #(
    .MAX_SAMPLES_PER_SLOT(4), .MAX_PAYLOAD_BYTES(16)
  ) dut (.*);

  always @(posedge clk) begin
    if (m_axis_tvalid && m_axis_tready) begin
      if (frame_index >= 3 || word_index >= 34)
        $fatal(1, "unexpected composed DMA geometry");
      if (m_axis_tkeep !== 4'hf)
        $fatal(1, "composed DMA emitted partial TKEEP");
      words[frame_index][word_index] = m_axis_tdata;
      if (m_axis_tlast !== (word_index == 33))
        $fatal(1, "composed DMA frame boundary mismatch");
      if (m_axis_tlast) begin
        frame_index = frame_index + 1;
        word_index = 0;
      end else begin
        word_index = word_index + 1;
      end
    end
  end

  task automatic set_fixed(
    input logic [15:0] value,
    input logic [63:0] timestamp,
    input logic [10:0] phase,
    input logic [31:0] revision
  );
    begin
      fixed_s8 = value;
      fixed_timestamp = timestamp;
      fixed_phase_numerator = phase;
      fixed_config_revision = revision;
    end
  endtask

  task automatic send_fixed(
    input logic [15:0] value,
    input logic [63:0] timestamp,
    input logic [10:0] phase,
    input logic [31:0] revision
  );
    begin
      @(negedge clk);
      set_fixed(value, timestamp, phase, revision);
      fixed_valid = 1;
      while (!fixed_ready)
        @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      fixed_valid = 0;
    end
  endtask

  task automatic send_s8bf(
    input logic signed [7:0] value_i,
    input logic signed [7:0] value_q,
    input logic [63:0] timestamp,
    input logic [10:0] phase,
    input logic first,
    input logic last
  );
    begin
      @(negedge clk);
      s8bf_i = value_i;
      s8bf_q = value_q;
      s8bf_timestamp = timestamp;
      s8bf_phase_numerator = phase;
      s8bf_block_start = first;
      s8bf_block_end = last;
      s8bf_valid = 1;
      while (!s8bf_ready)
        @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      s8bf_valid = 0;
      s8bf_block_start = 0;
      s8bf_block_end = 0;
    end
  endtask

  task automatic check_common(
    input integer frame,
    input logic [31:0] flags,
    input logic [31:0] payload_bytes,
    input logic [31:0] format,
    input logic [31:0] count,
    input logic [63:0] sequence_value,
    input logic [63:0] timestamp,
    input logic [31:0] revision,
    input logic signed [31:0] exponent,
    input logic [31:0] rms,
    input logic [31:0] peak,
    input logic [31:0] clips,
    input logic [10:0] phase,
    input logic [63:0] output_index,
    input logic [31:0] payload0,
    input logic [31:0] payload1
  );
    begin
      if (words[frame][0] !== 32'h4c42_534e ||
          words[frame][1] !== 128 || words[frame][2] !== flags ||
          words[frame][3] !== payload_bytes ||
          words[frame][4] !== 32'h4455_6677 || words[frame][5] !== 1 ||
          words[frame][6] !== format || words[frame][7] !== count ||
          words[frame][8] !== sequence_value[31:0] ||
          words[frame][9] !== sequence_value[63:32] ||
          words[frame][10] !== timestamp[31:0] ||
          words[frame][11] !== timestamp[63:32] ||
          words[frame][12] !== revision || words[frame][13] !== 9 ||
          words[frame][14] !== (format == 4 ? 32'd12 : 32'd11) ||
          words[frame][15] !== 0 ||
          $signed(words[frame][16]) !== exponent ||
          words[frame][17] !== rms || words[frame][18] !== peak ||
          words[frame][19] !== clips || words[frame][20] !== 3 ||
          words[frame][21] !== phase ||
          words[frame][22] !== output_index[31:0] ||
          words[frame][23] !== output_index[63:32] ||
          words[frame][32] !== payload0 || words[frame][33] !== payload1)
        $fatal(1, "composed DMA frame %0d mismatch", frame);
    end
  endtask

  initial begin
    #1000000;
    $fatal(1, "timeout stage=%0d accepted=%0d frames=%0d metadata=%0b fixed_valid=%0b fixed_ready=%0b selected=%0d adapter_valid=%0b adapter_ready=%0b fixed_lock=%0b write_count=%0d full=%0b",
           stage, accepted_samples, frame_index, metadata_error_sticky,
           fixed_valid, fixed_ready, selected_sample_format,
           dut.adapter_valid, dut.adapter_ready,
           dut.adapter.fixed_format_locked,
           dut.endpoint.write_sample_count, dut.endpoint.buffer_full);
  end

  initial begin
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1;

    // Occupy the adapter output while streaming is disabled, then present a
    // second fixed beat. After it has snapshotted S8, flip the live selection
    // to S8BF and start the endpoint. Both fixed beats must drain as S8.
    send_fixed(16'hfe01, 100, 17, 7);
    @(negedge clk);
    set_fixed(16'hfc03, 101, 178, 7);
    fixed_valid = 1;
    @(posedge clk);
    @(negedge clk);
    if (fixed_ready || !dut.adapter.fixed_format_locked)
      $fatal(1, "composed fixed beat was not retained while blocked");
    selected_sample_format = 4;
    stream_enable = 1;
    #1;
    if (!fixed_ready)
      $fatal(1, "composed fixed beat did not drain under S8BF selection");
    @(posedge clk);
    @(negedge clk);
    fixed_valid = 0;
    while (accepted_samples < 2)
      @(negedge clk);
    stage = 1;

    // The delayed two-sample S8BF block meets a partial four-sample fixed slot.
    // Endpoint composition must close the old logical block, hold the S8BF
    // boundary beat, then accept an exact two-sample block at max capacity 4.
    send_s8bf(5, -6, 102, 339, 1, 0);
    stage = 2;
    send_s8bf(7, -8, 103, 500, 0, 1);
    stage = 3;
    while (accepted_samples < 4)
      @(negedge clk);
    stage = 4;

    // Reciprocal S8BF-to-fixed transition: a full fixed block follows without
    // relabeling either source or losing the final delayed S8BF beat.
    selected_sample_format = 3;
    send_fixed(16'hf609, 104, 661, 9);
    send_fixed(16'hf40b, 105, 822, 9);
    send_fixed(16'hf20d, 106, 983, 9);
    send_fixed(16'hf00f, 107, 1144, 9);
    stage = 5;

    wait (frame_index == 3);
    @(posedge clk);
    #1;
    check_common(0, 1, 4, 3, 2, 0, 100, 7, 0, 0, 0, 0, 17, 0,
                 32'hfc03_fe01, 0);
    check_common(1, 32'h501, 4, 4, 2, 1, 102, 8, -2,
                 32'h0012_3456, 32'h0060_0000, 1, 339, 2,
                 32'hf807_fa05, 0);
    check_common(2, 1, 8, 3, 4, 2, 104, 9, 0, 0, 0, 0, 661, 4,
                 32'hf40b_f609, 32'hf00f_f20d);
    if (accepted_samples !== 8 || completed_blocks !== 3 ||
        stream_sequence !== 3 || discontinuity_revision !== 0 ||
        metadata_error_sticky || overflow_sticky || revision_exhausted ||
        adapter_invalid_format_sticky || adapter_source_conflict_sticky || busy)
      $fatal(1, "composed DMA status mismatch");
    $display("tb_neptune_rx_dma_product_path PASS");
    $finish;
  end
endmodule
