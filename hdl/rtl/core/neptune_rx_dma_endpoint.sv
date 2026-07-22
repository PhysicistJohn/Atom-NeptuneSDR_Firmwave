// SPDX-License-Identifier: MIT
// Board-independent RX payload-to-DMA endpoint.
//
// Each completed AXI-Stream frame is exactly one little-endian
// neptune_stream_block_header followed immediately by its IQ payload.  The
// authoritative layout and numeric identities are in
// ps/include/neptune_stream_uapi.h.  This block deliberately builds that
// 128-byte DMA contract, not the host-facing NEDP/UDP header.
//
// s_data contains one complex sample period in canonical time-major order:
// enabled channels in ascending channel-bit order, with unused high bytes
// zero.  It connects directly to the selected neptune_rx_pipeline packing
// contact: raw_s16, egress_s16/s12p/s8, or {s8bf_q, s8bf_i}.  Whole-block
// statistics may be presented on any accepted beat with s_stats_valid; S8BF
// requires them on its first beat and requires the pipeline block markers.
module neptune_rx_dma_endpoint #(
  parameter int MAX_SAMPLES_PER_SLOT = 4096,
  parameter int MAX_PAYLOAD_BYTES = MAX_SAMPLES_PER_SLOT * 8
) (
  input  logic        clk,
  input  logic        rst_n,

  input  logic        stream_enable,
  input  logic        stream_restart,
  input  logic [31:0] stream_id,
  input  logic [31:0] packet_type,
  input  logic [31:0] sample_format,
  input  logic [31:0] channel_mask,
  input  logic [31:0] samples_per_slot,

  input  logic        s_valid,
  output logic        s_ready,
  input  logic [63:0] s_data,
  input  logic [63:0] s_sample_timestamp,
  input  logic [31:0] s_config_revision,
  input  logic [31:0] s_calibration_revision,
  input  logic [31:0] s_device_state_revision,
  input  logic [31:0] s_flags,
  input  logic [10:0] s_resampler_phase_numerator,
  input  logic [3:0]  s_clipping_components,
  input  logic [31:0] s_sample_peak_q16,
  input  logic        s_block_start,
  input  logic        s_block_end,
  input  logic        s_stats_valid,
  input  logic signed [31:0] s_quantization_exponent,
  input  logic [31:0] s_block_rms_q16,
  input  logic [31:0] s_block_peak_q16,
  input  logic [31:0] s_block_clipping_count,
  input  logic [31:0] s_stats_sample_count,

  // Pulses when the non-backpressurable ingress proves that at least one
  // sample was lost. It is distinct from ordinary AXI backpressure.
  input  logic        source_overflow_event,
  input  logic        clear_diagnostics,

  output logic        m_axis_tvalid,
  input  logic        m_axis_tready,
  output logic [31:0] m_axis_tdata,
  output logic [3:0]  m_axis_tkeep,
  output logic        m_axis_tlast,

  output logic [63:0] stream_sequence,
  output logic [63:0] accepted_samples,
  output logic [63:0] completed_blocks,
  output logic [63:0] source_overflow_count,
  output logic [31:0] discontinuity_revision,
  output logic [31:0] fifo_high_watermark,
  output logic [31:0] descriptor_starvation_count,
  output logic        overflow_sticky,
  output logic        metadata_error_sticky,
  output logic        revision_exhausted,
  output logic        busy
);
  // neptune_stream_uapi.h ABI v1 constants.
  localparam logic [31:0] BLOCK_MAGIC = 32'h4c42_534e; // LE "NSBL"
  localparam logic [31:0] BLOCK_HEADER_BYTES = 32'd128;

  localparam logic [31:0] FORMAT_S16  = 32'd1;
  localparam logic [31:0] FORMAT_S12P = 32'd2;
  localparam logic [31:0] FORMAT_S8   = 32'd3;
  localparam logic [31:0] FORMAT_S8BF = 32'd4;

  localparam logic [31:0] PACKET_RAW_IQ        = 32'd1;
  localparam logic [31:0] PACKET_CALIBRATED_IQ = 32'd2;
  localparam logic [31:0] PACKET_NORMALIZED_IQ = 32'd3;

  localparam logic [31:0] FLAG_VALID              = 32'h0000_0001;
  localparam logic [31:0] FLAG_DISCONTINUITY      = 32'h0000_0002;
  localparam logic [31:0] FLAG_OVERFLOW           = 32'h0000_0004;
  localparam logic [31:0] FLAG_INTERFACE_FAULT    = 32'h0000_0020;
  localparam logic [31:0] FLAG_DMA_FAULT          = 32'h0000_0040;
  localparam logic [31:0] FLAG_FIFO_FAULT         = 32'h0000_0080;
  localparam logic [31:0] FLAG_CLIPPED            = 32'h0000_0100;
  localparam logic [31:0] FLAG_RESTART             = 32'h0000_0010;
  localparam logic [31:0] FLAG_TIMESTAMP_RESET     = 32'h0000_1000;
  localparam logic [31:0] FLAG_V1_MASK             = 32'h0000_1fff;
  localparam logic [31:0] OVERFLOW_FLAGS =
    FLAG_DISCONTINUITY | FLAG_OVERFLOW | FLAG_FIFO_FAULT;

  logic [7:0] payload0 [0:MAX_PAYLOAD_BYTES-1];
  logic [7:0] payload1 [0:MAX_PAYLOAD_BYTES-1];
  logic [1:0] buffer_full;
  logic write_bank;
  logic read_bank;
  logic read_active;
  logic read_header;
  logic [31:0] read_word_index;

  logic [31:0] desc_flags [0:1];
  logic [31:0] desc_payload_bytes [0:1];
  logic [31:0] desc_physical_payload_bytes [0:1];
  logic [31:0] desc_stream_id [0:1];
  logic [31:0] desc_channel_mask [0:1];
  logic [31:0] desc_sample_format [0:1];
  logic [31:0] desc_sample_count [0:1];
  logic [63:0] desc_sequence [0:1];
  logic [63:0] desc_timestamp [0:1];
  logic [31:0] desc_config_revision [0:1];
  logic [31:0] desc_calibration_revision [0:1];
  logic [31:0] desc_device_state_revision [0:1];
  logic [31:0] desc_discontinuity_revision [0:1];
  logic signed [31:0] desc_quantization_exponent [0:1];
  logic [31:0] desc_block_rms_q16 [0:1];
  logic [31:0] desc_block_peak_q16 [0:1];
  logic [31:0] desc_clipping_count [0:1];
  logic [31:0] desc_packet_type [0:1];
  logic [31:0] desc_resampler_phase [0:1];
  logic [63:0] desc_output_sample_index [0:1];

  logic [31:0] write_sample_count;
  logic [31:0] write_payload_bytes;
  logic [31:0] write_flags;
  logic [31:0] write_stream_id;
  logic [31:0] write_packet_type;
  logic [31:0] write_sample_format;
  logic [31:0] write_channel_mask;
  logic [31:0] write_target_samples;
  logic [31:0] write_expected_samples;
  logic [31:0] write_physical_payload_bytes;
  logic [63:0] write_timestamp;
  logic [31:0] write_config_revision;
  logic [31:0] write_calibration_revision;
  logic [31:0] write_device_state_revision;
  logic [31:0] write_discontinuity_revision;
  logic signed [31:0] write_quantization_exponent;
  logic [31:0] write_block_rms_q16;
  logic [31:0] write_block_peak_q16;
  logic [31:0] write_clipping_count;
  logic [31:0] write_resampler_phase;
  logic [63:0] write_output_sample_index;
  logic write_stats_seen;

  logic [63:0] next_sequence;
  logic [63:0] next_output_sample_index;
  logic sequence_identity_valid;
  logic [31:0] sequence_stream_id;
  logic pending_discontinuity;
  logic [31:0] pending_flags;
  logic [31:0] pending_discontinuity_revision;
  logic starvation_active;

  logic [3:0] channels;
  logic [3:0] bytes_per_channel_sample;
  logic [4:0] payload_bytes_per_period;
  logic [63:0] requested_payload_bytes;
  logic [63:0] aligned_requested_payload_bytes;
  logic config_valid;
  logic block_identity_change;
  logic metadata_mismatch;
  logic accepted;
  logic accepted_marks_discontinuity;
  logic new_discontinuity_event;
  logic [31:0] event_discontinuity_revision;
  logic [31:0] accepted_flags;
  logic [31:0] accepted_discontinuity_revision;
  logic [2:0] clipping_increment;
  logic [31:0] next_clipping_count;
  logic [31:0] next_block_peak_q16;
  logic [31:0] selected_rms_q16;
  logic signed [31:0] selected_exponent;
  logic selected_stats_seen;
  logic incoming_block_start;
  logic [31:0] incoming_expected_samples;
  logic close_partial_boundary;
  logic close_block;
  logic [31:0] next_payload_bytes;
  logic [31:0] occupancy;
  integer lane;

  function automatic logic [31:0] header_word(
    input logic bank,
    input logic [5:0] index
  );
    begin
      case (index)
        6'd0:  header_word = BLOCK_MAGIC;
        6'd1:  header_word = BLOCK_HEADER_BYTES;
        6'd2:  header_word = desc_flags[bank];
        6'd3:  header_word = desc_payload_bytes[bank];
        6'd4:  header_word = desc_stream_id[bank];
        6'd5:  header_word = desc_channel_mask[bank];
        6'd6:  header_word = desc_sample_format[bank];
        6'd7:  header_word = desc_sample_count[bank];
        6'd8:  header_word = desc_sequence[bank][31:0];
        6'd9:  header_word = desc_sequence[bank][63:32];
        6'd10: header_word = desc_timestamp[bank][31:0];
        6'd11: header_word = desc_timestamp[bank][63:32];
        6'd12: header_word = desc_config_revision[bank];
        6'd13: header_word = desc_calibration_revision[bank];
        6'd14: header_word = desc_device_state_revision[bank];
        6'd15: header_word = desc_discontinuity_revision[bank];
        6'd16: header_word = desc_quantization_exponent[bank];
        6'd17: header_word = desc_block_rms_q16[bank];
        6'd18: header_word = desc_block_peak_q16[bank];
        6'd19: header_word = desc_clipping_count[bank];
        6'd20: header_word = desc_packet_type[bank];
        6'd21: header_word = desc_resampler_phase[bank];
        6'd22: header_word = desc_output_sample_index[bank][31:0];
        6'd23: header_word = desc_output_sample_index[bank][63:32];
        default: header_word = 32'd0;
      endcase
    end
  endfunction

  function automatic logic [2:0] popcount4(input logic [3:0] value);
    popcount4 = value[0] + value[1] + value[2] + value[3];
  endfunction

  always_comb begin
    channels = {3'd0, channel_mask[0]} + {3'd0, channel_mask[1]};
    case (sample_format)
      FORMAT_S16:  bytes_per_channel_sample = 4;
      FORMAT_S12P: bytes_per_channel_sample = 3;
      FORMAT_S8,
      FORMAT_S8BF: bytes_per_channel_sample = 2;
      default:     bytes_per_channel_sample = 0;
    endcase
    payload_bytes_per_period = channels * bytes_per_channel_sample;
    requested_payload_bytes = samples_per_slot * payload_bytes_per_period;
    aligned_requested_payload_bytes =
      (requested_payload_bytes + 64'd3) & ~64'd3;

    config_valid = stream_id != 0 && channel_mask != 0 &&
                   (channel_mask & ~32'h3) == 0 &&
                   samples_per_slot != 0 &&
                   samples_per_slot <= MAX_SAMPLES_PER_SLOT &&
                   payload_bytes_per_period != 0 &&
                   payload_bytes_per_period <= 8 &&
                   requested_payload_bytes <= MAX_PAYLOAD_BYTES &&
                   ((packet_type == PACKET_RAW_IQ &&
                     (sample_format == FORMAT_S16 ||
                      sample_format == FORMAT_S12P)) ||
                    (packet_type == PACKET_CALIBRATED_IQ &&
                     (sample_format == FORMAT_S16 ||
                      sample_format == FORMAT_S12P)) ||
                    (packet_type == PACKET_NORMALIZED_IQ &&
                     channels == 1 &&
                     (sample_format == FORMAT_S8 ||
                      sample_format == FORMAT_S8BF)));

    // Stream geometry and state revisions are logical block identity. A
    // change while a fixed-width slot is partially filled is an ordinary
    // boundary, not corruption: the old bank is closed first and the new beat
    // remains backpressured until it can start the next bank.
    block_identity_change = 1'b0;
    if (write_sample_count != 0) begin
      block_identity_change = packet_type != write_packet_type ||
                              sample_format != write_sample_format ||
                              channel_mask != write_channel_mask ||
                              samples_per_slot != write_target_samples ||
                              s_config_revision != write_config_revision ||
                              s_calibration_revision !=
                                write_calibration_revision ||
                              s_device_state_revision !=
                                write_device_state_revision;
    end

    incoming_block_start = write_sample_count == 0 || block_identity_change;
    incoming_expected_samples = sample_format == FORMAT_S8BF ?
      (incoming_block_start ? s_stats_sample_count :
                              write_expected_samples) : samples_per_slot;

    metadata_mismatch = stream_id == 0;
    if (write_sample_count != 0 && stream_id != write_stream_id)
      metadata_mismatch = 1'b1;
    // S8BF is already self-framed and must reach its validated block_end.
    // Publishing a truncated old S8BF descriptor would make its first-beat
    // statistics disagree with sample_count, so an identity change there is
    // corruption rather than an implicit boundary.
    if (write_sample_count != 0 && write_sample_format == FORMAT_S8BF &&
        block_identity_change)
      metadata_mismatch = 1'b1;
    if (packet_type == PACKET_RAW_IQ && s_calibration_revision != 0)
      metadata_mismatch = 1'b1;
    if (packet_type == PACKET_CALIBRATED_IQ &&
        s_calibration_revision == 0)
      metadata_mismatch = 1'b1;
    if (packet_type == PACKET_NORMALIZED_IQ &&
        s_resampler_phase_numerator >= 1375)
      metadata_mismatch = 1'b1;
    if (packet_type != PACKET_NORMALIZED_IQ &&
        s_resampler_phase_numerator != 0)
      metadata_mismatch = 1'b1;
    if ((s_flags & ~FLAG_V1_MASK) != 0)
      metadata_mismatch = 1'b1;
    if (sample_format == FORMAT_S8BF) begin
      if (incoming_block_start != s_block_start ||
          incoming_block_start != s_stats_valid ||
          incoming_expected_samples == 0 ||
          incoming_expected_samples > samples_per_slot ||
          (((incoming_block_start ? 32'd0 : write_sample_count) + 32'd1 ==
            incoming_expected_samples) != s_block_end) ||
          s_quantization_exponent < -32'sd31 ||
          s_quantization_exponent > 32'sd31)
        metadata_mismatch = 1'b1;
    end else if (s_stats_valid) begin
      // Whole-block statistics are currently defined only by S8BF.
      metadata_mismatch = 1'b1;
    end

    s_ready = stream_enable && !stream_restart && config_valid &&
              !buffer_full[write_bank] && !metadata_error_sticky &&
              !(s_valid && (metadata_mismatch || block_identity_change)) &&
              (!sequence_identity_valid || stream_id == sequence_stream_id);
    accepted = s_valid && s_ready;
    accepted_marks_discontinuity = accepted &&
      ((s_flags & FLAG_DISCONTINUITY) != 0);
    // A source-overflow pulse and its marked first post-gap sample may arrive
    // together. Count that as one continuity break. A pending earlier event is
    // consumed by the first accepted beat without being counted twice.
    new_discontinuity_event = source_overflow_event ||
      (accepted_marks_discontinuity && !pending_discontinuity);
    if (discontinuity_revision == 32'hffff_ffff)
      event_discontinuity_revision = 32'hffff_ffff;
    else
      event_discontinuity_revision = discontinuity_revision + 32'd1;

    accepted_flags = s_flags & FLAG_V1_MASK;
    if (pending_discontinuity)
      accepted_flags = accepted_flags | pending_flags;
    if (source_overflow_event)
      accepted_flags = accepted_flags | OVERFLOW_FLAGS;
    if ((accepted_flags &
         (FLAG_OVERFLOW | FLAG_INTERFACE_FAULT | FLAG_DMA_FAULT |
          FLAG_FIFO_FAULT | FLAG_TIMESTAMP_RESET)) != 0)
      accepted_flags = accepted_flags | FLAG_DISCONTINUITY;
    accepted_discontinuity_revision = discontinuity_revision;
    if (pending_discontinuity)
      accepted_discontinuity_revision = pending_discontinuity_revision;
    if (new_discontinuity_event)
      accepted_discontinuity_revision = event_discontinuity_revision;

    clipping_increment = popcount4(s_clipping_components);
    next_clipping_count = write_clipping_count + clipping_increment;
    if (write_sample_count == 0)
      next_clipping_count = clipping_increment;
    else if (write_stats_seen)
      next_clipping_count = write_clipping_count;
    if (s_stats_valid)
      next_clipping_count = s_block_clipping_count;

    next_block_peak_q16 = write_block_peak_q16;
    if (write_sample_count == 0)
      next_block_peak_q16 = s_sample_peak_q16;
    else if (!write_stats_seen && s_sample_peak_q16 > next_block_peak_q16)
      next_block_peak_q16 = s_sample_peak_q16;
    if (s_stats_valid)
      next_block_peak_q16 = s_block_peak_q16;

    selected_rms_q16 = write_sample_count == 0 ? 32'd0 :
                                                write_block_rms_q16;
    selected_exponent = write_sample_count == 0 ? 32'sd0 :
                                                  write_quantization_exponent;
    selected_stats_seen = write_sample_count == 0 ? 1'b0 : write_stats_seen;
    if (s_stats_valid) begin
      selected_rms_q16 = s_block_rms_q16;
      selected_exponent = s_quantization_exponent;
      selected_stats_seen = 1'b1;
    end
    close_partial_boundary = s_valid && stream_enable && !stream_restart &&
      config_valid &&
      write_sample_count != 0 && block_identity_change &&
      write_sample_format != FORMAT_S8BF &&
      !metadata_mismatch && !metadata_error_sticky &&
      (!sequence_identity_valid || stream_id == sequence_stream_id);
    close_block = accepted &&
      (sample_format == FORMAT_S8BF ? s_block_end :
                                      write_sample_count + 1 ==
                                        samples_per_slot);
    next_payload_bytes = write_payload_bytes + payload_bytes_per_period;
    if (write_sample_count == 0)
      next_payload_bytes = payload_bytes_per_period;
    occupancy = buffer_full[0] + buffer_full[1];
  end

  always_comb begin
    m_axis_tvalid = read_active;
    m_axis_tdata = 32'd0;
    m_axis_tkeep = 4'hf;
    m_axis_tlast = 1'b0;
    if (read_active && read_header) begin
      m_axis_tdata = header_word(read_bank, read_word_index[5:0]);
    end else if (read_active) begin
      for (lane = 0; lane < 4; lane = lane + 1) begin
        if (read_word_index * 4 + lane < desc_payload_bytes[read_bank]) begin
          if (read_bank)
            m_axis_tdata[lane*8 +: 8] =
              payload1[read_word_index * 4 + lane];
          else
            m_axis_tdata[lane*8 +: 8] =
              payload0[read_word_index * 4 + lane];
        end
      end
      // DMAEngine descriptors are queued at the configured maximum length.
      // Logical partial blocks retain exact payload_bytes/sample_count in the
      // header, while the physical AXI frame is zero padded through the
      // 32-bit-aligned configured capacity with every transfer byte valid.
      m_axis_tlast = read_word_index * 4 + 4 >=
                     desc_physical_payload_bytes[read_bank];
    end
    busy = write_sample_count != 0 || buffer_full != 0 || read_active;
  end

  initial begin
    if (MAX_SAMPLES_PER_SLOT <= 0 || MAX_PAYLOAD_BYTES <= 0)
      $fatal(1, "DMA endpoint buffer parameters must be positive");
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      buffer_full                       <= 2'b00;
      write_bank                        <= 1'b0;
      read_bank                         <= 1'b0;
      read_active                       <= 1'b0;
      read_header                       <= 1'b1;
      read_word_index                   <= 32'd0;
      write_sample_count                <= 32'd0;
      write_payload_bytes               <= 32'd0;
      write_flags                       <= 32'd0;
      write_stream_id                   <= 32'd0;
      write_packet_type                 <= 32'd0;
      write_sample_format               <= 32'd0;
      write_channel_mask                <= 32'd0;
      write_target_samples              <= 32'd0;
      write_expected_samples            <= 32'd0;
      write_physical_payload_bytes      <= 32'd0;
      write_timestamp                   <= 64'd0;
      write_config_revision             <= 32'd0;
      write_calibration_revision        <= 32'd0;
      write_device_state_revision       <= 32'd0;
      write_discontinuity_revision      <= 32'd0;
      write_quantization_exponent       <= 32'sd0;
      write_block_rms_q16               <= 32'd0;
      write_block_peak_q16              <= 32'd0;
      write_clipping_count              <= 32'd0;
      write_resampler_phase             <= 32'd0;
      write_output_sample_index         <= 64'd0;
      write_stats_seen                  <= 1'b0;
      next_sequence                     <= 64'd0;
      next_output_sample_index          <= 64'd0;
      sequence_identity_valid           <= 1'b0;
      sequence_stream_id                <= 32'd0;
      pending_discontinuity             <= 1'b0;
      pending_flags                     <= 32'd0;
      pending_discontinuity_revision    <= 32'd0;
      stream_sequence                   <= 64'd0;
      accepted_samples                  <= 64'd0;
      completed_blocks                  <= 64'd0;
      source_overflow_count             <= 64'd0;
      discontinuity_revision            <= 32'd0;
      fifo_high_watermark               <= 32'd0;
      descriptor_starvation_count       <= 32'd0;
      starvation_active                 <= 1'b0;
      overflow_sticky                   <= 1'b0;
      metadata_error_sticky             <= 1'b0;
      revision_exhausted                <= 1'b0;
      desc_flags[0]                     <= 32'd0;
      desc_flags[1]                     <= 32'd0;
      desc_payload_bytes[0]             <= 32'd0;
      desc_payload_bytes[1]             <= 32'd0;
      desc_physical_payload_bytes[0]    <= 32'd0;
      desc_physical_payload_bytes[1]    <= 32'd0;
      desc_stream_id[0]                 <= 32'd0;
      desc_stream_id[1]                 <= 32'd0;
      desc_channel_mask[0]              <= 32'd0;
      desc_channel_mask[1]              <= 32'd0;
      desc_sample_format[0]             <= 32'd0;
      desc_sample_format[1]             <= 32'd0;
      desc_sample_count[0]              <= 32'd0;
      desc_sample_count[1]              <= 32'd0;
      desc_sequence[0]                  <= 64'd0;
      desc_sequence[1]                  <= 64'd0;
      desc_timestamp[0]                 <= 64'd0;
      desc_timestamp[1]                 <= 64'd0;
      desc_config_revision[0]           <= 32'd0;
      desc_config_revision[1]           <= 32'd0;
      desc_calibration_revision[0]      <= 32'd0;
      desc_calibration_revision[1]      <= 32'd0;
      desc_device_state_revision[0]     <= 32'd0;
      desc_device_state_revision[1]     <= 32'd0;
      desc_discontinuity_revision[0]    <= 32'd0;
      desc_discontinuity_revision[1]    <= 32'd0;
      desc_quantization_exponent[0]     <= 32'sd0;
      desc_quantization_exponent[1]     <= 32'sd0;
      desc_block_rms_q16[0]             <= 32'd0;
      desc_block_rms_q16[1]             <= 32'd0;
      desc_block_peak_q16[0]            <= 32'd0;
      desc_block_peak_q16[1]            <= 32'd0;
      desc_clipping_count[0]            <= 32'd0;
      desc_clipping_count[1]            <= 32'd0;
      desc_packet_type[0]               <= 32'd0;
      desc_packet_type[1]               <= 32'd0;
      desc_resampler_phase[0]           <= 32'd0;
      desc_resampler_phase[1]           <= 32'd0;
      desc_output_sample_index[0]       <= 64'd0;
      desc_output_sample_index[1]       <= 64'd0;
    end else begin
      if (clear_diagnostics) begin
        overflow_sticky             <= 1'b0;
        metadata_error_sticky       <= 1'b0;
        source_overflow_count       <= 64'd0;
        descriptor_starvation_count <= 32'd0;
        fifo_high_watermark         <= occupancy;
      end

      if (occupancy > fifo_high_watermark)
        fifo_high_watermark <= occupancy;

      if (s_valid && !s_ready && buffer_full[write_bank]) begin
        if (!starvation_active && descriptor_starvation_count !=
                                  32'hffff_ffff)
          descriptor_starvation_count <=
            descriptor_starvation_count + 32'd1;
        starvation_active <= 1'b1;
      end else begin
        starvation_active <= 1'b0;
      end

      if (s_valid && stream_enable &&
          (!config_valid || metadata_mismatch ||
           (sequence_identity_valid && stream_id != sequence_stream_id)))
        metadata_error_sticky <= 1'b1;

      if (stream_restart) begin
        if (write_sample_count != 0 || buffer_full != 0 || read_active) begin
          metadata_error_sticky <= 1'b1;
        end else begin
          next_sequence            <= 64'd0;
          stream_sequence          <= 64'd0;
          next_output_sample_index <= 64'd0;
          sequence_identity_valid  <= 1'b0;
          if (discontinuity_revision == 32'hffff_ffff) begin
            revision_exhausted    <= 1'b1;
            metadata_error_sticky <= 1'b1;
          end else begin
            discontinuity_revision         <=
              discontinuity_revision + 32'd1;
            pending_discontinuity          <= 1'b1;
            pending_flags                  <=
              FLAG_DISCONTINUITY | FLAG_RESTART;
            pending_discontinuity_revision <=
              discontinuity_revision + 32'd1;
          end
        end
      end

      if (new_discontinuity_event) begin
        if (discontinuity_revision == 32'hffff_ffff) begin
          revision_exhausted    <= 1'b1;
          metadata_error_sticky <= 1'b1;
        end else begin
          discontinuity_revision <= event_discontinuity_revision;
        end
      end

      if (source_overflow_event) begin
        overflow_sticky <= 1'b1;
        if (source_overflow_count != 64'hffff_ffff_ffff_ffff)
          source_overflow_count <= source_overflow_count + 64'd1;
        if (!accepted) begin
          pending_discontinuity          <= 1'b1;
          pending_flags                  <= pending_flags | OVERFLOW_FLAGS;
          pending_discontinuity_revision <= event_discontinuity_revision;
          if (write_sample_count != 0) begin
            write_flags <= write_flags | OVERFLOW_FLAGS;
            write_discontinuity_revision <= event_discontinuity_revision;
          end
        end
      end

      if (close_partial_boundary) begin
        buffer_full[write_bank]                    <= 1'b1;
        desc_flags[write_bank]                     <= FLAG_VALID |
          write_flags |
          (source_overflow_event ? OVERFLOW_FLAGS : 32'd0) |
          (write_clipping_count != 0 ? FLAG_CLIPPED : 32'd0);
        desc_payload_bytes[write_bank]             <= write_payload_bytes;
        desc_physical_payload_bytes[write_bank]    <=
          write_physical_payload_bytes;
        desc_stream_id[write_bank]                 <= write_stream_id;
        desc_channel_mask[write_bank]              <= write_channel_mask;
        desc_sample_format[write_bank]             <= write_sample_format;
        desc_sample_count[write_bank]              <= write_sample_count;
        desc_sequence[write_bank]                  <= next_sequence;
        desc_timestamp[write_bank]                 <= write_timestamp;
        desc_config_revision[write_bank]           <= write_config_revision;
        desc_calibration_revision[write_bank]      <=
          write_calibration_revision;
        desc_device_state_revision[write_bank]     <=
          write_device_state_revision;
        desc_discontinuity_revision[write_bank]    <=
          source_overflow_event ? event_discontinuity_revision :
                                  write_discontinuity_revision;
        desc_quantization_exponent[write_bank]     <=
          write_sample_format == FORMAT_S8BF ?
            write_quantization_exponent : 32'sd0;
        desc_block_rms_q16[write_bank]             <= write_block_rms_q16;
        desc_block_peak_q16[write_bank]            <= write_block_peak_q16;
        desc_clipping_count[write_bank]            <= write_clipping_count;
        desc_packet_type[write_bank]               <= write_packet_type;
        desc_resampler_phase[write_bank]           <= write_resampler_phase;
        desc_output_sample_index[write_bank]       <=
          write_output_sample_index;
        write_bank                                 <= !write_bank;
        write_sample_count                         <= 32'd0;
        write_payload_bytes                        <= 32'd0;
        write_target_samples                       <= 32'd0;
        write_expected_samples                     <= 32'd0;
        write_physical_payload_bytes               <= 32'd0;
        write_flags                                <= 32'd0;
        write_clipping_count                       <= 32'd0;
        write_block_rms_q16                        <= 32'd0;
        write_block_peak_q16                       <= 32'd0;
        write_quantization_exponent                <= 32'sd0;
        write_stats_seen                           <= 1'b0;
        next_sequence                              <= next_sequence + 64'd1;
        stream_sequence                            <= next_sequence + 64'd1;
      end

      if (accepted) begin
        if (pending_discontinuity) begin
          pending_discontinuity <= 1'b0;
          pending_flags         <= 32'd0;
        end
        for (lane = 0; lane < 8; lane = lane + 1) begin
          if (lane < payload_bytes_per_period) begin
            if (write_bank)
              payload1[write_payload_bytes + lane] <=
                s_data[lane*8 +: 8];
            else
              payload0[write_payload_bytes + lane] <=
                s_data[lane*8 +: 8];
          end
        end

        accepted_samples         <= accepted_samples + 64'd1;
        next_output_sample_index <= next_output_sample_index + 64'd1;
        write_sample_count       <= write_sample_count + 32'd1;
        write_payload_bytes      <= next_payload_bytes;
        write_flags              <= write_sample_count == 0 ?
                                    accepted_flags :
                                    write_flags | accepted_flags;
        write_discontinuity_revision <= accepted_discontinuity_revision;
        write_block_rms_q16      <= selected_rms_q16;
        write_block_peak_q16     <= next_block_peak_q16;
        write_clipping_count     <= next_clipping_count;
        write_quantization_exponent <= selected_exponent;
        write_stats_seen         <= selected_stats_seen;

        if (write_sample_count == 0) begin
          write_stream_id              <= stream_id;
          write_packet_type            <= packet_type;
          write_sample_format          <= sample_format;
          write_channel_mask           <= channel_mask;
          write_target_samples         <= samples_per_slot;
          write_expected_samples       <= sample_format == FORMAT_S8BF ?
                                            s_stats_sample_count :
                                            samples_per_slot;
          write_physical_payload_bytes <=
            aligned_requested_payload_bytes[31:0];
          write_timestamp              <= s_sample_timestamp;
          write_config_revision        <= s_config_revision;
          write_calibration_revision   <= s_calibration_revision;
          write_device_state_revision  <= s_device_state_revision;
          write_resampler_phase        <= s_resampler_phase_numerator;
          write_output_sample_index    <= next_output_sample_index;
          if (!sequence_identity_valid) begin
            sequence_identity_valid <= 1'b1;
            sequence_stream_id      <= stream_id;
          end
        end

        if (close_block) begin
          buffer_full[write_bank] <= 1'b1;
          desc_flags[write_bank] <= FLAG_VALID |
            (write_sample_count == 0 ? accepted_flags :
                                       write_flags | accepted_flags) |
            (next_clipping_count != 0 ? FLAG_CLIPPED : 32'd0);
          desc_payload_bytes[write_bank]          <= next_payload_bytes;
          desc_physical_payload_bytes[write_bank] <=
            write_sample_count == 0 ?
              aligned_requested_payload_bytes[31:0] :
              write_physical_payload_bytes;
          desc_stream_id[write_bank]              <=
            write_sample_count == 0 ? stream_id : write_stream_id;
          desc_channel_mask[write_bank]           <=
            write_sample_count == 0 ? channel_mask : write_channel_mask;
          desc_sample_format[write_bank]           <=
            write_sample_count == 0 ? sample_format : write_sample_format;
          desc_sample_count[write_bank]            <=
            write_sample_count + 32'd1;
          desc_sequence[write_bank]                <= next_sequence;
          desc_timestamp[write_bank]               <=
            write_sample_count == 0 ? s_sample_timestamp : write_timestamp;
          desc_config_revision[write_bank]         <=
            write_sample_count == 0 ? s_config_revision :
                                      write_config_revision;
          desc_calibration_revision[write_bank]    <=
            write_sample_count == 0 ? s_calibration_revision :
                                      write_calibration_revision;
          desc_device_state_revision[write_bank]   <=
            write_sample_count == 0 ? s_device_state_revision :
                                      write_device_state_revision;
          desc_discontinuity_revision[write_bank]  <=
            accepted_discontinuity_revision;
          desc_quantization_exponent[write_bank]   <=
            sample_format == FORMAT_S8BF ? selected_exponent : 32'sd0;
          desc_block_rms_q16[write_bank]           <= selected_rms_q16;
          desc_block_peak_q16[write_bank]          <= next_block_peak_q16;
          desc_clipping_count[write_bank]          <= next_clipping_count;
          desc_packet_type[write_bank]             <=
            write_sample_count == 0 ? packet_type : write_packet_type;
          desc_resampler_phase[write_bank]         <=
            write_sample_count == 0 ? s_resampler_phase_numerator :
                                      write_resampler_phase;
          desc_output_sample_index[write_bank]     <=
            write_sample_count == 0 ? next_output_sample_index :
                                      write_output_sample_index;
          write_bank                               <= !write_bank;
          write_sample_count                       <= 32'd0;
          write_payload_bytes                      <= 32'd0;
          write_target_samples                     <= 32'd0;
          write_expected_samples                   <= 32'd0;
          write_physical_payload_bytes             <= 32'd0;
          write_flags                              <= 32'd0;
          write_clipping_count                     <= 32'd0;
          write_block_rms_q16                      <= 32'd0;
          write_block_peak_q16                     <= 32'd0;
          write_quantization_exponent              <= 32'sd0;
          write_stats_seen                         <= 1'b0;
          next_sequence                            <= next_sequence + 64'd1;
          stream_sequence                          <= next_sequence + 64'd1;
        end
      end

      if (!read_active) begin
        if (buffer_full[read_bank]) begin
          read_active     <= 1'b1;
          read_header     <= 1'b1;
          read_word_index <= 32'd0;
        end
      end else if (m_axis_tready) begin
        if (read_header) begin
          if (read_word_index == 31) begin
            read_header     <= 1'b0;
            read_word_index <= 32'd0;
          end else begin
            read_word_index <= read_word_index + 32'd1;
          end
        end else if (m_axis_tlast) begin
          buffer_full[read_bank] <= 1'b0;
          read_bank              <= !read_bank;
          read_active            <= 1'b0;
          read_header            <= 1'b1;
          read_word_index        <= 32'd0;
          completed_blocks       <= completed_blocks + 64'd1;
        end else begin
          read_word_index <= read_word_index + 32'd1;
        end
      end
    end
  end
endmodule
