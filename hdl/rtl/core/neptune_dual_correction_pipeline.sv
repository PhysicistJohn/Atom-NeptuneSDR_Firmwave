// SPDX-License-Identifier: MIT
// Three-stage, fully elastic dual-channel correction pipeline.
//
// One input beat contains both complex channels:
//   s_data = {ch1_q, ch1_i, ch0_q, ch0_i}
//
// Clipping uses the corresponding scalar-component order:
//   m_clipping[3:0] = {ch1_q, ch1_i, ch0_q, ch0_i}
//
// The IQ and channel-calibration controls are snapshotted with each accepted
// input beat.  A coefficient update may therefore occur on every input
// handshake without mixing correction revisions inside the pipeline.  The DC
// controls are consumed directly by the first stage on that same handshake.
module neptune_dual_correction_pipeline (
  input  logic               clk,
  input  logic               rst_n,

  input  logic               s_valid,
  output logic               s_ready,
  input  logic [63:0]        s_data,
  input  logic [63:0]        s_timestamp,
  input  logic [31:0]        s_fraction_q32,
  input  logic [31:0]        s_config_revision,
  input  logic [31:0]        s_calibration_revision,
  input  logic [31:0]        s_device_state_revision,
  input  logic [31:0]        s_state_flags,
  input  logic [3:0]         s_channel_mask,
  input  logic [3:0]         s_flags,
  input  logic               s_discontinuity,
  input  logic               s_egress_channel,

  input  logic [1:0]         dc_bypass,
  input  logic signed [15:0] rx0_dc_i,
  input  logic signed [15:0] rx0_dc_q,
  input  logic signed [15:0] rx1_dc_i,
  input  logic signed [15:0] rx1_dc_q,
  input  logic [1:0]         iq_bypass,
  input  logic signed [15:0] rx0_a_i,
  input  logic signed [15:0] rx0_a_q,
  input  logic signed [15:0] rx0_b_i,
  input  logic signed [15:0] rx0_b_q,
  input  logic signed [15:0] rx1_a_i,
  input  logic signed [15:0] rx1_a_q,
  input  logic signed [15:0] rx1_b_i,
  input  logic signed [15:0] rx1_b_q,
  input  logic [1:0]         channel_cal_bypass,
  input  logic signed [15:0] rx0_gain_i,
  input  logic signed [15:0] rx0_gain_q,
  input  logic signed [15:0] rx1_gain_i,
  input  logic signed [15:0] rx1_gain_q,

  output logic               m_valid,
  input  logic               m_ready,
  output logic [63:0]        m_data,
  output logic [63:0]        m_timestamp,
  output logic [31:0]        m_fraction_q32,
  output logic [31:0]        m_config_revision,
  output logic [31:0]        m_calibration_revision,
  output logic [31:0]        m_device_state_revision,
  output logic [31:0]        m_state_flags,
  output logic [3:0]         m_channel_mask,
  output logic [3:0]         m_flags,
  output logic               m_discontinuity,
  output logic               m_egress_channel,
  output logic [3:0]         m_clipping
);
  logic stage0_valid;
  logic stage1_valid;
  logic stage2_valid;
  logic stage0_ready;
  logic stage1_ready;
  logic stage2_ready;

  logic [63:0] stage0_data;
  logic [63:0] stage1_data;
  logic [63:0] stage2_data;
  logic [3:0] stage0_clipping;
  logic [3:0] stage1_clipping;
  logic [3:0] stage2_clipping;

  logic [63:0] stage0_timestamp;
  logic [63:0] stage1_timestamp;
  logic [63:0] stage2_timestamp;
  logic [31:0] stage0_fraction_q32;
  logic [31:0] stage1_fraction_q32;
  logic [31:0] stage2_fraction_q32;
  logic [31:0] stage0_config_revision;
  logic [31:0] stage1_config_revision;
  logic [31:0] stage2_config_revision;
  logic [31:0] stage0_calibration_revision;
  logic [31:0] stage1_calibration_revision;
  logic [31:0] stage2_calibration_revision;
  logic [31:0] stage0_device_state_revision;
  logic [31:0] stage1_device_state_revision;
  logic [31:0] stage2_device_state_revision;
  logic [31:0] stage0_state_flags;
  logic [31:0] stage1_state_flags;
  logic [31:0] stage2_state_flags;
  logic [3:0] stage0_channel_mask;
  logic [3:0] stage1_channel_mask;
  logic [3:0] stage2_channel_mask;
  logic [3:0] stage0_flags;
  logic [3:0] stage1_flags;
  logic [3:0] stage2_flags;
  logic stage0_discontinuity;
  logic stage1_discontinuity;
  logic stage2_discontinuity;
  logic stage0_egress_channel;
  logic stage1_egress_channel;
  logic stage2_egress_channel;

  logic [1:0] stage0_iq_bypass;
  logic signed [15:0] stage0_rx0_a_i;
  logic signed [15:0] stage0_rx0_a_q;
  logic signed [15:0] stage0_rx0_b_i;
  logic signed [15:0] stage0_rx0_b_q;
  logic signed [15:0] stage0_rx1_a_i;
  logic signed [15:0] stage0_rx1_a_q;
  logic signed [15:0] stage0_rx1_b_i;
  logic signed [15:0] stage0_rx1_b_q;

  logic [1:0] stage0_channel_cal_bypass;
  logic [1:0] stage1_channel_cal_bypass;
  logic signed [15:0] stage0_rx0_gain_i;
  logic signed [15:0] stage0_rx0_gain_q;
  logic signed [15:0] stage0_rx1_gain_i;
  logic signed [15:0] stage0_rx1_gain_q;
  logic signed [15:0] stage1_rx0_gain_i;
  logic signed [15:0] stage1_rx0_gain_q;
  logic signed [15:0] stage1_rx1_gain_i;
  logic signed [15:0] stage1_rx1_gain_q;

  logic signed [15:0] dc0_i;
  logic signed [15:0] dc0_q;
  logic signed [15:0] dc1_i;
  logic signed [15:0] dc1_q;
  logic [1:0] dc0_clipping;
  logic [1:0] dc1_clipping;
  logic signed [15:0] iq0_i;
  logic signed [15:0] iq0_q;
  logic signed [15:0] iq1_i;
  logic signed [15:0] iq1_q;
  logic [1:0] iq0_clipping;
  logic [1:0] iq1_clipping;
  logic signed [15:0] cal0_i;
  logic signed [15:0] cal0_q;
  logic signed [15:0] cal1_i;
  logic signed [15:0] cal1_q;
  logic [1:0] cal0_clipping;
  logic [1:0] cal1_clipping;
  logic [3:0] dc_clipping;
  logic [3:0] iq_clipping;
  logic [3:0] cal_clipping;

  // Each register is a one-entry elastic buffer.  Ready ripples backward only
  // through these three valid/ready terms; sample arithmetic never appears on
  // the ready path.
  assign stage2_ready = !stage2_valid || m_ready;
  assign stage1_ready = !stage1_valid || stage2_ready;
  assign stage0_ready = !stage0_valid || stage1_ready;
  assign s_ready = stage0_ready;

  neptune_dc_correct dc0 (
    .bypass(dc_bypass[0]),
    .sample_i(s_data[15:0]), .sample_q(s_data[31:16]),
    .dc_i(rx0_dc_i), .dc_q(rx0_dc_q),
    .corrected_i(dc0_i), .corrected_q(dc0_q),
    .clipping(dc0_clipping), .clipped()
  );

  neptune_dc_correct dc1 (
    .bypass(dc_bypass[1]),
    .sample_i(s_data[47:32]), .sample_q(s_data[63:48]),
    .dc_i(rx1_dc_i), .dc_q(rx1_dc_q),
    .corrected_i(dc1_i), .corrected_q(dc1_q),
    .clipping(dc1_clipping), .clipped()
  );

  assign dc_clipping = {
    dc1_clipping[1], dc1_clipping[0],
    dc0_clipping[1], dc0_clipping[0]
  };

  neptune_widely_linear_correct iq0 (
    .bypass(stage0_iq_bypass[0]),
    .sample_i(stage0_data[15:0]), .sample_q(stage0_data[31:16]),
    .a_i(stage0_rx0_a_i), .a_q(stage0_rx0_a_q),
    .b_i(stage0_rx0_b_i), .b_q(stage0_rx0_b_q),
    .corrected_i(iq0_i), .corrected_q(iq0_q),
    .clipping(iq0_clipping), .clipped()
  );

  neptune_widely_linear_correct iq1 (
    .bypass(stage0_iq_bypass[1]),
    .sample_i(stage0_data[47:32]), .sample_q(stage0_data[63:48]),
    .a_i(stage0_rx1_a_i), .a_q(stage0_rx1_a_q),
    .b_i(stage0_rx1_b_i), .b_q(stage0_rx1_b_q),
    .corrected_i(iq1_i), .corrected_q(iq1_q),
    .clipping(iq1_clipping), .clipped()
  );

  assign iq_clipping = {
    iq1_clipping[1], iq1_clipping[0],
    iq0_clipping[1], iq0_clipping[0]
  };

  neptune_widely_linear_correct channel_cal0 (
    .bypass(stage1_channel_cal_bypass[0]),
    .sample_i(stage1_data[15:0]), .sample_q(stage1_data[31:16]),
    .a_i(stage1_rx0_gain_i), .a_q(stage1_rx0_gain_q),
    .b_i(16'sd0), .b_q(16'sd0),
    .corrected_i(cal0_i), .corrected_q(cal0_q),
    .clipping(cal0_clipping), .clipped()
  );

  neptune_widely_linear_correct channel_cal1 (
    .bypass(stage1_channel_cal_bypass[1]),
    .sample_i(stage1_data[47:32]), .sample_q(stage1_data[63:48]),
    .a_i(stage1_rx1_gain_i), .a_q(stage1_rx1_gain_q),
    .b_i(16'sd0), .b_q(16'sd0),
    .corrected_i(cal1_i), .corrected_q(cal1_q),
    .clipping(cal1_clipping), .clipped()
  );

  assign cal_clipping = {
    cal1_clipping[1], cal1_clipping[0],
    cal0_clipping[1], cal0_clipping[0]
  };

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      stage0_valid <= 1'b0;
      stage1_valid <= 1'b0;
      stage2_valid <= 1'b0;
    end else begin
      if (stage2_ready) begin
        stage2_valid <= stage1_valid;
        if (stage1_valid) begin
          stage2_data <= {cal1_q, cal1_i, cal0_q, cal0_i};
          stage2_clipping <= stage1_clipping | cal_clipping;
          stage2_timestamp <= stage1_timestamp;
          stage2_fraction_q32 <= stage1_fraction_q32;
          stage2_config_revision <= stage1_config_revision;
          stage2_calibration_revision <= stage1_calibration_revision;
          stage2_device_state_revision <= stage1_device_state_revision;
          stage2_state_flags <= stage1_state_flags;
          stage2_channel_mask <= stage1_channel_mask;
          stage2_flags <= stage1_flags;
          stage2_discontinuity <= stage1_discontinuity;
          stage2_egress_channel <= stage1_egress_channel;
        end
      end

      if (stage1_ready) begin
        stage1_valid <= stage0_valid;
        if (stage0_valid) begin
          stage1_data <= {iq1_q, iq1_i, iq0_q, iq0_i};
          stage1_clipping <= stage0_clipping | iq_clipping;
          stage1_timestamp <= stage0_timestamp;
          stage1_fraction_q32 <= stage0_fraction_q32;
          stage1_config_revision <= stage0_config_revision;
          stage1_calibration_revision <= stage0_calibration_revision;
          stage1_device_state_revision <= stage0_device_state_revision;
          stage1_state_flags <= stage0_state_flags;
          stage1_channel_mask <= stage0_channel_mask;
          stage1_flags <= stage0_flags;
          stage1_discontinuity <= stage0_discontinuity;
          stage1_egress_channel <= stage0_egress_channel;
          stage1_channel_cal_bypass <= stage0_channel_cal_bypass;
          stage1_rx0_gain_i <= stage0_rx0_gain_i;
          stage1_rx0_gain_q <= stage0_rx0_gain_q;
          stage1_rx1_gain_i <= stage0_rx1_gain_i;
          stage1_rx1_gain_q <= stage0_rx1_gain_q;
        end
      end

      if (stage0_ready) begin
        stage0_valid <= s_valid;
        if (s_valid) begin
          stage0_data <= {dc1_q, dc1_i, dc0_q, dc0_i};
          stage0_clipping <= dc_clipping;
          stage0_timestamp <= s_timestamp;
          stage0_fraction_q32 <= s_fraction_q32;
          stage0_config_revision <= s_config_revision;
          stage0_calibration_revision <= s_calibration_revision;
          stage0_device_state_revision <= s_device_state_revision;
          stage0_state_flags <= s_state_flags;
          stage0_channel_mask <= s_channel_mask;
          stage0_flags <= s_flags;
          stage0_discontinuity <= s_discontinuity;
          stage0_egress_channel <= s_egress_channel;
          stage0_iq_bypass <= iq_bypass;
          stage0_rx0_a_i <= rx0_a_i;
          stage0_rx0_a_q <= rx0_a_q;
          stage0_rx0_b_i <= rx0_b_i;
          stage0_rx0_b_q <= rx0_b_q;
          stage0_rx1_a_i <= rx1_a_i;
          stage0_rx1_a_q <= rx1_a_q;
          stage0_rx1_b_i <= rx1_b_i;
          stage0_rx1_b_q <= rx1_b_q;
          stage0_channel_cal_bypass <= channel_cal_bypass;
          stage0_rx0_gain_i <= rx0_gain_i;
          stage0_rx0_gain_q <= rx0_gain_q;
          stage0_rx1_gain_i <= rx1_gain_i;
          stage0_rx1_gain_q <= rx1_gain_q;
        end
      end
    end
  end

  assign m_valid = stage2_valid;
  assign m_data = stage2_data;
  assign m_timestamp = stage2_timestamp;
  assign m_fraction_q32 = stage2_fraction_q32;
  assign m_config_revision = stage2_config_revision;
  assign m_calibration_revision = stage2_calibration_revision;
  assign m_device_state_revision = stage2_device_state_revision;
  assign m_state_flags = stage2_state_flags;
  assign m_channel_mask = stage2_channel_mask;
  assign m_flags = stage2_flags;
  assign m_discontinuity = stage2_discontinuity;
  assign m_egress_channel = stage2_egress_channel;
  assign m_clipping = stage2_clipping;
endmodule
