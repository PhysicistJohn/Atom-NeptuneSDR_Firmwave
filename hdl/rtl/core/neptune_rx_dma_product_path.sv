// SPDX-License-Identifier: MIT
// Board-independent composition of the RX product adapter and exact 128-byte
// PL-to-PS DMA slot endpoint. The future board top connects its AXI-DMAC write
// channel to m_axis_*; no Ethernet or DDR pins are invented here.
module neptune_rx_dma_product_path #(
  parameter int MAX_SAMPLES_PER_SLOT = 4096,
  parameter int MAX_PAYLOAD_BYTES = MAX_SAMPLES_PER_SLOT * 4
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               stream_enable,
  input  logic               stream_restart,
  input  logic [31:0]        stream_id,
  input  logic [31:0]        selected_sample_format,
  input  logic [31:0]        samples_per_slot,
  input  logic               source_overflow_event,
  input  logic               clear_diagnostics,

  input  logic               fixed_valid,
  output logic               fixed_ready,
  input  logic [31:0]        fixed_s16,
  input  logic [23:0]        fixed_s12p,
  input  logic [15:0]        fixed_s8,
  input  logic [1:0]         fixed_s8_clipping,
  input  logic [1:0]         fixed_s12p_clipping,
  input  logic [63:0]        fixed_timestamp,
  input  logic [10:0]        fixed_phase_numerator,
  input  logic [31:0]        fixed_config_revision,
  input  logic [31:0]        fixed_calibration_revision,
  input  logic [31:0]        fixed_device_state_revision,
  input  logic [31:0]        fixed_state_flags,
  input  logic               fixed_discontinuity,

  input  logic               s8bf_valid,
  output logic               s8bf_ready,
  input  logic signed [7:0]  s8bf_i,
  input  logic signed [7:0]  s8bf_q,
  input  logic               s8bf_block_start,
  input  logic               s8bf_block_end,
  input  logic signed [5:0]  s8bf_reconstruction_exponent,
  input  logic [31:0]        s8bf_block_sample_count,
  input  logic [31:0]        s8bf_block_rms_q16_16,
  input  logic [31:0]        s8bf_block_peak_q16_16,
  input  logic [31:0]        s8bf_block_clipping_count,
  input  logic [63:0]        s8bf_timestamp,
  input  logic [10:0]        s8bf_phase_numerator,
  input  logic [31:0]        s8bf_config_revision,
  input  logic [31:0]        s8bf_calibration_revision,
  input  logic [31:0]        s8bf_device_state_revision,
  input  logic [31:0]        s8bf_state_flags,
  input  logic               s8bf_discontinuity,

  output logic               m_axis_tvalid,
  input  logic               m_axis_tready,
  output logic [31:0]        m_axis_tdata,
  output logic [3:0]         m_axis_tkeep,
  output logic               m_axis_tlast,

  output logic [63:0]        stream_sequence,
  output logic [63:0]        accepted_samples,
  output logic [63:0]        completed_blocks,
  output logic [63:0]        source_overflow_count,
  output logic [31:0]        discontinuity_revision,
  output logic [31:0]        fifo_high_watermark,
  output logic [31:0]        descriptor_starvation_count,
  output logic               overflow_sticky,
  output logic               metadata_error_sticky,
  output logic               revision_exhausted,
  output logic               adapter_invalid_format_sticky,
  output logic               adapter_source_conflict_sticky,
  output logic               busy
);
  localparam logic [31:0] FORMAT_S16  = 32'd1;
  localparam logic [31:0] FORMAT_S12P = 32'd2;
  localparam logic [31:0] FORMAT_S8   = 32'd3;
  localparam logic [31:0] FORMAT_S8BF = 32'd4;
  logic adapter_valid;
  logic adapter_ready;
  logic [63:0] adapter_data;
  logic [31:0] adapter_packet_type;
  logic [31:0] adapter_sample_format;
  logic [31:0] adapter_channel_mask;
  logic [63:0] adapter_sample_timestamp;
  logic [31:0] adapter_config_revision;
  logic [31:0] adapter_calibration_revision;
  logic [31:0] adapter_device_state_revision;
  logic [31:0] adapter_flags;
  logic [10:0] adapter_phase_numerator;
  logic [3:0] adapter_clipping_components;
  logic [31:0] adapter_sample_peak_q16;
  logic adapter_block_start;
  logic adapter_block_end;
  logic adapter_stats_valid;
  logic signed [31:0] adapter_quantization_exponent;
  logic [31:0] adapter_block_rms_q16;
  logic [31:0] adapter_block_peak_q16;
  logic [31:0] adapter_block_clipping_count;
  logic [31:0] adapter_stats_sample_count;
  logic adapter_format_supported;

  always_comb begin
    adapter_format_supported =
      adapter_sample_format == FORMAT_S16 ||
      adapter_sample_format == FORMAT_S12P ||
      adapter_sample_format == FORMAT_S8 ||
      adapter_sample_format == FORMAT_S8BF;
  end

  neptune_rx_product_adapter adapter (
    .clk(clk), .rst_n(rst_n),
    .selected_sample_format(selected_sample_format),
    .fixed_valid(fixed_valid), .fixed_ready(fixed_ready),
    .fixed_s16(fixed_s16), .fixed_s12p(fixed_s12p), .fixed_s8(fixed_s8),
    .fixed_s8_clipping(fixed_s8_clipping),
    .fixed_s12p_clipping(fixed_s12p_clipping),
    .fixed_timestamp(fixed_timestamp),
    .fixed_phase_numerator(fixed_phase_numerator),
    .fixed_config_revision(fixed_config_revision),
    .fixed_calibration_revision(fixed_calibration_revision),
    .fixed_device_state_revision(fixed_device_state_revision),
    .fixed_state_flags(fixed_state_flags),
    .fixed_discontinuity(fixed_discontinuity),
    .s8bf_valid(s8bf_valid), .s8bf_ready(s8bf_ready),
    .s8bf_i(s8bf_i), .s8bf_q(s8bf_q),
    .s8bf_block_start(s8bf_block_start), .s8bf_block_end(s8bf_block_end),
    .s8bf_reconstruction_exponent(s8bf_reconstruction_exponent),
    .s8bf_block_sample_count(s8bf_block_sample_count),
    .s8bf_block_rms_q16_16(s8bf_block_rms_q16_16),
    .s8bf_block_peak_q16_16(s8bf_block_peak_q16_16),
    .s8bf_block_clipping_count(s8bf_block_clipping_count),
    .s8bf_timestamp(s8bf_timestamp),
    .s8bf_phase_numerator(s8bf_phase_numerator),
    .s8bf_config_revision(s8bf_config_revision),
    .s8bf_calibration_revision(s8bf_calibration_revision),
    .s8bf_device_state_revision(s8bf_device_state_revision),
    .s8bf_state_flags(s8bf_state_flags),
    .s8bf_discontinuity(s8bf_discontinuity),
    .m_valid(adapter_valid), .m_ready(adapter_ready),
    .m_data(adapter_data), .m_packet_type(adapter_packet_type),
    .m_sample_format(adapter_sample_format),
    .m_channel_mask(adapter_channel_mask),
    .m_sample_timestamp(adapter_sample_timestamp),
    .m_config_revision(adapter_config_revision),
    .m_calibration_revision(adapter_calibration_revision),
    .m_device_state_revision(adapter_device_state_revision),
    .m_flags(adapter_flags),
    .m_resampler_phase_numerator(adapter_phase_numerator),
    .m_clipping_components(adapter_clipping_components),
    .m_sample_peak_q16(adapter_sample_peak_q16),
    .m_block_start(adapter_block_start), .m_block_end(adapter_block_end),
    .m_stats_valid(adapter_stats_valid),
    .m_quantization_exponent(adapter_quantization_exponent),
    .m_block_rms_q16(adapter_block_rms_q16),
    .m_block_peak_q16(adapter_block_peak_q16),
    .m_block_clipping_count(adapter_block_clipping_count),
    .m_stats_sample_count(adapter_stats_sample_count),
    .clear_diagnostics(clear_diagnostics),
    .invalid_format_sticky(adapter_invalid_format_sticky),
    .source_conflict_sticky(adapter_source_conflict_sticky)
  );

  neptune_rx_dma_endpoint #(
    .MAX_SAMPLES_PER_SLOT(MAX_SAMPLES_PER_SLOT),
    .MAX_PAYLOAD_BYTES(MAX_PAYLOAD_BYTES)
  ) endpoint (
    .clk(clk), .rst_n(rst_n), .stream_enable(stream_enable),
    .stream_restart(stream_restart), .stream_id(stream_id),
    .packet_type(adapter_packet_type),
    .sample_format(adapter_sample_format),
    .channel_mask(adapter_channel_mask),
    // samples_per_slot is the configured physical DMA capacity. S8BF carries
    // its logical (possibly partial) count in adapter_stats_sample_count.
    .samples_per_slot(samples_per_slot),
    .s_valid(adapter_valid && adapter_format_supported),
    .s_ready(adapter_ready), .s_data(adapter_data),
    .s_sample_timestamp(adapter_sample_timestamp),
    .s_config_revision(adapter_config_revision),
    .s_calibration_revision(adapter_calibration_revision),
    .s_device_state_revision(adapter_device_state_revision),
    .s_flags(adapter_flags),
    .s_resampler_phase_numerator(adapter_phase_numerator),
    .s_clipping_components(adapter_clipping_components),
    .s_sample_peak_q16(adapter_sample_peak_q16),
    .s_block_start(adapter_block_start), .s_block_end(adapter_block_end),
    .s_stats_valid(adapter_stats_valid),
    .s_quantization_exponent(adapter_quantization_exponent),
    .s_block_rms_q16(adapter_block_rms_q16),
    .s_block_peak_q16(adapter_block_peak_q16),
    .s_block_clipping_count(adapter_block_clipping_count),
    .s_stats_sample_count(adapter_stats_sample_count),
    .source_overflow_event(source_overflow_event),
    .clear_diagnostics(clear_diagnostics),
    .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(m_axis_tready),
    .m_axis_tdata(m_axis_tdata), .m_axis_tkeep(m_axis_tkeep),
    .m_axis_tlast(m_axis_tlast), .stream_sequence(stream_sequence),
    .accepted_samples(accepted_samples),
    .completed_blocks(completed_blocks),
    .source_overflow_count(source_overflow_count),
    .discontinuity_revision(discontinuity_revision),
    .fifo_high_watermark(fifo_high_watermark),
    .descriptor_starvation_count(descriptor_starvation_count),
    .overflow_sticky(overflow_sticky),
    .metadata_error_sticky(metadata_error_sticky),
    .revision_exhausted(revision_exhausted), .busy(busy)
  );
endmodule
