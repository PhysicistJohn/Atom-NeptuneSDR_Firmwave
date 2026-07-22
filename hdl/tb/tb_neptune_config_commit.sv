`timescale 1ns/1ps
module tb_neptune_config_commit;
  logic clk = 0;
  logic rst_n = 0;
  logic sample_tick = 0;
  logic [63:0] sample_timestamp = 100;
  logic [15:0] shadow_config = 0;
  logic [63:0] shadow_changed_fields = 0;
  logic [31:0] expected_revision = 0;
  logic [63:0] requested_activation_timestamp = 0;
  logic commit_request = 0;
  logic status_clear = 0;
  logic commit_ready;
  logic commit_pending;
  logic commit_accepted;
  logic commit_rejected;
  logic [3:0] commit_reject_reason;
  logic [31:0] commit_status;
  logic [15:0] active_config;
  logic [31:0] active_revision;
  logic [15:0] sample_config;
  logic [31:0] sample_revision;
  logic commit_event;
  logic [63:0] activation_timestamp;
  logic state_change_valid;
  logic state_change_ready = 0;
  logic [31:0] state_change_previous_revision;
  logic [31:0] state_change_new_revision;
  logic [63:0] state_change_activation_timestamp;
  logic [63:0] state_change_changed_fields;

  always #5 clk = ~clk;
  neptune_config_commit #(.CONFIG_BITS(16)) dut (.*);

  task request_commit(
    input logic [15:0] value,
    input logic [63:0] changed_fields,
    input logic [31:0] expected,
    input logic [63:0] target
  );
    begin
      @(negedge clk);
      shadow_config = value;
      shadow_changed_fields = changed_fields;
      expected_revision = expected;
      requested_activation_timestamp = target;
      commit_request = 1;
      @(posedge clk); #1;
      @(negedge clk); commit_request = 0;
    end
  endtask

  task drive_sample(input logic [63:0] timestamp);
    begin
      @(negedge clk); sample_timestamp = timestamp; sample_tick = 1;
      @(posedge clk); #1;
      @(negedge clk); sample_tick = 0;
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

    // A future request is captured atomically and cannot affect earlier ticks.
    request_commit(16'ha55a, 64'h55, 0, 105);
    if (!commit_accepted || !commit_pending || !commit_status[0])
      $fatal(1, "future commit was not accepted");
    drive_sample(101);
    drive_sample(104);
    if (active_config != 0 || active_revision != 0 || commit_event)
      $fatal(1, "future config activated early");

    // Metadata backpressure must not move the requested activation boundary.
    @(negedge clk); sample_timestamp = 105; sample_tick = 1; #1;
    if (sample_config != 16'ha55a || sample_revision != 1 ||
        active_config != 0 || active_revision != 0)
      $fatal(1, "activation-boundary sample still sees the old config/revision");
    @(posedge clk); #1;
    @(negedge clk); sample_tick = 0;
    if (active_config != 16'ha55a || active_revision != 1 || !commit_event ||
        activation_timestamp != 105 || !state_change_valid)
      $fatal(1, "config did not activate on the exact requested sample");
    if (state_change_previous_revision != 0 || state_change_new_revision != 1 ||
        state_change_activation_timestamp != 105 || state_change_changed_fields != 64'h55)
      $fatal(1, "state-change payload does not describe the activation");
    drive_sample(106);
    if (!state_change_valid || state_change_activation_timestamp != 105 ||
        !commit_status[4] || commit_event)
      $fatal(1, "backpressured state-change contact was not held stable");

    // A new request cannot overwrite an unconsumed event and fails observably.
    request_commit(16'hbeef, 64'haa, 1, 110);
    if (!commit_rejected || commit_reject_reason != 1 || !commit_status[6] ||
        active_revision != 1)
      $fatal(1, "busy commit was not rejected observably");
    acknowledge_event();
    if (state_change_valid || !commit_ready)
      $fatal(1, "event acknowledgement did not release the commit slot");
    clear_status();
    if (commit_status[7:1] != 0)
      $fatal(1, "sticky status clear failed");

    // UINT64_MAX explicitly retains legacy next-sample activation.
    request_commit(16'hbeef, 64'haa, 1, 64'hffff_ffff_ffff_ffff);
    if (!commit_pending || !commit_status[8])
      $fatal(1, "immediate compatibility mode was not recorded");
    @(negedge clk); sample_timestamp = 107; sample_tick = 1; #1;
    if (sample_config != 16'hbeef || sample_revision != 2)
      $fatal(1, "immediate-boundary sample still sees the old config/revision");
    @(posedge clk); #1;
    @(negedge clk); sample_tick = 0;
    if (active_config != 16'hbeef || active_revision != 2 ||
        activation_timestamp != 107)
      $fatal(1, "next-sample compatibility activation failed");
    acknowledge_event();
    clear_status();

    // Current/past timestamps are rejected at submission.
    request_commit(16'h1111, 64'h1, 2, 107);
    if (!commit_rejected || commit_reject_reason != 3 || !commit_status[5] ||
        commit_pending || active_revision != 2)
      $fatal(1, "late commit request was not rejected");
    clear_status();

    // Skipping an exact target is a terminal late failure, never a late apply.
    request_commit(16'h2222, 64'h2, 2, 110);
    if (!commit_pending) $fatal(1, "miss test request was not queued");
    drive_sample(111);
    if (!commit_rejected || commit_reject_reason != 3 || !commit_status[5] ||
        commit_pending || active_config != 16'hbeef || active_revision != 2)
      $fatal(1, "missed target did not fail closed");
    clear_status();

    request_commit(16'h3333, 64'h4, 1, 120);
    if (!commit_rejected || commit_reject_reason != 2 || !commit_status[2])
      $fatal(1, "revision conflict was not observable");
    clear_status();

    // Reset cancels an outstanding schedule and returns to safe revision zero.
    request_commit(16'h4444, 64'h8, 2, 120);
    if (!commit_pending) $fatal(1, "reset test request was not queued");
    @(negedge clk); rst_n = 0;
    @(posedge clk); #1;
    if (commit_pending || state_change_valid || active_config != 0 ||
        active_revision != 0 || sample_config != 0 || sample_revision != 0 ||
        activation_timestamp != 0 || commit_status != 0)
      $fatal(1, "reset did not cancel and clear commit state");

    $display("tb_neptune_config_commit PASS");
    $finish;
  end
endmodule
