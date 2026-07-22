`timescale 1ns/1ps
module tb_neptune_resampler_timebase;
  logic clk = 0;
  logic rst_n = 0;
  logic flush = 0;
  logic beat_valid = 0;
  logic beat_ready = 0;
  logic [63:0] candidate_timestamp = 0;
  logic beat_discontinuity = 0;
  logic [63:0] source_timestamp;
  logic [10:0] phase_numerator;
  logic [31:0] source_fraction_q32;
  logic continuity_valid;

  integer accepted = 0;
  integer expected_timestamp = 0;
  integer expected_phase = 0;
  integer total;
  logic [63:0] held_timestamp;
  logic [10:0] held_phase;
  logic [31:0] held_fraction;

  always #5 clk = ~clk;

  neptune_resampler_timebase dut (.*);

  task automatic accept_beat(
    input logic [63:0] anchor,
    input logic discontinuity,
    input integer stalls
  );
    integer stall;
    begin
      @(negedge clk);
      candidate_timestamp = anchor;
      beat_discontinuity = discontinuity;
      beat_valid = 1;
      beat_ready = 0;
      #1;
      held_timestamp = source_timestamp;
      held_phase = phase_numerator;
      held_fraction = source_fraction_q32;
      for (stall = 0; stall < stalls; stall = stall + 1) begin
        @(negedge clk);
        if (source_timestamp !== held_timestamp ||
            phase_numerator !== held_phase ||
            source_fraction_q32 !== held_fraction)
          $fatal(1, "timebase metadata changed while stalled");
      end
      beat_ready = 1;
      @(posedge clk);
      @(negedge clk);
      beat_valid = 0;
      beat_ready = 0;
      beat_discontinuity = 0;
    end
  endtask

  initial begin
    #1000000;
    $fatal(1, "tb_neptune_resampler_timebase timeout");
  end

  initial begin
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1;

    expected_timestamp = 1000;
    expected_phase = 0;
    for (accepted = 0; accepted < 1375; accepted = accepted + 1) begin
      @(negedge clk);
      candidate_timestamp = 64'd1000 + accepted;
      beat_discontinuity = accepted == 0;
      beat_valid = 1;
      beat_ready = (accepted % 17) != 3;
      if (!beat_ready) begin
        held_timestamp = source_timestamp;
        held_phase = phase_numerator;
        held_fraction = source_fraction_q32;
        @(negedge clk);
        if (source_timestamp !== held_timestamp ||
            phase_numerator !== held_phase ||
            source_fraction_q32 !== held_fraction)
          $fatal(1, "timebase changed during periodic stall");
        beat_ready = 1;
      end
      #1;
      if (source_timestamp !== expected_timestamp ||
          phase_numerator !== expected_phase ||
          source_fraction_q32 !==
            ((expected_phase * 64'h0000_0001_0000_0000) / 1375))
        $fatal(1, "exact timebase mismatch at output %0d", accepted);
      @(posedge clk);
      total = expected_phase + 1536;
      expected_timestamp = expected_timestamp + total / 1375;
      expected_phase = total % 1375;
    end
    @(negedge clk);
    beat_valid = 0;
    beat_ready = 0;
    beat_discontinuity = 0;
    if (expected_timestamp != 2536 || expected_phase != 0)
      $fatal(1, "full exact phase cycle did not close");

    accept_beat(64'd9000, 1'b1, 5);
    @(negedge clk);
    if (source_timestamp !== 64'd9001 || phase_numerator !== 11'd161)
      $fatal(1, "discontinuity did not establish a new epoch");

    flush = 1;
    @(posedge clk);
    @(negedge clk);
    flush = 0;
    candidate_timestamp = 64'd12000;
    #1;
    if (continuity_valid || source_timestamp !== 64'd12000 ||
        phase_numerator !== 0)
      $fatal(1, "flush did not clear timebase continuity");

    $display("tb_neptune_resampler_timebase PASS");
    $finish;
  end
endmodule
