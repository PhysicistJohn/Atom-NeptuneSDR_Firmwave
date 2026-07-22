`timescale 1ns/1ps
module tb_neptune_coefficient_banks;
  logic clk = 0;
  logic rst_n = 0;
  logic write_enable = 0;
  logic [1:0] write_address = 0;
  logic signed [17:0] write_i = 0;
  logic signed [17:0] write_q = 0;
  logic write_error;
  logic commit_request = 0;
  logic [31:0] expected_revision = 0;
  logic [63:0] requested_activation_timestamp = 0;
  logic status_clear = 0;
  logic commit_ready;
  logic commit_pending;
  logic commit_accepted;
  logic commit_rejected;
  logic [3:0] commit_reject_reason;
  logic [31:0] commit_status;
  logic block_boundary = 0;
  logic [63:0] sample_timestamp = 100;
  logic [1:0] read_address = 0;
  logic signed [17:0] read_i;
  logic signed [17:0] read_q;
  logic active_bank;
  logic [31:0] active_revision;
  logic boundary_bank;
  logic [31:0] boundary_revision;
  logic activation_event;
  logic [63:0] activation_timestamp;
  logic state_change_valid;
  logic state_change_ready = 0;
  logic [31:0] state_change_previous_revision;
  logic [31:0] state_change_new_revision;
  logic [63:0] state_change_activation_timestamp;

  always #5 clk = ~clk;
  neptune_coefficient_banks #(.COEFFICIENT_COUNT(4)) dut (.*);

  task write_coefficient(
    input logic [1:0] address,
    input logic signed [17:0] i_value,
    input logic signed [17:0] q_value
  );
    begin
      @(negedge clk);
      write_address = address;
      write_i = i_value;
      write_q = q_value;
      write_enable = 1;
      @(posedge clk); #1;
      @(negedge clk); write_enable = 0;
    end
  endtask

  task request_commit(input logic [31:0] expected, input logic [63:0] target);
    begin
      @(negedge clk);
      expected_revision = expected;
      requested_activation_timestamp = target;
      commit_request = 1;
      @(posedge clk); #1;
      @(negedge clk); commit_request = 0;
    end
  endtask

  task drive_boundary(input logic [63:0] timestamp);
    begin
      @(negedge clk); sample_timestamp = timestamp; block_boundary = 1;
      @(posedge clk); #1;
      @(negedge clk); block_boundary = 0;
    end
  endtask

  task acknowledge_event;
    begin
      @(negedge clk); state_change_ready = 1;
      @(posedge clk); #1;
      @(negedge clk); state_change_ready = 0;
    end
  endtask

  task clear_status;
    begin
      @(negedge clk); status_clear = 1;
      @(posedge clk); #1;
      @(negedge clk); status_clear = 0;
    end
  endtask

  initial begin
    repeat (2) @(posedge clk);
    @(negedge clk); rst_n = 1;

    write_coefficient(2, 123, -45);
    if (write_error) $fatal(1, "inactive-bank write failed");
    request_commit(0, 120);
    if (!commit_accepted || !commit_pending || !commit_status[0])
      $fatal(1, "future coefficient swap was not accepted");

    // A pending swap freezes the uploaded inactive bank.
    write_coefficient(2, 999, 999);
    if (!write_error || !commit_status[9])
      $fatal(1, "pending coefficient snapshot was mutable");
    drive_boundary(110);
    drive_boundary(119);
    if (active_bank || active_revision != 0)
      $fatal(1, "coefficient bank activated before its timestamp");

    // Event backpressure cannot delay the exact block boundary.
    @(negedge clk); sample_timestamp = 120; block_boundary = 1; read_address = 2; #1;
    if (!boundary_bank || boundary_revision != 1 || active_bank ||
        active_revision != 0 || $signed(read_i) != 123 || $signed(read_q) != -45)
      $fatal(1, "activation-boundary block still sees the old coefficient bank");
    @(posedge clk); #1;
    @(negedge clk); block_boundary = 0;
    if (!active_bank || active_revision != 1 || !activation_event ||
        activation_timestamp != 120 || $signed(read_i) != 123 || $signed(read_q) != -45)
      $fatal(1, "exact coefficient bank activation failed");
    if (!state_change_valid || state_change_previous_revision != 0 ||
        state_change_new_revision != 1 || state_change_activation_timestamp != 120)
      $fatal(1, "coefficient state-change contact is incorrect");
    drive_boundary(130);
    if (!state_change_valid || state_change_activation_timestamp != 120 ||
        activation_event)
      $fatal(1, "backpressured coefficient event was not held stable");
    acknowledge_event();
    clear_status();

    // Explicit compatibility mode swaps on the next DSP block boundary.
    write_coefficient(1, -77, 88);
    request_commit(1, 64'hffff_ffff_ffff_ffff);
    if (!commit_pending || !commit_status[8])
      $fatal(1, "coefficient immediate mode was not recorded");
    @(negedge clk); sample_timestamp = 140; block_boundary = 1; read_address = 1; #1;
    if (boundary_bank || boundary_revision != 2 || $signed(read_i) != -77 ||
        $signed(read_q) != 88)
      $fatal(1, "immediate-boundary block still sees the old coefficient bank");
    @(posedge clk); #1;
    @(negedge clk); block_boundary = 0;
    if (active_bank || active_revision != 2 || activation_timestamp != 140 ||
        $signed(read_i) != -77 || $signed(read_q) != 88)
      $fatal(1, "next-boundary coefficient activation failed");
    acknowledge_event();
    clear_status();

    request_commit(2, 140);
    if (!commit_rejected || commit_reject_reason != 3 || !commit_status[5] ||
        active_revision != 2)
      $fatal(1, "late coefficient request was not rejected");
    clear_status();

    request_commit(2, 150);
    if (!commit_pending) $fatal(1, "miss test coefficient swap was not queued");
    drive_boundary(151);
    if (!commit_rejected || commit_reject_reason != 3 || !commit_status[5] ||
        commit_pending || active_revision != 2)
      $fatal(1, "missed coefficient target did not fail closed");
    clear_status();

    request_commit(1, 160);
    if (!commit_rejected || commit_reject_reason != 2 || !commit_status[2])
      $fatal(1, "coefficient revision conflict was not observable");
    clear_status();

    // Reset cancels a queued swap and restores the safe bank/revision state.
    request_commit(2, 160);
    if (!commit_pending) $fatal(1, "reset test coefficient swap was not queued");
    @(negedge clk); rst_n = 0;
    @(posedge clk); #1;
    if (commit_pending || state_change_valid || active_bank || active_revision != 0 ||
        activation_timestamp != 0 || commit_status != 0)
      $fatal(1, "coefficient reset did not cancel and clear state");

    $display("tb_neptune_coefficient_banks PASS");
    $finish;
  end
endmodule
