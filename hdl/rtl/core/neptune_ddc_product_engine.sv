// SPDX-License-Identifier: MIT
// Deterministic single-channel DDC product seam.  The phase-to-sine/cosine
// lookup is deliberately external: a generated DDS/CORDIC may be connected to
// nco_lookup_phase without making that vendor choice part of this controller.
// The CIC output is the uncompensated decimated product; a compensation FIR is
// a separate, explicit downstream seam.
module neptune_ddc_product_engine #(
  parameter int CIC_STAGES = 3,
  parameter int CIC_ACCUMULATOR_BITS = 48,
  parameter int MAX_DECIMATION_RATE = 64
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        flush,
  input  logic        clear_diagnostics,

  input  logic        cfg_commit_valid,
  output logic        cfg_commit_ready,
  input  logic [63:0] cfg_activation_timestamp,
  input  logic [31:0] cfg_ddc_revision,
  input  logic [31:0] cfg_product_revision,
  input  logic [31:0] cfg_phase_offset,
  input  logic [31:0] cfg_phase_increment,
  input  logic        cfg_mixer_bypass,
  input  logic        cfg_decimator_bypass,
  input  logic [15:0] cfg_decimation_rate,
  input  logic [5:0]  cfg_output_right_shift,
  output logic        cfg_applied_valid,
  input  logic        cfg_applied_ready,
  output logic [63:0] cfg_applied_timestamp,
  output logic [31:0] cfg_applied_ddc_revision,
  output logic        cfg_activation_missed,
  output logic        cfg_activation_missed_sticky,
  output logic        cfg_rejected,

  input  logic        s_axis_tvalid,
  output logic        s_axis_tready,
  input  logic [31:0] s_axis_tdata,
  input  logic [63:0] s_axis_sample_timestamp,
  input  logic [31:0] s_axis_configuration_revision,
  input  logic [31:0] s_axis_calibration_revision,
  input  logic        s_axis_discontinuity,
  input  logic signed [15:0] s_axis_nco_cosine,
  input  logic signed [15:0] s_axis_nco_sine,
  output logic [31:0] nco_lookup_phase,

  output logic        m_axis_tvalid,
  input  logic        m_axis_tready,
  output logic [31:0] m_axis_tdata,
  output logic [63:0] m_axis_first_sample_timestamp,
  output logic [15:0] m_axis_input_sample_count,
  output logic [31:0] m_axis_configuration_revision,
  output logic [31:0] m_axis_calibration_revision,
  output logic [31:0] m_axis_ddc_revision,
  output logic [31:0] m_axis_product_revision,
  output logic        m_axis_discontinuity,
  output logic        m_axis_metadata_error,
  output logic [31:0] m_axis_clipping_count,

  output logic [63:0] accepted_input_samples,
  output logic [63:0] emitted_output_samples,
  output logic [63:0] preconfiguration_drop_count,
  output logic [63:0] configuration_reject_count,
  output logic [63:0] activation_missed_count,
  output logic [63:0] mixer_clipping_count,
  output logic [63:0] cic_clipping_count,
  output logic [63:0] metadata_error_count,
  output logic [63:0] input_backpressure_cycles,
  output logic [63:0] output_backpressure_cycles,
  output logic [63:0] output_overflow_count,
  output logic [63:0] flush_drop_count,
  output logic        error_sticky,
  output logic        busy
);
  localparam logic [63:0] NEXT_SAFE_BOUNDARY_TIMESTAMP =
    64'hffff_ffff_ffff_ffff;

  logic        pending_valid;
  logic        pending_next_safe_boundary;
  logic [63:0] pending_activation_timestamp;
  logic [31:0] pending_ddc_revision;
  logic [31:0] pending_product_revision;
  logic [31:0] pending_phase_offset;
  logic [31:0] pending_phase_increment;
  logic        pending_mixer_bypass;
  logic        pending_decimator_bypass;
  logic [15:0] pending_decimation_rate;
  logic [5:0]  pending_output_right_shift;

  logic        active_valid;
  logic [31:0] active_ddc_revision;
  logic [31:0] active_product_revision;
  logic [31:0] active_phase_offset;
  logic [31:0] active_phase_increment;
  logic        active_mixer_bypass;
  logic        active_decimator_bypass;
  logic [15:0] active_decimation_rate;
  logic [5:0]  active_output_right_shift;

  logic [15:0] group_position;
  logic [63:0] group_first_timestamp;
  logic [31:0] group_configuration_revision;
  logic [31:0] group_calibration_revision;
  logic        group_discontinuity;
  logic        group_metadata_error;
  logic [31:0] group_mixer_clipping_count;

  logic [63:0] result_first_timestamp;
  logic [15:0] result_input_sample_count;
  logic [31:0] result_configuration_revision;
  logic [31:0] result_calibration_revision;
  logic [31:0] result_ddc_revision;
  logic [31:0] result_product_revision;
  logic        result_discontinuity;
  logic        result_metadata_error;
  logic [31:0] result_mixer_clipping_count;

  logic        output_valid;
  logic [31:0] output_data;
  logic [63:0] output_first_timestamp;
  logic [15:0] output_input_sample_count;
  logic [31:0] output_configuration_revision;
  logic [31:0] output_calibration_revision;
  logic [31:0] output_ddc_revision;
  logic [31:0] output_product_revision;
  logic        output_discontinuity;
  logic        output_metadata_error;
  logic [31:0] output_clipping_count;

  logic [31:0] nco_phase;
  logic        nco_phase_reset;
  logic [31:0] nco_phase_reset_value;
  logic signed [15:0] mixed_i;
  logic signed [15:0] mixed_q;
  logic        mixer_clipped;
  logic        cic_output_valid;
  logic signed [15:0] cic_output_i;
  logic signed [15:0] cic_output_q;
  logic        cic_clipped;
  logic        cic_configuration_error;
  logic        cic_flush;
  logic [15:0] effective_rate;
  logic [5:0]  effective_shift;
  logic        commit_configuration_valid;
  logic        commit_transfer;
  logic        immediate_initial_activation;
  logic        pending_exact;
  logic        pending_skipped;
  logic        activation_miss;
  logic        activation_at_boundary;
  logic        source_transfer;
  logic        preconfiguration_transfer;
  logic        output_transfer;
  logic        output_slot_ready;
  logic        group_final_transfer;
  logic        group_metadata_mismatch;
  logic        result_metadata_error_next;
  logic [31:0] result_mixer_clipping_next;

  function automatic logic [63:0] increment64(input logic [63:0] value);
    increment64 = value + 64'd1;
  endfunction

  assign commit_configuration_valid = cfg_ddc_revision != 0 &&
    cfg_product_revision != 0 &&
    (cfg_decimator_bypass ||
     (cfg_decimation_rate != 0 && cfg_decimation_rate <= MAX_DECIMATION_RATE));
  // A new transaction cannot obscure either a scheduled request or an
  // unacknowledged completion record.
  assign cfg_commit_ready = !pending_valid && !cfg_applied_valid;
  assign commit_transfer = cfg_commit_valid && cfg_commit_ready;
  assign immediate_initial_activation = commit_transfer &&
    commit_configuration_valid && !active_valid && cfg_activation_timestamp == 0;

  assign pending_exact = pending_valid && !pending_next_safe_boundary &&
                         s_axis_tvalid &&
                         s_axis_sample_timestamp == pending_activation_timestamp;
  assign pending_skipped = pending_valid && !pending_next_safe_boundary &&
                           s_axis_tvalid &&
                           s_axis_sample_timestamp > pending_activation_timestamp;
  // A DDC change cannot split a CIC accumulation group.  Reaching the exact
  // target inside a group is therefore a failed schedule, never permission to
  // apply the request at a later boundary.
  assign activation_miss = pending_skipped ||
                           (pending_exact && group_position != 0);
  assign activation_at_boundary = pending_valid && s_axis_tvalid &&
    group_position == 0 && (pending_next_safe_boundary || pending_exact);
  assign output_transfer = output_valid && m_axis_tready;
  assign output_slot_ready = !output_valid || m_axis_tready;

  // cic_output_valid represents an output that must consume the elastic output
  // slot on this edge.  Stopping the input while it is asserted prevents the
  // rate-one case from overwriting that slot under downstream backpressure.
  always_comb begin
    if (!rst_n || flush || activation_at_boundary ||
        immediate_initial_activation)
      s_axis_tready = 1'b0;
    else if (!active_valid)
      s_axis_tready = !pending_exact;
    else
      s_axis_tready = !cic_output_valid && output_slot_ready;
  end
  assign source_transfer = s_axis_tvalid && s_axis_tready && active_valid;
  assign preconfiguration_transfer = s_axis_tvalid && s_axis_tready &&
                                     !active_valid;

  assign effective_rate = active_decimator_bypass ? 16'd1 :
                          active_decimation_rate;
  assign effective_shift = active_decimator_bypass ? 6'd0 :
                           active_output_right_shift;
  assign group_final_transfer = source_transfer &&
                                group_position + 16'd1 >= effective_rate;
  assign group_metadata_mismatch = source_transfer && group_position != 0 &&
    (s_axis_configuration_revision != group_configuration_revision ||
     s_axis_calibration_revision != group_calibration_revision);
  assign result_metadata_error_next = group_metadata_error ||
                                      group_metadata_mismatch;
  assign result_mixer_clipping_next = group_mixer_clipping_count +
                                      (mixer_clipped ? 32'd1 : 32'd0);

  assign cic_flush = flush || activation_at_boundary ||
                     immediate_initial_activation;
  assign nco_phase_reset = activation_at_boundary ||
                           immediate_initial_activation;
  assign nco_phase_reset_value = activation_at_boundary ?
                                 pending_phase_offset :
                                 (immediate_initial_activation ?
                                  cfg_phase_offset : active_phase_offset);
  assign nco_lookup_phase = nco_phase;

  neptune_nco nco (
    .clk(clk),
    .rst_n(rst_n && !flush),
    .sample_tick(source_transfer),
    .phase_reset(nco_phase_reset),
    .phase_offset(nco_phase_reset_value),
    .phase_increment(active_phase_increment),
    .phase(nco_phase)
  );

  neptune_ddc_mixer mixer (
    .bypass(active_mixer_bypass),
    .sample_i($signed(s_axis_tdata[15:0])),
    .sample_q($signed(s_axis_tdata[31:16])),
    .cosine(s_axis_nco_cosine),
    .sine(s_axis_nco_sine),
    .mixed_i(mixed_i),
    .mixed_q(mixed_q),
    .clipped(mixer_clipped)
  );

  neptune_cic_decimator #(
    .STAGES(CIC_STAGES),
    .ACCUMULATOR_BITS(CIC_ACCUMULATOR_BITS),
    .MAX_RATE(MAX_DECIMATION_RATE)
  ) cic (
    .clk(clk),
    .rst_n(rst_n),
    .flush(cic_flush),
    .sample_valid(source_transfer),
    .sample_i(mixed_i),
    .sample_q(mixed_q),
    .rate(effective_rate),
    .output_right_shift(effective_shift),
    .output_valid(cic_output_valid),
    .output_i(cic_output_i),
    .output_q(cic_output_q),
    .clipped(cic_clipped),
    .configuration_error(cic_configuration_error)
  );

  assign m_axis_tvalid = output_valid;
  assign m_axis_tdata = output_data;
  assign m_axis_first_sample_timestamp = output_first_timestamp;
  assign m_axis_input_sample_count = output_input_sample_count;
  assign m_axis_configuration_revision = output_configuration_revision;
  assign m_axis_calibration_revision = output_calibration_revision;
  assign m_axis_ddc_revision = output_ddc_revision;
  assign m_axis_product_revision = output_product_revision;
  assign m_axis_discontinuity = output_discontinuity;
  assign m_axis_metadata_error = output_metadata_error;
  assign m_axis_clipping_count = output_clipping_count;
  assign busy = pending_valid || group_position != 0 || cic_output_valid ||
                output_valid;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pending_valid                     <= 1'b0;
      pending_next_safe_boundary        <= 1'b0;
      pending_activation_timestamp      <= 64'd0;
      pending_ddc_revision              <= 32'd0;
      pending_product_revision          <= 32'd0;
      pending_phase_offset              <= 32'd0;
      pending_phase_increment           <= 32'd0;
      pending_mixer_bypass              <= 1'b1;
      pending_decimator_bypass          <= 1'b1;
      pending_decimation_rate           <= 16'd1;
      pending_output_right_shift        <= 6'd0;
      active_valid                      <= 1'b0;
      active_ddc_revision               <= 32'd0;
      active_product_revision           <= 32'd0;
      active_phase_offset               <= 32'd0;
      active_phase_increment            <= 32'd0;
      active_mixer_bypass               <= 1'b1;
      active_decimator_bypass           <= 1'b1;
      active_decimation_rate            <= 16'd1;
      active_output_right_shift         <= 6'd0;
      group_position                    <= 16'd0;
      group_first_timestamp             <= 64'd0;
      group_configuration_revision      <= 32'd0;
      group_calibration_revision        <= 32'd0;
      group_discontinuity               <= 1'b0;
      group_metadata_error              <= 1'b0;
      group_mixer_clipping_count        <= 32'd0;
      result_first_timestamp            <= 64'd0;
      result_input_sample_count         <= 16'd0;
      result_configuration_revision     <= 32'd0;
      result_calibration_revision       <= 32'd0;
      result_ddc_revision               <= 32'd0;
      result_product_revision           <= 32'd0;
      result_discontinuity              <= 1'b0;
      result_metadata_error             <= 1'b0;
      result_mixer_clipping_count       <= 32'd0;
      output_valid                      <= 1'b0;
      output_data                       <= 32'd0;
      output_first_timestamp            <= 64'd0;
      output_input_sample_count         <= 16'd0;
      output_configuration_revision     <= 32'd0;
      output_calibration_revision       <= 32'd0;
      output_ddc_revision               <= 32'd0;
      output_product_revision           <= 32'd0;
      output_discontinuity              <= 1'b0;
      output_metadata_error             <= 1'b0;
      output_clipping_count             <= 32'd0;
      cfg_applied_valid                 <= 1'b0;
      cfg_applied_timestamp             <= 64'd0;
      cfg_applied_ddc_revision          <= 32'd0;
      cfg_activation_missed             <= 1'b0;
      cfg_activation_missed_sticky      <= 1'b0;
      cfg_rejected                      <= 1'b0;
      accepted_input_samples            <= 64'd0;
      emitted_output_samples            <= 64'd0;
      preconfiguration_drop_count       <= 64'd0;
      configuration_reject_count        <= 64'd0;
      activation_missed_count           <= 64'd0;
      mixer_clipping_count              <= 64'd0;
      cic_clipping_count                <= 64'd0;
      metadata_error_count              <= 64'd0;
      input_backpressure_cycles         <= 64'd0;
      output_backpressure_cycles        <= 64'd0;
      output_overflow_count             <= 64'd0;
      flush_drop_count                  <= 64'd0;
      error_sticky                      <= 1'b0;
    end else begin
      cfg_activation_missed <= 1'b0;
      if (cfg_applied_valid && cfg_applied_ready)
        cfg_applied_valid <= 1'b0;
      cfg_rejected          <= 1'b0;

      if (clear_diagnostics) begin
        accepted_input_samples      <= 64'd0;
        emitted_output_samples      <= 64'd0;
        preconfiguration_drop_count <= 64'd0;
        configuration_reject_count  <= 64'd0;
        activation_missed_count     <= 64'd0;
        cfg_activation_missed_sticky <= 1'b0;
        mixer_clipping_count        <= 64'd0;
        cic_clipping_count          <= 64'd0;
        metadata_error_count        <= 64'd0;
        input_backpressure_cycles   <= 64'd0;
        output_backpressure_cycles  <= 64'd0;
        output_overflow_count       <= 64'd0;
        flush_drop_count            <= 64'd0;
        error_sticky                <= 1'b0;
      end else begin
        if (source_transfer)
          accepted_input_samples <= increment64(accepted_input_samples);
        if (output_transfer)
          emitted_output_samples <= increment64(emitted_output_samples);
        if (preconfiguration_transfer) begin
          preconfiguration_drop_count <= increment64(preconfiguration_drop_count);
          error_sticky <= 1'b1;
        end
        if (source_transfer && mixer_clipped)
          mixer_clipping_count <= increment64(mixer_clipping_count);
        if (cic_output_valid && cic_clipped)
          cic_clipping_count <= increment64(cic_clipping_count);
        if (group_final_transfer && result_metadata_error_next) begin
          metadata_error_count <= increment64(metadata_error_count);
          error_sticky <= 1'b1;
        end
        if (s_axis_tvalid && !s_axis_tready && !activation_at_boundary)
          input_backpressure_cycles <= increment64(input_backpressure_cycles);
        if (output_valid && !m_axis_tready)
          output_backpressure_cycles <= increment64(output_backpressure_cycles);
        if (cic_output_valid && !output_slot_ready) begin
          output_overflow_count <= increment64(output_overflow_count);
          error_sticky <= 1'b1;
        end
        if (flush && (group_position != 0 || cic_output_valid || output_valid))
          flush_drop_count <= increment64(flush_drop_count);
      end

      if (commit_transfer) begin
        if (!commit_configuration_valid) begin
          cfg_rejected <= 1'b1;
          error_sticky <= 1'b1;
          if (!clear_diagnostics)
            configuration_reject_count <= increment64(configuration_reject_count);
        end else if (!immediate_initial_activation) begin
          pending_valid                  <= 1'b1;
          pending_next_safe_boundary     <=
            cfg_activation_timestamp == NEXT_SAFE_BOUNDARY_TIMESTAMP;
          pending_activation_timestamp   <= cfg_activation_timestamp;
          pending_ddc_revision           <= cfg_ddc_revision;
          pending_product_revision       <= cfg_product_revision;
          pending_phase_offset           <= cfg_phase_offset;
          pending_phase_increment        <= cfg_phase_increment;
          pending_mixer_bypass           <= cfg_mixer_bypass;
          pending_decimator_bypass       <= cfg_decimator_bypass;
          pending_decimation_rate        <= cfg_decimation_rate;
          pending_output_right_shift     <= cfg_output_right_shift;
        end
      end

      if (immediate_initial_activation) begin
        active_valid              <= 1'b1;
        active_ddc_revision       <= cfg_ddc_revision;
        active_product_revision   <= cfg_product_revision;
        active_phase_offset       <= cfg_phase_offset;
        active_phase_increment    <= cfg_phase_increment;
        active_mixer_bypass       <= cfg_mixer_bypass;
        active_decimator_bypass   <= cfg_decimator_bypass;
        active_decimation_rate    <= cfg_decimation_rate;
        active_output_right_shift <= cfg_output_right_shift;
        cfg_applied_valid         <= 1'b1;
        cfg_applied_timestamp     <= 64'd0;
        cfg_applied_ddc_revision  <= cfg_ddc_revision;
      end

      if (activation_at_boundary) begin
        active_valid              <= 1'b1;
        active_ddc_revision       <= pending_ddc_revision;
        active_product_revision   <= pending_product_revision;
        active_phase_offset       <= pending_phase_offset;
        active_phase_increment    <= pending_phase_increment;
        active_mixer_bypass       <= pending_mixer_bypass;
        active_decimator_bypass   <= pending_decimator_bypass;
        active_decimation_rate    <= pending_decimation_rate;
        active_output_right_shift <= pending_output_right_shift;
        pending_valid             <= 1'b0;
        pending_next_safe_boundary <= 1'b0;
        cfg_applied_valid         <= 1'b1;
        cfg_applied_timestamp     <= s_axis_sample_timestamp;
        cfg_applied_ddc_revision  <= pending_ddc_revision;
        group_discontinuity        <= 1'b1;
      end

      if (activation_miss) begin
        // Active DSP state and the successful-activation contact are
        // intentionally untouched.  The held source beat continues under the
        // previous complete configuration.
        pending_valid             <= 1'b0;
        pending_next_safe_boundary <= 1'b0;
        cfg_activation_missed     <= 1'b1;
        cfg_activation_missed_sticky <= 1'b1;
        error_sticky              <= 1'b1;
        if (!clear_diagnostics)
          activation_missed_count <= increment64(activation_missed_count);
      end

      if (output_transfer)
        output_valid <= 1'b0;

      if (cic_output_valid) begin
        if (output_slot_ready) begin
          output_valid                  <= 1'b1;
          output_data                   <= {cic_output_q, cic_output_i};
          output_first_timestamp        <= result_first_timestamp;
          output_input_sample_count     <= result_input_sample_count;
          output_configuration_revision <= result_configuration_revision;
          output_calibration_revision   <= result_calibration_revision;
          output_ddc_revision           <= result_ddc_revision;
          output_product_revision       <= result_product_revision;
          output_discontinuity          <= result_discontinuity;
          output_metadata_error         <= result_metadata_error;
          output_clipping_count         <= result_mixer_clipping_count +
                                           (cic_clipped ? 32'd1 : 32'd0);
        end
      end

      if (source_transfer) begin
        if (group_position == 0) begin
          group_first_timestamp        <= s_axis_sample_timestamp;
          group_configuration_revision <= s_axis_configuration_revision;
          group_calibration_revision   <= s_axis_calibration_revision;
          group_discontinuity          <= group_discontinuity ||
                                          s_axis_discontinuity;
          group_metadata_error         <= 1'b0;
          group_mixer_clipping_count   <= mixer_clipped ? 32'd1 : 32'd0;
        end else begin
          group_discontinuity <= group_discontinuity ||
                                 s_axis_discontinuity;
          group_metadata_error <= result_metadata_error_next;
          group_mixer_clipping_count <= result_mixer_clipping_next;
        end

        if (group_final_transfer) begin
          result_first_timestamp <= group_position == 0 ?
                                    s_axis_sample_timestamp :
                                    group_first_timestamp;
          result_input_sample_count <= effective_rate;
          result_configuration_revision <= group_position == 0 ?
            s_axis_configuration_revision : group_configuration_revision;
          result_calibration_revision <= group_position == 0 ?
            s_axis_calibration_revision : group_calibration_revision;
          result_ddc_revision         <= active_ddc_revision;
          result_product_revision     <= active_product_revision;
          result_discontinuity        <= group_discontinuity ||
                                         s_axis_discontinuity;
          result_metadata_error       <= result_metadata_error_next;
          result_mixer_clipping_count <= result_mixer_clipping_next;
          group_position              <= 16'd0;
          group_discontinuity         <= 1'b0;
          group_metadata_error        <= 1'b0;
          group_mixer_clipping_count  <= 32'd0;
        end else begin
          group_position <= group_position + 16'd1;
        end
      end

      if (flush) begin
        group_position             <= 16'd0;
        group_discontinuity        <= 1'b1;
        group_metadata_error       <= 1'b0;
        group_mixer_clipping_count <= 32'd0;
        output_valid               <= 1'b0;
      end

      if (!clear_diagnostics && cic_configuration_error) begin
        error_sticky <= 1'b1;
      end
    end
  end
endmodule
