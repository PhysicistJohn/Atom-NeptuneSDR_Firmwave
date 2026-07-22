`timescale 1ns/1ps
module tb_neptune_s8bf_strategies;
  logic busy;
  logic clk = 0;
  logic rst_n = 0;
  logic s_valid = 0;
  logic s_ready;
  logic signed [15:0] s_i = 0;
  logic signed [15:0] s_q = 0;
  logic s_block_end = 0;
  logic s_flush_partial = 0;
  logic [1:0] s_normalization_strategy = 1;
  logic [2:0] s_headroom_bits = 1;
  logic [15:0] s_attack_blocks = 0;
  logic [15:0] s_release_blocks = 0;
  logic [63:0] s_source_timestamp = 0;
  logic [31:0] s_source_fraction_q32 = 0;
  logic [10:0] s_source_phase_numerator = 0;
  logic s_discontinuity = 0;
  logic [31:0] s_config_revision = 1;
  logic [31:0] s_calibration_revision = 1;
  logic [31:0] s_device_state_revision = 1;
  logic [31:0] s_state_flags = 0;
  logic m_valid;
  logic m_ready = 0;
  logic signed [7:0] m_i;
  logic signed [7:0] m_q;
  logic m_block_start;
  logic m_block_end;
  logic signed [5:0] m_applied_power;
  logic signed [5:0] m_reconstruction_exponent;
  logic [31:0] m_scale_numerator;
  logic [31:0] m_scale_denominator;
  logic [1:0] m_normalization_strategy;
  logic [2:0] m_headroom_bits;
  logic [31:0] m_block_sample_count;
  logic [15:0] m_block_peak;
  logic [31:0] m_block_peak_q16_16;
  logic [63:0] m_block_sum_squares;
  logic [31:0] m_block_rms_q16_16;
  logic [31:0] m_block_clipping_count;
  logic [63:0] m_source_timestamp;
  logic [31:0] m_source_fraction_q32;
  logic [10:0] m_source_phase_numerator;
  logic m_discontinuity;
  logic [31:0] m_config_revision;
  logic [31:0] m_calibration_revision;
  logic [31:0] m_device_state_revision;
  logic [31:0] m_state_flags;

  integer expected_i [0:3];
  integer expected_q [0:3];
  integer sample_serial = 0;

  always #5 clk = ~clk;
  neptune_s8bf_buffer #(.BLOCK_SAMPLES(4)) dut (.*);

  initial begin
    #500000;
    $fatal(1, "tb_neptune_s8bf_strategies timeout");
  end

  task set_policy(
    input integer strategy,
    input integer headroom,
    input integer attack,
    input integer release_count,
    input integer revision
  );
    begin
      s_normalization_strategy = strategy;
      s_headroom_bits = headroom;
      s_attack_blocks = attack;
      s_release_blocks = release_count;
      s_config_revision = revision;
    end
  endtask

  task push(
    input integer value_i,
    input integer value_q,
    input logic final_sample
  );
    integer accepted;
    begin
      @(negedge clk);
      s_i = value_i;
      s_q = value_q;
      s_block_end = final_sample;
      s_source_timestamp = 64'd1000 + sample_serial;
      s_source_fraction_q32 = 32'h01000000 + sample_serial;
      s_source_phase_numerator = sample_serial;
      s_valid = 1;
      accepted = 0;
      while (!accepted) begin
        @(posedge clk);
        if (s_ready)
          accepted = 1;
        #1;
      end
      sample_serial = sample_serial + 1;
      @(negedge clk);
      s_valid = 0;
      s_block_end = 0;
    end
  endtask

  task check_metadata(
    input integer count,
    input integer power,
    input logic [31:0] rms_q16_16,
    input logic [31:0] peak_q16_16,
    input logic [63:0] sum_squares,
    input integer clipping_count,
    input integer strategy,
    input integer headroom,
    input logic [31:0] numerator,
    input logic [31:0] denominator,
    input integer revision
  );
    begin
      if (!m_valid ||
          $signed(m_applied_power) !== power ||
          $signed(m_reconstruction_exponent) !== -power ||
          m_scale_numerator !== numerator ||
          m_scale_denominator !== denominator ||
          m_normalization_strategy !== strategy ||
          m_headroom_bits !== headroom ||
          m_block_sample_count !== count ||
          m_block_peak_q16_16 !== peak_q16_16 ||
          m_block_peak !== peak_q16_16[31:16] ||
          m_block_sum_squares !== sum_squares ||
          m_block_rms_q16_16 !== rms_q16_16 ||
          m_block_clipping_count !== clipping_count ||
          m_config_revision !== revision ||
          m_calibration_revision !== 1)
        $fatal(1, "S8BF strategy metadata mismatch");
    end
  endtask

  task receive_block(
    input integer count,
    input integer power,
    input logic [31:0] rms_q16_16,
    input logic [31:0] peak_q16_16,
    input logic [63:0] sum_squares,
    input integer clipping_count,
    input integer strategy,
    input integer headroom,
    input logic [31:0] numerator,
    input logic [31:0] denominator,
    input integer revision,
    input integer stall_cycles
  );
    integer index;
    begin
      wait (m_valid);
      for (index = 0; index < stall_cycles; index = index + 1) begin
        @(negedge clk);
        check_metadata(count, power, rms_q16_16, peak_q16_16,
                       sum_squares, clipping_count, strategy, headroom,
                       numerator, denominator, revision);
        if (!m_block_start || m_block_end !== (count == 1) ||
            $signed(m_i) !== expected_i[0] ||
            $signed(m_q) !== expected_q[0])
          $fatal(1, "S8BF first beat changed under backpressure");
      end
      for (index = 0; index < count; index = index + 1) begin
        @(negedge clk);
        check_metadata(count, power, rms_q16_16, peak_q16_16,
                       sum_squares, clipping_count, strategy, headroom,
                       numerator, denominator, revision);
        if ($signed(m_i) !== expected_i[index] ||
            $signed(m_q) !== expected_q[index] ||
            m_block_start !== (index == 0) ||
            m_block_end !== (index == count - 1))
          $fatal(1, "S8BF payload/boundary mismatch at %0d", index);
        m_ready = 1;
        @(posedge clk); #1;
        m_ready = 0;
      end
    end
  endtask

  initial begin
    repeat (2) @(posedge clk);
    @(negedge clk);
    rst_n = 1;

    // Zero is never spuriously amplified, and exact zero statistics survive
    // multiple stalled output cycles.
    set_policy(1, 1, 0, 0, 1);
    expected_i[0] = 0; expected_q[0] = 0;
    push(0, 0, 1);
    receive_block(1, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 3);

    // Full signed range proves 64-bit sum-of-squares, Q16.16 RMS, nearest-even
    // right shift, and asymmetric [-128,127] saturation limits.
    set_policy(1, 0, 0, 0, 2);
    expected_i[0] = -64; expected_q[0] = 64;
    push(-32768, 32767, 1);
    receive_block(1, -9, 32'd3036954159, 32'h80000000,
                  64'd2147418113, 0, 1, 0, 1, 512, 2, 0);

    // sqrt(1^2 + 1^2) is deliberately non-square. The exact floor of its
    // Q16.16 representation is 92681.
    set_policy(2, 0, 0, 0, 3);
    expected_i[0] = 64; expected_q[0] = 64;
    push(1, 1, 1);
    receive_block(1, 6, 32'd92681, 32'h00010000,
                  64'd2, 0, 2, 0, 64, 1, 3, 0);

    // RMS scaling intentionally permits a sparse peak to clip. The count is
    // scalar components, not complex samples, and is final on the first beat.
    set_policy(2, 0, 0, 0, 4);
    expected_i[0] = 127; expected_q[0] = 0;
    expected_i[1] = 0; expected_q[1] = 0;
    expected_i[2] = 0; expected_q[2] = 0;
    expected_i[3] = 0; expected_q[3] = 0;
    push(2000, 0, 0);
    push(0, 0, 0);
    push(0, 0, 0);
    push(0, 0, 1);
    receive_block(4, -3, 32'd65536000, 32'd131072000,
                  64'd4000000, 1, 2, 0, 1, 8, 4, 2);

    // A new configuration starts smoothing from its measured candidate.
    // Nonzero attack/release values mean one exponent-bit move after that
    // many consecutive blocks requesting the same direction.
    set_policy(1, 1, 2, 2, 10);
    expected_i[0] = 32; expected_q[0] = 0;
    push(1, 0, 1);
    receive_block(1, 5, 32'd65536, 32'h00010000,
                  64'd1, 0, 1, 1, 32, 1, 10, 0);

    expected_i[0] = 127; expected_q[0] = 127;
    push(1000, 1000, 1);
    receive_block(1, 5, 32'd92681900, 32'd65536000,
                  64'd2000000, 2, 1, 1, 32, 1, 10, 0);

    expected_i[0] = 127; expected_q[0] = 0;
    push(1000, 0, 1);
    receive_block(1, 4, 32'd65536000, 32'd65536000,
                  64'd1000000, 1, 1, 1, 16, 1, 10, 0);

    expected_i[0] = 16;
    push(1, 0, 1);
    receive_block(1, 4, 32'd65536, 32'h00010000,
                  64'd1, 0, 1, 1, 16, 1, 10, 0);

    expected_i[0] = 32;
    push(1, 0, 1);
    receive_block(1, 5, 32'd65536, 32'h00010000,
                  64'd1, 0, 1, 1, 32, 1, 10, 0);

    @(posedge clk); #1;
    $display("tb_neptune_s8bf_strategies PASS");
    $finish;
  end
endmodule
