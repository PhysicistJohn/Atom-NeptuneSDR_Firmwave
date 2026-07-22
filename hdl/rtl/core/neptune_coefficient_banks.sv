// SPDX-License-Identifier: MIT
// Dual-bank coefficient store with exact, sample-timestamped bank activation.
// Uploads can never modify the active bank or a bank locked by a pending swap.
module neptune_coefficient_banks #(
  parameter int COEFFICIENT_COUNT = 128,
  parameter int ADDRESS_BITS = $clog2(COEFFICIENT_COUNT),
  parameter int COEFFICIENT_BITS = 18
) (
  input  logic                               clk,
  input  logic                               rst_n,
  input  logic                               write_enable,
  input  logic [ADDRESS_BITS-1:0]            write_address,
  input  logic signed [COEFFICIENT_BITS-1:0] write_i,
  input  logic signed [COEFFICIENT_BITS-1:0] write_q,
  output logic                               write_error,
  input  logic                               commit_request,
  input  logic [31:0]                        expected_revision,
  input  logic [63:0]                        requested_activation_timestamp,
  input  logic                               status_clear,
  output logic                               commit_ready,
  output logic                               commit_pending,
  output logic                               commit_accepted,
  output logic                               commit_rejected,
  output logic [3:0]                         commit_reject_reason,
  output logic [31:0]                        commit_status,
  input  logic                               block_boundary,
  input  logic [63:0]                        sample_timestamp,
  input  logic [ADDRESS_BITS-1:0]            read_address,
  output logic signed [COEFFICIENT_BITS-1:0] read_i,
  output logic signed [COEFFICIENT_BITS-1:0] read_q,
  output logic                               active_bank,
  output logic [31:0]                        active_revision,
  output logic                               boundary_bank,
  output logic [31:0]                        boundary_revision,
  output logic                               activation_event,
  output logic [63:0]                        activation_timestamp,
  output logic                               state_change_valid,
  input  logic                               state_change_ready,
  output logic [31:0]                        state_change_previous_revision,
  output logic [31:0]                        state_change_new_revision,
  output logic [63:0]                        state_change_activation_timestamp
);
  localparam logic [63:0] IMMEDIATE_TIMESTAMP = 64'hffff_ffff_ffff_ffff;

  localparam logic [3:0] REJECT_NONE              = 4'd0;
  localparam logic [3:0] REJECT_BUSY              = 4'd1;
  localparam logic [3:0] REJECT_REVISION_CONFLICT = 4'd2;
  localparam logic [3:0] REJECT_LATE              = 4'd3;
  localparam logic [3:0] REJECT_REVISION_OVERFLOW = 4'd4;

  logic signed [COEFFICIENT_BITS-1:0] bank0_i [0:COEFFICIENT_COUNT-1];
  logic signed [COEFFICIENT_BITS-1:0] bank0_q [0:COEFFICIENT_COUNT-1];
  logic signed [COEFFICIENT_BITS-1:0] bank1_i [0:COEFFICIENT_COUNT-1];
  logic signed [COEFFICIENT_BITS-1:0] bank1_q [0:COEFFICIENT_COUNT-1];
  logic [63:0] pending_activation_timestamp;
  logic        pending_immediate;
  logic        success_sticky;
  logic        error_sticky;
  logic        revision_conflict_sticky;
  logic        late_sticky;
  logic        busy_sticky;
  logic        revision_overflow_sticky;
  logic        write_error_sticky;
  logic        activation_due;

  assign commit_ready = !commit_pending && !state_change_valid;
  assign activation_due = block_boundary && commit_pending &&
                          (pending_immediate ||
                           sample_timestamp == pending_activation_timestamp);
  assign boundary_bank = activation_due ? !active_bank : active_bank;
  assign boundary_revision = activation_due ? active_revision + 32'd1 : active_revision;
  assign read_i = boundary_bank ? bank1_i[read_address] : bank0_i[read_address];
  assign read_q = boundary_bank ? bank1_q[read_address] : bank0_q[read_address];

  always_comb begin
    commit_status = 32'd0;
    commit_status[0]  = commit_pending;
    commit_status[1]  = success_sticky;
    commit_status[2]  = revision_conflict_sticky;
    commit_status[3]  = error_sticky;
    commit_status[4]  = state_change_valid;
    commit_status[5]  = late_sticky;
    commit_status[6]  = busy_sticky;
    commit_status[7]  = revision_overflow_sticky;
    commit_status[8]  = commit_pending && pending_immediate;
    commit_status[9]  = write_error_sticky;
    commit_status[10] = active_bank;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      active_bank                      <= 1'b0;
      active_revision                  <= 32'd0;
      activation_event                 <= 1'b0;
      activation_timestamp             <= 64'd0;
      commit_pending                    <= 1'b0;
      pending_activation_timestamp      <= 64'd0;
      pending_immediate                 <= 1'b0;
      commit_accepted                   <= 1'b0;
      commit_rejected                   <= 1'b0;
      commit_reject_reason              <= REJECT_NONE;
      state_change_valid                <= 1'b0;
      state_change_previous_revision    <= 32'd0;
      state_change_new_revision         <= 32'd0;
      state_change_activation_timestamp <= 64'd0;
      write_error                       <= 1'b0;
      success_sticky                    <= 1'b0;
      error_sticky                      <= 1'b0;
      revision_conflict_sticky          <= 1'b0;
      late_sticky                       <= 1'b0;
      busy_sticky                       <= 1'b0;
      revision_overflow_sticky          <= 1'b0;
      write_error_sticky                <= 1'b0;
    end else begin
      activation_event <= 1'b0;
      commit_accepted  <= 1'b0;
      commit_rejected  <= 1'b0;
      write_error      <= 1'b0;

      if (status_clear) begin
        success_sticky           <= 1'b0;
        error_sticky             <= 1'b0;
        revision_conflict_sticky <= 1'b0;
        late_sticky              <= 1'b0;
        busy_sticky              <= 1'b0;
        revision_overflow_sticky <= 1'b0;
        write_error_sticky       <= 1'b0;
        commit_reject_reason     <= REJECT_NONE;
      end

      if (state_change_valid && state_change_ready)
        state_change_valid <= 1'b0;

      if (write_enable) begin
        if (commit_pending || write_address >= COEFFICIENT_COUNT) begin
          // Once accepted, a swap owns an immutable inactive-bank snapshot.
          write_error        <= 1'b1;
          write_error_sticky <= 1'b1;
          error_sticky       <= 1'b1;
        end else if (active_bank) begin
          bank0_i[write_address] <= write_i;
          bank0_q[write_address] <= write_q;
        end else begin
          bank1_i[write_address] <= write_i;
          bank1_q[write_address] <= write_q;
        end
      end

      if (commit_request) begin
        if (!commit_ready) begin
          commit_rejected          <= 1'b1;
          commit_reject_reason     <= REJECT_BUSY;
          error_sticky             <= 1'b1;
          busy_sticky              <= 1'b1;
        end else if (expected_revision != active_revision) begin
          commit_rejected          <= 1'b1;
          commit_reject_reason     <= REJECT_REVISION_CONFLICT;
          error_sticky             <= 1'b1;
          revision_conflict_sticky <= 1'b1;
        end else if (active_revision == 32'hffff_ffff) begin
          commit_rejected          <= 1'b1;
          commit_reject_reason     <= REJECT_REVISION_OVERFLOW;
          error_sticky             <= 1'b1;
          revision_overflow_sticky <= 1'b1;
        end else if (requested_activation_timestamp != IMMEDIATE_TIMESTAMP &&
                     requested_activation_timestamp <= sample_timestamp) begin
          commit_rejected      <= 1'b1;
          commit_reject_reason <= REJECT_LATE;
          error_sticky         <= 1'b1;
          late_sticky          <= 1'b1;
        end else begin
          commit_pending               <= 1'b1;
          pending_activation_timestamp <= requested_activation_timestamp;
          pending_immediate            <= requested_activation_timestamp == IMMEDIATE_TIMESTAMP;
          commit_accepted              <= 1'b1;
        end
      end

      if (block_boundary && commit_pending) begin
        if (activation_due) begin
          active_bank                      <= !active_bank;
          active_revision                  <= active_revision + 32'd1;
          activation_timestamp             <= sample_timestamp;
          activation_event                 <= 1'b1;
          commit_pending                    <= 1'b0;
          pending_immediate                 <= 1'b0;
          success_sticky                    <= 1'b1;
          state_change_valid                <= 1'b1;
          state_change_previous_revision    <= active_revision;
          state_change_new_revision         <= active_revision + 32'd1;
          state_change_activation_timestamp <= sample_timestamp;
        end else if (sample_timestamp > pending_activation_timestamp) begin
          commit_pending        <= 1'b0;
          pending_immediate     <= 1'b0;
          commit_rejected       <= 1'b1;
          commit_reject_reason  <= REJECT_LATE;
          error_sticky          <= 1'b1;
          late_sticky           <= 1'b1;
        end
      end
    end
  end
endmodule
