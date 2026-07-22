// SPDX-License-Identifier: MIT
// Board-independent dual-RX proof pipeline. The raw output remains full-rate;
// the selected continuous channel is corrected at the input rate and then
// filtered to 55 MSPS for Ethernet transport.
module neptune_rx_pipeline #(
  parameter int S8BF_BLOCK_SAMPLES = 4096
) (
  input  logic               sample_clk,
  input  logic               rst_n,
  input  logic               sample_tick,
  input  logic signed [15:0] rx0_i,
  input  logic signed [15:0] rx0_q,
  input  logic signed [15:0] rx1_i,
  input  logic signed [15:0] rx1_q,
  input  logic [3:0]         channel_mask,
  input  logic               interface_error,
  input  logic               external_discontinuity,
  input  logic               counter_set_valid,
  input  logic [63:0]        counter_set_value,
  input  logic [31:0]        config_revision,
  input  logic [31:0]        calibration_revision,
  input  logic [31:0]        device_state_revision,
  input  logic [31:0]        state_flags,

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

  input  logic               egress_channel,
  input  logic [3:0]         s8_right_shift,
  input  logic               resampler_flush,
  input  logic               s8bf_enable,
  input  logic               s8bf_force_block_end,
  input  logic [1:0]         s8bf_normalization_strategy,
  input  logic [2:0]         s8bf_headroom_bits,
  input  logic [15:0]        s8bf_attack_blocks,
  input  logic [15:0]        s8bf_release_blocks,

  output logic               raw_valid,
  input  logic               raw_ready,
  output logic [63:0]        raw_s16,
  output logic [63:0]        raw_timestamp,
  output logic [3:0]         raw_flags,
  output logic [63:0]        raw_dropped_samples,
  output logic               raw_overflow_event,

  output logic               egress_valid,
  input  logic               egress_ready,
  output logic [31:0]        egress_s16,
  output logic [23:0]        egress_s12p,
  output logic [15:0]        egress_s8,
  output logic [1:0]         egress_clipping,
  output logic [1:0]         egress_s12p_clipping,
  output logic               correction_clipping_event,
  output logic [63:0]        correction_clipping_components,
  output logic [63:0]        egress_source_timestamp,
  output logic [31:0]        egress_source_fraction_q32,
  output logic [10:0]        egress_resampler_phase_numerator,
  output logic [31:0]        egress_config_revision,
  output logic [31:0]        egress_calibration_revision,
  output logic [31:0]        egress_device_state_revision,
  output logic [31:0]        egress_state_flags,
  output logic               egress_discontinuity,
  output logic [63:0]        egress_dropped_samples,
  output logic               egress_overflow_event,
  output logic               overflow_sticky,
  output logic               s8bf_valid,
  input  logic               s8bf_ready,
  output logic signed [7:0]  s8bf_i,
  output logic signed [7:0]  s8bf_q,
  output logic               s8bf_block_start,
  output logic               s8bf_block_end,
  output logic signed [5:0]  s8bf_reconstruction_exponent,
  output logic [31:0]        s8bf_scale_numerator,
  output logic [31:0]        s8bf_scale_denominator,
  output logic [1:0]         s8bf_applied_strategy,
  output logic [2:0]         s8bf_applied_headroom_bits,
  output logic [31:0]        s8bf_block_sample_count,
  output logic [15:0]        s8bf_block_peak,
  output logic [31:0]        s8bf_block_peak_q16_16,
  output logic [63:0]        s8bf_block_sum_squares,
  output logic [31:0]        s8bf_block_rms_q16_16,
  output logic [31:0]        s8bf_block_clipping_count,
  output logic [63:0]        s8bf_source_timestamp,
  output logic [31:0]        s8bf_source_fraction_q32,
  output logic [10:0]        s8bf_resampler_phase_numerator,
  output logic               s8bf_discontinuity,
  output logic [31:0]        s8bf_config_revision,
  output logic [31:0]        s8bf_calibration_revision,
  output logic [31:0]        s8bf_device_state_revision,
  output logic [31:0]        s8bf_state_flags
);
  logic [63:0] timestamp;
  logic timestamp_discontinuity;
  logic [31:0] timestamp_epoch;
  logic raw_overflow;
  logic proc_overflow;
  logic proc_overflow_event;
  logic [63:0] proc_data;
  logic [63:0] proc_timestamp;
  logic [31:0] proc_config_revision;
  logic [31:0] proc_calibration_revision;
  logic [31:0] proc_device_state_revision;
  logic [31:0] proc_state_flags;
  logic [3:0] proc_channel_mask;
  logic [3:0] proc_flags;
  logic proc_valid;
  logic proc_ready;
  logic corr_valid;
  logic corr_ready;
  logic [63:0] corr_data;
  logic [63:0] corr_timestamp;
  logic [31:0] corr_fraction_q32;
  logic [31:0] corr_config_revision;
  logic [31:0] corr_calibration_revision;
  logic [31:0] corr_device_state_revision;
  logic [31:0] corr_state_flags;
  logic corr_discontinuity;
  logic corr_egress_channel;
  logic [3:0] corr_clipping;
  logic [31:0] selected_corrected;
  logic [31:0] resampled_data;
  logic [63:0] resampled_timestamp;
  logic [31:0] resampled_fraction;
  logic [10:0] resampled_phase_numerator;
  logic [31:0] resampled_config_revision;
  logic [31:0] resampled_calibration_revision;
  logic [31:0] resampled_device_state_revision;
  logic [31:0] resampled_state_flags;
  logic resampled_discontinuity;
  logic resampled_valid;
  logic resampler_output_ready;
  logic s8bf_input_ready;
  logic s8bf_mode_active;
  logic s8bf_buffer_busy;
  logic s8bf_flush_partial;
  logic s8bf_end_current;
  logic signed [5:0] s8bf_applied_power;
  logic metadata_overflow;

  logic [1:0] selected_correction_clipping;
  logic signed [7:0] quantized_i;
  logic signed [7:0] quantized_q;

  wire [63:0] native_sample = {rx1_q, rx1_i, rx0_q, rx0_i};
  // Only events that invalidate the shared sampling authority enter the sample
  // clock. Each elastic branch records its own backpressure loss and marks its
  // own next accepted sample; a stalled/unused raw consumer must never reset a
  // healthy processed stream, nor may processed-path congestion poison raw.
  wire global_discontinuity = external_discontinuity | interface_error;

  neptune_sample_clock sample_time (
    .clk(sample_clk), .rst_n(rst_n), .sample_tick(sample_tick),
    .counter_set_valid(counter_set_valid), .counter_set_value(counter_set_value),
    .discontinuity_event(global_discontinuity), .current_timestamp(),
    .sample_timestamp(timestamp), .sample_discontinuity(timestamp_discontinuity),
    .epoch(timestamp_epoch)
  );

  neptune_rx_ingress raw_tap (
    .clk(sample_clk), .rst_n(rst_n), .sample_tick(sample_tick),
    .timestamp(timestamp), .timestamp_discontinuity(timestamp_discontinuity),
    .interface_error(interface_error), .channel_mask(channel_mask),
    .config_revision(config_revision), .calibration_revision(calibration_revision),
    .device_state_revision(device_state_revision), .state_flags(state_flags),
    .sample_data(native_sample), .stream_valid(raw_valid), .stream_ready(raw_ready),
    .stream_data(raw_s16), .stream_timestamp(raw_timestamp),
    .stream_config_revision(), .stream_calibration_revision(),
    .stream_device_state_revision(), .stream_state_flags(),
    .stream_channel_mask(), .stream_flags(raw_flags),
    .overflow_sticky(raw_overflow), .overflow_event(raw_overflow_event),
    .dropped_samples(raw_dropped_samples)
  );

  neptune_rx_ingress processing_tap (
    .clk(sample_clk), .rst_n(rst_n), .sample_tick(sample_tick),
    .timestamp(timestamp), .timestamp_discontinuity(timestamp_discontinuity),
    .interface_error(interface_error), .channel_mask(channel_mask),
    .config_revision(config_revision), .calibration_revision(calibration_revision),
    .device_state_revision(device_state_revision), .state_flags(state_flags),
    .sample_data(native_sample), .stream_valid(proc_valid), .stream_ready(proc_ready),
    .stream_data(proc_data), .stream_timestamp(proc_timestamp),
    .stream_config_revision(proc_config_revision),
    .stream_calibration_revision(proc_calibration_revision),
    .stream_device_state_revision(proc_device_state_revision),
    .stream_state_flags(proc_state_flags),
    .stream_channel_mask(proc_channel_mask), .stream_flags(proc_flags),
    .overflow_sticky(proc_overflow), .overflow_event(proc_overflow_event),
    .dropped_samples(egress_dropped_samples)
  );

  neptune_dual_correction_pipeline correction_pipeline (
    .clk(sample_clk), .rst_n(rst_n),
    .s_valid(proc_valid), .s_ready(proc_ready), .s_data(proc_data),
    .s_timestamp(proc_timestamp), .s_fraction_q32(32'd0),
    .s_config_revision(proc_config_revision),
    .s_calibration_revision(proc_calibration_revision),
    .s_device_state_revision(proc_device_state_revision),
    .s_state_flags(proc_state_flags),
    .s_channel_mask(proc_channel_mask), .s_flags(proc_flags),
    .s_discontinuity(proc_flags[0]), .s_egress_channel(egress_channel),
    .dc_bypass(dc_bypass),
    .rx0_dc_i(rx0_dc_i), .rx0_dc_q(rx0_dc_q),
    .rx1_dc_i(rx1_dc_i), .rx1_dc_q(rx1_dc_q),
    .iq_bypass(iq_bypass),
    .rx0_a_i(rx0_a_i), .rx0_a_q(rx0_a_q),
    .rx0_b_i(rx0_b_i), .rx0_b_q(rx0_b_q),
    .rx1_a_i(rx1_a_i), .rx1_a_q(rx1_a_q),
    .rx1_b_i(rx1_b_i), .rx1_b_q(rx1_b_q),
    .channel_cal_bypass(channel_cal_bypass),
    .rx0_gain_i(rx0_gain_i), .rx0_gain_q(rx0_gain_q),
    .rx1_gain_i(rx1_gain_i), .rx1_gain_q(rx1_gain_q),
    .m_valid(corr_valid), .m_ready(corr_ready), .m_data(corr_data),
    .m_timestamp(corr_timestamp), .m_fraction_q32(corr_fraction_q32),
    .m_config_revision(corr_config_revision),
    .m_calibration_revision(corr_calibration_revision),
    .m_device_state_revision(corr_device_state_revision),
    .m_state_flags(corr_state_flags),
    .m_channel_mask(), .m_flags(), .m_discontinuity(corr_discontinuity),
    .m_egress_channel(corr_egress_channel), .m_clipping(corr_clipping)
  );

  always_comb begin
    if (corr_egress_channel) begin
      selected_corrected = corr_data[63:32];
      selected_correction_clipping = corr_clipping[3:2];
    end else begin
      selected_corrected = corr_data[31:0];
      selected_correction_clipping = corr_clipping[1:0];
    end
  end

  assign correction_clipping_event = corr_valid && corr_ready &&
                                     (|selected_correction_clipping);

  always_ff @(posedge sample_clk) begin
    if (!rst_n)
      correction_clipping_components <= 64'd0;
    else if (correction_clipping_event)
      correction_clipping_components <= correction_clipping_components +
        selected_correction_clipping[0] + selected_correction_clipping[1];
  end

  neptune_resampler_55m egress_resampler (
    .clk(sample_clk), .rst_n(rst_n),
    .flush(resampler_flush | (corr_valid && corr_discontinuity)),
    .s_axis_tdata(selected_corrected), .s_axis_timestamp(corr_timestamp),
    .s_axis_config_revision(corr_config_revision),
    .s_axis_calibration_revision(corr_calibration_revision),
    .s_axis_device_state_revision(corr_device_state_revision),
    .s_axis_state_flags(corr_state_flags),
    .s_axis_tvalid(corr_valid), .s_axis_tready(corr_ready),
    .m_axis_tdata(resampled_data),
    .m_axis_source_timestamp(resampled_timestamp),
    .m_axis_source_fraction_q32(resampled_fraction),
    .m_axis_phase_numerator(resampled_phase_numerator),
    .m_axis_config_revision(resampled_config_revision),
    .m_axis_calibration_revision(resampled_calibration_revision),
    .m_axis_device_state_revision(resampled_device_state_revision),
    .m_axis_state_flags(resampled_state_flags),
    .m_axis_discontinuity(resampled_discontinuity),
    .m_axis_tvalid(resampled_valid), .m_axis_tready(resampler_output_ready),
    .metadata_overflow(metadata_overflow)
  );

  // Hold the selected destination while a resampler beat is stalled. Fixed to
  // S8BF changes only after that beat transfers. S8BF to fixed first closes any
  // partial block, backpressures the resampler, and waits until every buffered
  // S8BF beat has drained; a delayed normalizer result can therefore never
  // collide with or deadlock a new fixed-format beat downstream.
  always_ff @(posedge sample_clk) begin
    if (!rst_n)
      s8bf_mode_active <= s8bf_enable;
    else if (s8bf_mode_active) begin
      if (!s8bf_enable && !s8bf_buffer_busy)
        s8bf_mode_active <= 1'b0;
    end else if (s8bf_enable && (!resampled_valid || resampler_output_ready)) begin
      s8bf_mode_active <= 1'b1;
    end
  end

  assign resampler_output_ready = s8bf_mode_active ?
                                  (s8bf_enable ? s8bf_input_ready : 1'b0) :
                                  egress_ready;
  assign s8bf_flush_partial = s8bf_mode_active && !s8bf_enable;
  assign s8bf_end_current = s8bf_force_block_end;

  neptune_s8bf_buffer #(
    .BLOCK_SAMPLES(S8BF_BLOCK_SAMPLES)
  ) s8bf_quantizer (
    .clk(sample_clk), .rst_n(rst_n),
    .s_valid(resampled_valid && s8bf_mode_active && s8bf_enable),
    .s_ready(s8bf_input_ready),
    .s_i(resampled_data[15:0]), .s_q(resampled_data[31:16]),
    .s_block_end(s8bf_end_current), .s_flush_partial(s8bf_flush_partial),
    .s_normalization_strategy(s8bf_normalization_strategy),
    .s_headroom_bits(s8bf_headroom_bits),
    .s_attack_blocks(s8bf_attack_blocks),
    .s_release_blocks(s8bf_release_blocks),
    .s_source_timestamp(resampled_timestamp),
    .s_source_fraction_q32(resampled_fraction),
    .s_source_phase_numerator(resampled_phase_numerator),
    .s_discontinuity(resampled_discontinuity | metadata_overflow),
    .s_config_revision(resampled_config_revision),
    .s_calibration_revision(resampled_calibration_revision),
    .s_device_state_revision(resampled_device_state_revision),
    .s_state_flags(resampled_state_flags),
    .m_valid(s8bf_valid), .m_ready(s8bf_ready), .m_i(s8bf_i), .m_q(s8bf_q),
    .m_block_start(s8bf_block_start), .m_block_end(s8bf_block_end),
    .m_applied_power(s8bf_applied_power),
    .m_reconstruction_exponent(s8bf_reconstruction_exponent),
    .m_scale_numerator(s8bf_scale_numerator),
    .m_scale_denominator(s8bf_scale_denominator),
    .m_normalization_strategy(s8bf_applied_strategy),
    .m_headroom_bits(s8bf_applied_headroom_bits),
    .m_block_sample_count(s8bf_block_sample_count),
    .m_block_peak(s8bf_block_peak),
    .m_block_peak_q16_16(s8bf_block_peak_q16_16),
    .m_block_sum_squares(s8bf_block_sum_squares),
    .m_block_rms_q16_16(s8bf_block_rms_q16_16),
    .m_block_clipping_count(s8bf_block_clipping_count),
    .m_source_timestamp(s8bf_source_timestamp),
    .m_source_fraction_q32(s8bf_source_fraction_q32),
    .m_source_phase_numerator(s8bf_resampler_phase_numerator),
    .m_discontinuity(s8bf_discontinuity),
    .m_config_revision(s8bf_config_revision),
    .m_calibration_revision(s8bf_calibration_revision),
    .m_device_state_revision(s8bf_device_state_revision),
    .m_state_flags(s8bf_state_flags),
    .busy(s8bf_buffer_busy)
  );

  neptune_quantize_s8 quantizer (
    .sample_i(resampled_data[15:0]), .sample_q(resampled_data[31:16]),
    .right_shift(s8_right_shift), .quantized_i(quantized_i),
    .quantized_q(quantized_q), .clipping(egress_clipping)
  );
  neptune_pack_samples packer (
    .sample_i(resampled_data[15:0]), .sample_q(resampled_data[31:16]),
    .sample_i_s8(quantized_i), .sample_q_s8(quantized_q),
    .s16(egress_s16), .s12p(egress_s12p), .s8(egress_s8),
    .s12p_clipping(egress_s12p_clipping)
  );

  assign egress_valid                = resampled_valid && !s8bf_mode_active;
  assign egress_source_timestamp     = resampled_timestamp;
  assign egress_source_fraction_q32  = resampled_fraction;
  assign egress_resampler_phase_numerator = resampled_phase_numerator;
  assign egress_config_revision      = resampled_config_revision;
  assign egress_calibration_revision = resampled_calibration_revision;
  assign egress_device_state_revision = resampled_device_state_revision;
  assign egress_state_flags           = resampled_state_flags;
  assign egress_discontinuity        = resampled_discontinuity |
                                        metadata_overflow;
  assign egress_overflow_event       = proc_overflow_event |
                                        metadata_overflow;
  assign overflow_sticky             = raw_overflow | proc_overflow |
                                        metadata_overflow;
endmodule
