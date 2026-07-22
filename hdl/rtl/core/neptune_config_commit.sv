// SPDX-License-Identifier: MIT
// Atomic digital-configuration activation on an ingress-sample boundary.
//
// A timestamp of all ones explicitly selects compatibility mode: activate on
// the first sample_tick after the request is accepted.  Every other timestamp
// is exact.  A request for the current/past tick, or a pending request whose
// tick is skipped, is rejected rather than silently applied late.
module neptune_config_commit #(
  parameter int CONFIG_BITS = 256
) (
  input  logic                   clk,
  input  logic                   rst_n,
  input  logic                   sample_tick,
  input  logic [63:0]            sample_timestamp,
  input  logic [CONFIG_BITS-1:0] shadow_config,
  input  logic [63:0]            shadow_changed_fields,
  input  logic [31:0]            expected_revision,
  input  logic [63:0]            requested_activation_timestamp,
  input  logic                   commit_request,
  input  logic                   status_clear,
  output logic                   commit_ready,
  output logic                   commit_pending,
  output logic                   commit_accepted,
  output logic                   commit_rejected,
  output logic [3:0]             commit_reject_reason,
  output logic [31:0]            commit_status,
  output logic [CONFIG_BITS-1:0] active_config,
  output logic [31:0]            active_revision,
  output logic [CONFIG_BITS-1:0] sample_config,
  output logic [31:0]            sample_revision,
  output logic                   commit_event,
  output logic [63:0]            activation_timestamp,
  output logic                   state_change_valid,
  input  logic                   state_change_ready,
  output logic [31:0]            state_change_previous_revision,
  output logic [31:0]            state_change_new_revision,
  output logic [63:0]            state_change_activation_timestamp,
  output logic [63:0]            state_change_changed_fields
);
  localparam logic [63:0] IMMEDIATE_TIMESTAMP = 64'hffff_ffff_ffff_ffff;

  localparam logic [3:0] REJECT_NONE              = 4'd0;
  localparam logic [3:0] REJECT_BUSY              = 4'd1;
  localparam logic [3:0] REJECT_REVISION_CONFLICT = 4'd2;
  localparam logic [3:0] REJECT_LATE              = 4'd3;
  localparam logic [3:0] REJECT_REVISION_OVERFLOW = 4'd4;

  logic [CONFIG_BITS-1:0] pending_config;
  logic [63:0]            pending_changed_fields;
  logic [63:0]            pending_activation_timestamp;
  logic                   pending_immediate;
  logic                   success_sticky;
  logic                   error_sticky;
  logic                   revision_conflict_sticky;
  logic                   late_sticky;
  logic                   busy_sticky;
  logic                   revision_overflow_sticky;
  logic                   activation_due;

  // A single held event contact makes state changes lossless.  Metadata
  // backpressure may delay a later request, but never the scheduled activation.
  assign commit_ready = !commit_pending && !state_change_valid;
  assign activation_due = sample_tick && commit_pending &&
                          (pending_immediate ||
                           sample_timestamp == pending_activation_timestamp);

  // Synchronous consumers use these boundary-effective contacts.  They expose
  // the new values before the activation edge so the sample at the requested
  // timestamp, not the following sample, is tagged and processed as new.
  always_comb begin
    if (activation_due) begin
      sample_config   = pending_config;
      sample_revision = active_revision + 32'd1;
    end else begin
      sample_config   = active_config;
      sample_revision = active_revision;
    end
  end

  always_comb begin
    commit_status = 32'd0;
    commit_status[0] = commit_pending;
    commit_status[1] = success_sticky;
    commit_status[2] = revision_conflict_sticky;
    commit_status[3] = error_sticky;
    commit_status[4] = state_change_valid;
    commit_status[5] = late_sticky;
    commit_status[6] = busy_sticky;
    commit_status[7] = revision_overflow_sticky;
    commit_status[8] = commit_pending && pending_immediate;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      commit_pending                    <= 1'b0;
      pending_config                    <= '0;
      pending_changed_fields            <= 64'd0;
      pending_activation_timestamp      <= 64'd0;
      pending_immediate                 <= 1'b0;
      active_config                     <= '0;
      active_revision                   <= 32'd0;
      commit_accepted                   <= 1'b0;
      commit_rejected                   <= 1'b0;
      commit_reject_reason              <= REJECT_NONE;
      commit_event                      <= 1'b0;
      activation_timestamp              <= 64'd0;
      state_change_valid                <= 1'b0;
      state_change_previous_revision    <= 32'd0;
      state_change_new_revision         <= 32'd0;
      state_change_activation_timestamp <= 64'd0;
      state_change_changed_fields       <= 64'd0;
      success_sticky                    <= 1'b0;
      error_sticky                      <= 1'b0;
      revision_conflict_sticky          <= 1'b0;
      late_sticky                       <= 1'b0;
      busy_sticky                       <= 1'b0;
      revision_overflow_sticky          <= 1'b0;
    end else begin
      commit_accepted <= 1'b0;
      commit_rejected <= 1'b0;
      commit_event    <= 1'b0;

      if (status_clear) begin
        success_sticky           <= 1'b0;
        error_sticky             <= 1'b0;
        revision_conflict_sticky <= 1'b0;
        late_sticky              <= 1'b0;
        busy_sticky              <= 1'b0;
        revision_overflow_sticky <= 1'b0;
        commit_reject_reason     <= REJECT_NONE;
      end

      if (state_change_valid && state_change_ready)
        state_change_valid <= 1'b0;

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
          pending_config               <= shadow_config;
          pending_changed_fields       <= shadow_changed_fields;
          pending_activation_timestamp <= requested_activation_timestamp;
          pending_immediate            <= requested_activation_timestamp == IMMEDIATE_TIMESTAMP;
          commit_accepted              <= 1'b1;
        end
      end

      if (sample_tick && commit_pending) begin
        if (activation_due) begin
          active_config                     <= pending_config;
          active_revision                   <= active_revision + 32'd1;
          activation_timestamp              <= sample_timestamp;
          commit_event                      <= 1'b1;
          commit_pending                    <= 1'b0;
          pending_immediate                 <= 1'b0;
          success_sticky                    <= 1'b1;
          state_change_valid                <= 1'b1;
          state_change_previous_revision    <= active_revision;
          state_change_new_revision         <= active_revision + 32'd1;
          state_change_activation_timestamp <= sample_timestamp;
          state_change_changed_fields       <= pending_changed_fields;
        end else if (sample_timestamp > pending_activation_timestamp) begin
          // The requested tick was not observed.  Never convert an exact
          // schedule into an implicit late activation.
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
