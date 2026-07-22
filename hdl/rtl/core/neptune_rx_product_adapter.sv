// SPDX-License-Identifier: MIT
// Elastic metadata/payload seam between neptune_rx_pipeline and the DMA-slot
// endpoint. One registered beat snapshots the selected format and all state so
// a control update cannot mutate a payload that is held by DMA backpressure.
module neptune_rx_product_adapter (
  input  logic               clk,
  input  logic               rst_n,
  input  logic [31:0]        selected_sample_format,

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

  output logic               m_valid,
  input  logic               m_ready,
  output logic [63:0]        m_data,
  output logic [31:0]        m_packet_type,
  output logic [31:0]        m_sample_format,
  output logic [31:0]        m_channel_mask,
  output logic [63:0]        m_sample_timestamp,
  output logic [31:0]        m_config_revision,
  output logic [31:0]        m_calibration_revision,
  output logic [31:0]        m_device_state_revision,
  output logic [31:0]        m_flags,
  output logic [10:0]        m_resampler_phase_numerator,
  output logic [3:0]         m_clipping_components,
  output logic [31:0]        m_sample_peak_q16,
  output logic               m_block_start,
  output logic               m_block_end,
  output logic               m_stats_valid,
  output logic signed [31:0] m_quantization_exponent,
  output logic [31:0]        m_block_rms_q16,
  output logic [31:0]        m_block_peak_q16,
  output logic [31:0]        m_block_clipping_count,
  output logic [31:0]        m_stats_sample_count,

  input  logic               clear_diagnostics,
  output logic               invalid_format_sticky,
  output logic               source_conflict_sticky
);
  localparam logic [31:0] FORMAT_S16  = 32'd1;
  localparam logic [31:0] FORMAT_S12P = 32'd2;
  localparam logic [31:0] FORMAT_S8   = 32'd3;
  localparam logic [31:0] FORMAT_S8BF = 32'd4;
  localparam logic [31:0] PACKET_CALIBRATED_IQ = 32'd2;
  localparam logic [31:0] PACKET_NORMALIZED_IQ = 32'd3;
  localparam logic [31:0] FLAG_DISCONTINUITY = 32'h0000_0002;

  logic output_slot_ready;
  logic fixed_selected_live;
  logic fixed_selected;
  logic s8bf_selected;
  logic format_supported;
  logic selected_valid;
  logic source_conflict;
  logic select_s8bf_source;
  logic fixed_format_locked;
  logic [31:0] fixed_format_snapshot;
  logic [31:0] fixed_effective_format;
  logic [31:0] selected_sample_format_q;
  logic fixed_selected_previous;
  logic selected_history_valid;
  logic signed [15:0] fixed_i;
  logic signed [15:0] fixed_q;
  logic [15:0] fixed_abs_i;
  logic [15:0] fixed_abs_q;
  logic [15:0] fixed_peak;

  function automatic logic [15:0] abs16(input logic signed [15:0] value);
    begin
      abs16 = value[15] ? (~value + 16'd1) : value;
    end
  endfunction

  always_comb begin
    output_slot_ready = !m_valid || m_ready;
    fixed_selected_live = selected_sample_format == FORMAT_S16 ||
                          selected_sample_format == FORMAT_S12P ||
                          selected_sample_format == FORMAT_S8;
    fixed_selected_previous = selected_sample_format_q == FORMAT_S16 ||
                              selected_sample_format_q == FORMAT_S12P ||
                              selected_sample_format_q == FORMAT_S8;
    if (fixed_format_locked)
      fixed_effective_format = fixed_format_snapshot;
    else if (fixed_valid && selected_history_valid &&
             fixed_selected_previous &&
             selected_sample_format == FORMAT_S8BF)
      fixed_effective_format = selected_sample_format_q;
    else
      fixed_effective_format = selected_sample_format;
    fixed_selected = fixed_effective_format == FORMAT_S16 ||
                     fixed_effective_format == FORMAT_S12P ||
                     fixed_effective_format == FORMAT_S8;
    s8bf_selected = selected_sample_format == FORMAT_S8BF;
    format_supported = fixed_selected_live || s8bf_selected ||
                       fixed_format_locked;
    source_conflict = fixed_valid && s8bf_valid;
    // A completed S8BF block may emerge long after collection closes. Give that
    // self-describing source deterministic drain priority even if control has
    // already requested a fixed format. The conflict remains sticky/observable,
    // but it cannot wedge both ready signals forever.
    select_s8bf_source = s8bf_valid && format_supported;
    fixed_ready = output_slot_ready && fixed_selected && !s8bf_valid;
    s8bf_ready = output_slot_ready &&
                 (s8bf_selected || fixed_selected_live ||
                  fixed_format_locked);
    selected_valid = (select_s8bf_source && s8bf_valid) ||
                     (fixed_selected && fixed_valid && !s8bf_valid);
    fixed_i = fixed_s16[15:0];
    fixed_q = fixed_s16[31:16];
    fixed_abs_i = abs16(fixed_i);
    fixed_abs_q = abs16(fixed_q);
    fixed_peak = fixed_abs_i > fixed_abs_q ? fixed_abs_i : fixed_abs_q;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      m_valid                       <= 1'b0;
      m_data                        <= 64'd0;
      m_packet_type                 <= 32'd0;
      m_sample_format               <= 32'd0;
      m_channel_mask                <= 32'd0;
      m_sample_timestamp            <= 64'd0;
      m_config_revision             <= 32'd0;
      m_calibration_revision        <= 32'd0;
      m_device_state_revision       <= 32'd0;
      m_flags                       <= 32'd0;
      m_resampler_phase_numerator   <= 11'd0;
      m_clipping_components         <= 4'd0;
      m_sample_peak_q16             <= 32'd0;
      m_block_start                 <= 1'b0;
      m_block_end                   <= 1'b0;
      m_stats_valid                 <= 1'b0;
      m_quantization_exponent       <= 32'sd0;
      m_block_rms_q16               <= 32'd0;
      m_block_peak_q16              <= 32'd0;
      m_block_clipping_count        <= 32'd0;
      m_stats_sample_count          <= 32'd0;
      invalid_format_sticky         <= 1'b0;
      source_conflict_sticky        <= 1'b0;
      fixed_format_locked           <= 1'b0;
      fixed_format_snapshot         <= FORMAT_S16;
      selected_sample_format_q      <= FORMAT_S16;
      selected_history_valid        <= 1'b0;
    end else begin
      selected_sample_format_q <= selected_sample_format;
      selected_history_valid   <= 1'b1;
      // The fixed producer exposes all three fixed-width encodings but not a
      // separate format sideband.  Once it presents a beat while the elastic
      // output is blocked, retain the then-active format until that exact beat
      // transfers.  A later control-plane switch to S8BF therefore cannot
      // strand an already-present fixed beat.
      if (fixed_format_locked) begin
        if (!fixed_valid || fixed_ready)
          fixed_format_locked <= 1'b0;
      end else if (fixed_valid && fixed_selected && !fixed_ready) begin
        fixed_format_locked   <= 1'b1;
        fixed_format_snapshot <= fixed_effective_format;
      end

      if (clear_diagnostics) begin
        invalid_format_sticky  <= 1'b0;
        source_conflict_sticky <= 1'b0;
      end
      if ((fixed_valid || s8bf_valid) && !format_supported)
        invalid_format_sticky <= 1'b1;
      if (source_conflict)
        source_conflict_sticky <= 1'b1;

      if (output_slot_ready) begin
        m_valid <= selected_valid;
        if (selected_valid && select_s8bf_source) begin
          m_data                      <= {48'd0, s8bf_q, s8bf_i};
          m_packet_type               <= PACKET_NORMALIZED_IQ;
          m_sample_format             <= FORMAT_S8BF;
          m_channel_mask              <= 32'd1;
          m_sample_timestamp          <= s8bf_timestamp;
          m_config_revision           <= s8bf_config_revision;
          m_calibration_revision      <= s8bf_calibration_revision;
          m_device_state_revision     <= s8bf_device_state_revision;
          m_flags                     <= s8bf_state_flags |
                                         (s8bf_discontinuity ?
                                          FLAG_DISCONTINUITY : 32'd0);
          m_resampler_phase_numerator <= s8bf_phase_numerator;
          m_clipping_components       <= 4'd0;
          m_sample_peak_q16           <= s8bf_block_peak_q16_16;
          m_block_start               <= s8bf_block_start;
          m_block_end                 <= s8bf_block_end;
          m_stats_valid               <= s8bf_block_start;
          m_quantization_exponent     <=
            {{26{s8bf_reconstruction_exponent[5]}},
             s8bf_reconstruction_exponent};
          m_block_rms_q16             <= s8bf_block_rms_q16_16;
          m_block_peak_q16            <= s8bf_block_peak_q16_16;
          m_block_clipping_count      <= s8bf_block_clipping_count;
          m_stats_sample_count        <= s8bf_block_sample_count;
        end else if (selected_valid) begin
          case (fixed_effective_format)
            FORMAT_S16:  m_data <= {32'd0, fixed_s16};
            FORMAT_S12P: m_data <= {40'd0, fixed_s12p};
            default:     m_data <= {48'd0, fixed_s8};
          endcase
          m_packet_type               <= fixed_effective_format == FORMAT_S8 ?
                                         PACKET_NORMALIZED_IQ :
                                         PACKET_CALIBRATED_IQ;
          m_sample_format             <= fixed_effective_format;
          m_channel_mask              <= 32'd1;
          m_sample_timestamp          <= fixed_timestamp;
          m_config_revision           <= fixed_config_revision;
          m_calibration_revision      <= fixed_calibration_revision;
          m_device_state_revision     <= fixed_device_state_revision;
          m_flags                     <= fixed_state_flags |
                                         (fixed_discontinuity ?
                                          FLAG_DISCONTINUITY : 32'd0);
          m_resampler_phase_numerator <= fixed_phase_numerator;
          if (fixed_effective_format == FORMAT_S12P)
            m_clipping_components <= {2'd0, fixed_s12p_clipping};
          else if (fixed_effective_format == FORMAT_S8)
            m_clipping_components <= {2'd0, fixed_s8_clipping};
          else
            m_clipping_components <= 4'd0;
          m_sample_peak_q16        <= {fixed_peak, 16'd0};
          m_block_start            <= 1'b0;
          m_block_end              <= 1'b0;
          m_stats_valid            <= 1'b0;
          m_quantization_exponent  <= 32'sd0;
          m_block_rms_q16          <= 32'd0;
          m_block_peak_q16         <= 32'd0;
          m_block_clipping_count   <= 32'd0;
          m_stats_sample_count     <= 32'd0;
        end
      end
    end
  end
endmodule
