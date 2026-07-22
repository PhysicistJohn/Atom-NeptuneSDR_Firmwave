// SPDX-License-Identifier: MIT
// Board-independent AXI-stream controller around a generated Xilinx FFT v9.1
// core. One complex S16 channel is transformed per instance. Multiple channels
// use independent instances so their sample identity is never conflated.
//
// The frame timestamp is always the timestamp of the first accepted time-domain
// sample. Configuration, calibration, and product revisions are captured with
// that same sample and held for every output bin. Supported output encodings
// match Neptune Edge v1: 1=COMPLEX_I16 and 2=POWER_U32.
module neptune_fft_product_engine #(
  parameter int DESCRIPTOR_DEPTH = 4
) (
  input  logic        aclk,
  input  logic        aresetn,
  input  logic        flush,
  input  logic        clear_diagnostics,

  input  logic [12:0] cfg_fft_size,
  input  logic [7:0]  cfg_encoding,
  input  logic [31:0] cfg_product_revision,

  input  logic        s_axis_tvalid,
  output logic        s_axis_tready,
  input  logic [31:0] s_axis_tdata,
  input  logic        s_axis_tlast,
  input  logic [63:0] s_axis_sample_timestamp,
  input  logic [31:0] s_axis_configuration_revision,
  input  logic [31:0] s_axis_calibration_revision,
  input  logic        s_axis_discontinuity,

  output logic        m_axis_tvalid,
  input  logic        m_axis_tready,
  output logic [31:0] m_axis_tdata,
  output logic        m_axis_tlast,
  output logic        m_axis_frame_start,
  output logic [63:0] m_axis_frame_timestamp,
  output logic [12:0] m_axis_fft_size,
  output logic [7:0]  m_axis_encoding,
  output logic [31:0] m_axis_configuration_revision,
  output logic [31:0] m_axis_calibration_revision,
  output logic [31:0] m_axis_product_revision,
  output logic        m_axis_discontinuity,
  output logic signed [15:0] m_axis_block_exponent,
  output logic [31:0] m_axis_frame_overflow_count,
  output logic        m_axis_frame_error,
  output logic        m_axis_arithmetic_overflow,

  // The seven Xilinx/event sources are reported as a pulse mask and retained
  // in a sticky mask plus independent modulo-2^64 counters. Pulse bit order
  // is documented in docs/FFT_PRODUCT_ENGINE.md.
  output logic [6:0]  event_pulse,
  output logic [6:0]  event_sticky,
  output logic [63:0] event_frame_started_count,
  output logic [63:0] event_tlast_unexpected_count,
  output logic [63:0] event_tlast_missing_count,
  output logic [63:0] event_arithmetic_overflow_count,
  output logic [63:0] event_status_halt_count,
  output logic [63:0] event_input_halt_count,
  output logic [63:0] event_output_halt_count,

  output logic [63:0] accepted_input_samples,
  output logic [63:0] emitted_output_bins,
  output logic [63:0] completed_frames,
  output logic [63:0] configuration_error_count,
  output logic [63:0] frame_error_count,
  output logic [63:0] input_backpressure_cycles,
  output logic [63:0] output_backpressure_cycles,
  output logic [31:0] descriptor_high_watermark,
  output logic        configuration_error_sticky,
  output logic        frame_error_sticky,
  output logic        busy
);
  localparam int PTR_WIDTH = DESCRIPTOR_DEPTH <= 2 ? 1 : $clog2(DESCRIPTOR_DEPTH);
  localparam int COUNT_WIDTH = $clog2(DESCRIPTOR_DEPTH + 1);
  localparam logic [7:0] ENCODING_COMPLEX_I16 = 8'd1;
  localparam logic [7:0] ENCODING_POWER_U32 = 8'd2;

  logic [63:0] desc_timestamp [0:DESCRIPTOR_DEPTH-1];
  logic [31:0] desc_configuration_revision [0:DESCRIPTOR_DEPTH-1];
  logic [31:0] desc_calibration_revision [0:DESCRIPTOR_DEPTH-1];
  logic [31:0] desc_product_revision [0:DESCRIPTOR_DEPTH-1];
  logic [12:0] desc_fft_size [0:DESCRIPTOR_DEPTH-1];
  logic [7:0]  desc_encoding [0:DESCRIPTOR_DEPTH-1];
  logic        desc_discontinuity [0:DESCRIPTOR_DEPTH-1];
  logic        desc_frame_error [0:DESCRIPTOR_DEPTH-1];
  logic [31:0] desc_overflow_count [0:DESCRIPTOR_DEPTH-1];

  logic [PTR_WIDTH-1:0] desc_write_ptr;
  logic [PTR_WIDTH-1:0] desc_read_ptr;
  logic [PTR_WIDTH-1:0] input_desc_ptr;
  logic [COUNT_WIDTH-1:0] descriptor_count;

  logic        frame_active;
  logic        config_sent;
  logic [12:0] input_index;
  logic [12:0] active_fft_size;
  logic [7:0]  active_encoding;
  logic [31:0] active_product_revision;
  logic [31:0] active_configuration_revision;
  logic [31:0] active_calibration_revision;

  logic        input_hold_valid;
  logic [31:0] input_hold_data;
  logic        input_hold_last;
  logic        input_hold_discontinuity;

  logic [12:0] core_output_index;
  logic [7:0]  output_block_exponent;
  logic        output_block_exponent_valid;
  logic        product_valid;
  logic [31:0] product_data;
  logic        product_last;
  logic        product_frame_start;
  logic [7:0]  product_block_exponent;
  logic        product_frame_error;
  logic        invalid_request_seen;

  logic [15:0] core_config_data;
  logic        core_config_valid;
  logic        core_config_ready;
  logic [31:0] core_input_data;
  logic        core_input_valid;
  logic        core_input_ready;
  logic        core_input_last;
  logic [31:0] core_output_data;
  logic [7:0]  core_output_user;
  logic        core_output_valid;
  logic        core_output_ready;
  logic        core_output_last;
  logic [7:0]  core_status_data;
  logic        core_status_valid;
  logic        core_status_ready;
  logic        core_event_frame_started;
  logic        core_event_tlast_unexpected;
  logic        core_event_tlast_missing;
  logic        core_event_status_halt;
  logic        core_event_input_halt;
  logic        core_event_output_halt;

  logic        configuration_valid;
  logic [3:0]  fft_log2;
  logic        source_capture;
  logic        core_config_transfer;
  logic        core_input_transfer;
  logic        core_output_transfer;
  logic        product_transfer;
  logic        descriptor_push;
  logic        descriptor_pop;
  logic        expected_input_last;
  logic        expected_output_last;
  logic        input_last_mismatch;
  logic        output_last_mismatch;
  logic        input_metadata_mismatch;
  logic        exponent_mismatch;
  logic [31:0] power_i;
  logic [31:0] power_q;
  logic [32:0] power_sum;
  logic [31:0] next_descriptor_occupancy;
  logic core_aresetn;
  integer descriptor_index;

  function automatic logic [63:0] increment64(input logic [63:0] value);
    increment64 = value + 64'd1;
  endfunction

  function automatic logic [PTR_WIDTH-1:0] increment_ptr(
    input logic [PTR_WIDTH-1:0] value
  );
    if (value == DESCRIPTOR_DEPTH - 1)
      increment_ptr = '0;
    else
      increment_ptr = value + 1'b1;
  endfunction

  always_comb begin
    case (cfg_fft_size)
      13'd256:  begin configuration_valid = 1'b1; fft_log2 = 4'd8;  end
      13'd512:  begin configuration_valid = 1'b1; fft_log2 = 4'd9;  end
      13'd1024: begin configuration_valid = 1'b1; fft_log2 = 4'd10; end
      13'd2048: begin configuration_valid = 1'b1; fft_log2 = 4'd11; end
      13'd4096: begin configuration_valid = 1'b1; fft_log2 = 4'd12; end
      default:  begin configuration_valid = 1'b0; fft_log2 = 4'd0;  end
    endcase
    configuration_valid = configuration_valid &&
      (cfg_encoding == ENCODING_COMPLEX_I16 ||
       cfg_encoding == ENCODING_POWER_U32) && cfg_product_revision != 0;
  end

  assign core_aresetn = aresetn && !flush;
  // Xilinx FFT v9.1 single-channel config layout: NFFT in [4:0] and
  // FWD_INV in bit 8. BFP has no SCALE_SCH field.
  assign core_config_data = {7'd0, 1'b1, 4'd0, fft_log2};
  assign core_config_valid = frame_active && !config_sent;
  assign core_input_data = input_hold_data;
  assign core_input_valid = input_hold_valid && config_sent;
  assign core_input_last = input_hold_last;

  assign core_config_transfer = core_config_valid && core_config_ready;
  assign core_input_transfer = core_input_valid && core_input_ready;
  assign expected_input_last = input_index == active_fft_size - 1'b1;
  assign input_last_mismatch = core_input_transfer &&
                               (input_hold_last != expected_input_last);

  // A one-cycle boundary bubble makes each run-time NFFT configuration
  // unambiguous. Within a frame the elastic input register sustains one beat
  // per clock whenever the Xilinx core is ready.
  always_comb begin
    s_axis_tready = 1'b0;
    if (aresetn && !flush) begin
      if (!frame_active) begin
        s_axis_tready = !input_hold_valid && configuration_valid &&
                        descriptor_count < DESCRIPTOR_DEPTH;
      end else begin
        s_axis_tready = (!input_hold_valid || core_input_transfer) &&
                        !(core_input_transfer && expected_input_last);
      end
    end
  end
  assign source_capture = s_axis_tvalid && s_axis_tready;
  assign descriptor_push = source_capture && !frame_active;

  // Register the complex/power selection so the DSP multipliers and power
  // adder never sit combinationally between the Xilinx AXI output and a
  // downstream register. A staged final beat blocks the following frame for
  // one clock so descriptor ownership changes before the next frame arrives.
  assign core_output_ready = descriptor_count != 0 && !flush &&
    (!product_valid || (m_axis_tready && !product_last));
  assign core_output_transfer = core_output_valid && core_output_ready;
  assign product_transfer = product_valid && m_axis_tready;
  assign expected_output_last = core_output_index ==
                                desc_fft_size[desc_read_ptr] - 1'b1;
  assign output_last_mismatch = core_output_transfer &&
                                (core_output_last != expected_output_last);
  assign descriptor_pop = product_transfer && product_last;

  assign power_i = $signed(core_output_data[15:0]) *
                   $signed(core_output_data[15:0]);
  assign power_q = $signed(core_output_data[31:16]) *
                   $signed(core_output_data[31:16]);
  assign power_sum = {1'b0, power_i} + {1'b0, power_q};
  assign exponent_mismatch = core_output_transfer && core_output_index != 0 &&
                             output_block_exponent_valid &&
                             core_output_user != output_block_exponent;

  always_comb begin
    m_axis_tvalid = product_valid && descriptor_count != 0;
    m_axis_tdata = product_data;
    m_axis_tlast = m_axis_tvalid && product_last;
    m_axis_frame_start = m_axis_tvalid && product_frame_start;
    m_axis_frame_timestamp = descriptor_count != 0 ?
                             desc_timestamp[desc_read_ptr] : 64'd0;
    m_axis_fft_size = descriptor_count != 0 ?
                      desc_fft_size[desc_read_ptr] : 13'd0;
    m_axis_encoding = descriptor_count != 0 ?
                      desc_encoding[desc_read_ptr] : 8'd0;
    m_axis_configuration_revision = descriptor_count != 0 ?
      desc_configuration_revision[desc_read_ptr] : 32'd0;
    m_axis_calibration_revision = descriptor_count != 0 ?
      desc_calibration_revision[desc_read_ptr] : 32'd0;
    m_axis_product_revision = descriptor_count != 0 ?
      desc_product_revision[desc_read_ptr] : 32'd0;
    m_axis_discontinuity = descriptor_count != 0 &&
                           desc_discontinuity[desc_read_ptr];
    m_axis_block_exponent = {8'd0, product_block_exponent};
    m_axis_frame_overflow_count = descriptor_count != 0 ?
                                  desc_overflow_count[desc_read_ptr] : 32'd0;
    // Signed S16 I^2+Q^2 is bounded by 2^31 and the configured Xilinx BFP
    // core has no arithmetic-overflow event. This seam is explicitly zero.
    m_axis_arithmetic_overflow = 1'b0;
    m_axis_frame_error = descriptor_count != 0 &&
      (desc_frame_error[desc_read_ptr] || product_frame_error);
    busy = frame_active || input_hold_valid || descriptor_count != 0 ||
           core_output_valid || product_valid || core_status_valid;
  end

  assign core_status_ready = 1'b1;

  neptune_xfft_4096 fft_core (
    .aclk(aclk),
    .aresetn(core_aresetn),
    .s_axis_config_tdata(core_config_data),
    .s_axis_config_tvalid(core_config_valid),
    .s_axis_config_tready(core_config_ready),
    .s_axis_data_tdata(core_input_data),
    .s_axis_data_tvalid(core_input_valid),
    .s_axis_data_tready(core_input_ready),
    .s_axis_data_tlast(core_input_last),
    .m_axis_data_tdata(core_output_data),
    .m_axis_data_tuser(core_output_user),
    .m_axis_data_tvalid(core_output_valid),
    .m_axis_data_tready(core_output_ready),
    .m_axis_data_tlast(core_output_last),
    .m_axis_status_tdata(core_status_data),
    .m_axis_status_tvalid(core_status_valid),
    .m_axis_status_tready(core_status_ready),
    .event_frame_started(core_event_frame_started),
    .event_tlast_unexpected(core_event_tlast_unexpected),
    .event_tlast_missing(core_event_tlast_missing),
    .event_status_channel_halt(core_event_status_halt),
    .event_data_in_channel_halt(core_event_input_halt),
    .event_data_out_channel_halt(core_event_output_halt)
  );

  always_comb begin
    input_metadata_mismatch = source_capture && frame_active &&
      (s_axis_configuration_revision != active_configuration_revision ||
       s_axis_calibration_revision != active_calibration_revision ||
       cfg_fft_size != active_fft_size || cfg_encoding != active_encoding ||
       cfg_product_revision != active_product_revision);
    next_descriptor_occupancy = descriptor_count;
    if (descriptor_push && !descriptor_pop)
      next_descriptor_occupancy = descriptor_count + 1'b1;
    else if (!descriptor_push && descriptor_pop)
      next_descriptor_occupancy = descriptor_count - 1'b1;
  end

  initial begin
    if (DESCRIPTOR_DEPTH < 2 ||
        (DESCRIPTOR_DEPTH & (DESCRIPTOR_DEPTH - 1)) != 0)
      $fatal(1, "DESCRIPTOR_DEPTH must be a power of two at least two");
  end

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      desc_write_ptr                    <= '0;
      desc_read_ptr                     <= '0;
      input_desc_ptr                    <= '0;
      descriptor_count                  <= '0;
      frame_active                      <= 1'b0;
      config_sent                       <= 1'b0;
      input_index                       <= 13'd0;
      active_fft_size                   <= 13'd0;
      active_encoding                   <= 8'd0;
      active_product_revision           <= 32'd0;
      active_configuration_revision     <= 32'd0;
      active_calibration_revision       <= 32'd0;
      input_hold_valid                  <= 1'b0;
      input_hold_data                   <= 32'd0;
      input_hold_last                   <= 1'b0;
      input_hold_discontinuity          <= 1'b0;
      core_output_index                 <= 13'd0;
      output_block_exponent             <= 8'd0;
      output_block_exponent_valid       <= 1'b0;
      product_valid                     <= 1'b0;
      product_data                      <= 32'd0;
      product_last                      <= 1'b0;
      product_frame_start               <= 1'b0;
      product_block_exponent            <= 8'd0;
      product_frame_error               <= 1'b0;
      invalid_request_seen              <= 1'b0;
      event_pulse                       <= 7'd0;
      event_sticky                      <= 7'd0;
      event_frame_started_count         <= 64'd0;
      event_tlast_unexpected_count      <= 64'd0;
      event_tlast_missing_count         <= 64'd0;
      event_arithmetic_overflow_count   <= 64'd0;
      event_status_halt_count           <= 64'd0;
      event_input_halt_count            <= 64'd0;
      event_output_halt_count           <= 64'd0;
      accepted_input_samples            <= 64'd0;
      emitted_output_bins               <= 64'd0;
      completed_frames                  <= 64'd0;
      configuration_error_count         <= 64'd0;
      frame_error_count                 <= 64'd0;
      input_backpressure_cycles         <= 64'd0;
      output_backpressure_cycles        <= 64'd0;
      descriptor_high_watermark         <= 32'd0;
      configuration_error_sticky        <= 1'b0;
      frame_error_sticky                <= 1'b0;
      for (descriptor_index = 0; descriptor_index < DESCRIPTOR_DEPTH;
           descriptor_index = descriptor_index + 1) begin
        desc_timestamp[descriptor_index]              <= 64'd0;
        desc_configuration_revision[descriptor_index] <= 32'd0;
        desc_calibration_revision[descriptor_index]   <= 32'd0;
        desc_product_revision[descriptor_index]       <= 32'd0;
        desc_fft_size[descriptor_index]               <= 13'd0;
        desc_encoding[descriptor_index]               <= 8'd0;
        desc_discontinuity[descriptor_index]          <= 1'b0;
        desc_frame_error[descriptor_index]            <= 1'b0;
        desc_overflow_count[descriptor_index]         <= 32'd0;
      end
    end else begin
      event_pulse <= {core_event_output_halt, core_event_input_halt,
                      core_event_status_halt, 1'b0,
                      core_event_tlast_missing,
                      core_event_tlast_unexpected, core_event_frame_started};

      if (clear_diagnostics) begin
        event_sticky                    <= 7'd0;
        event_frame_started_count       <= 64'd0;
        event_tlast_unexpected_count    <= 64'd0;
        event_tlast_missing_count       <= 64'd0;
        event_arithmetic_overflow_count <= 64'd0;
        event_status_halt_count         <= 64'd0;
        event_input_halt_count          <= 64'd0;
        event_output_halt_count         <= 64'd0;
        accepted_input_samples          <= 64'd0;
        emitted_output_bins             <= 64'd0;
        completed_frames                <= 64'd0;
        configuration_error_count       <= 64'd0;
        frame_error_count               <= 64'd0;
        input_backpressure_cycles       <= 64'd0;
        output_backpressure_cycles      <= 64'd0;
        descriptor_high_watermark       <= descriptor_count;
        configuration_error_sticky      <= 1'b0;
        frame_error_sticky              <= 1'b0;
      end else begin
        event_sticky <= event_sticky |
          {core_event_output_halt, core_event_input_halt,
           core_event_status_halt, 1'b0,
           core_event_tlast_missing, core_event_tlast_unexpected,
           core_event_frame_started};
        if (core_event_frame_started)
          event_frame_started_count <= increment64(event_frame_started_count);
        if (core_event_tlast_unexpected)
          event_tlast_unexpected_count <= increment64(event_tlast_unexpected_count);
        if (core_event_tlast_missing)
          event_tlast_missing_count <= increment64(event_tlast_missing_count);
        if (core_event_status_halt)
          event_status_halt_count <= increment64(event_status_halt_count);
        if (core_event_input_halt)
          event_input_halt_count <= increment64(event_input_halt_count);
        if (core_event_output_halt)
          event_output_halt_count <= increment64(event_output_halt_count);
        if (source_capture)
          accepted_input_samples <= increment64(accepted_input_samples);
        if (product_transfer)
          emitted_output_bins <= increment64(emitted_output_bins);
        if (descriptor_pop)
          completed_frames <= increment64(completed_frames);
        if (s_axis_tvalid && !s_axis_tready)
          input_backpressure_cycles <= increment64(input_backpressure_cycles);
        if (product_valid && !m_axis_tready)
          output_backpressure_cycles <= increment64(output_backpressure_cycles);
        if (next_descriptor_occupancy > descriptor_high_watermark)
          descriptor_high_watermark <= next_descriptor_occupancy;
      end

      if (flush) begin
        desc_write_ptr              <= '0;
        desc_read_ptr               <= '0;
        input_desc_ptr              <= '0;
        descriptor_count            <= '0;
        frame_active                <= 1'b0;
        config_sent                 <= 1'b0;
        input_index                 <= 13'd0;
        input_hold_valid            <= 1'b0;
        core_output_index           <= 13'd0;
        output_block_exponent_valid <= 1'b0;
        product_valid               <= 1'b0;
        invalid_request_seen        <= 1'b0;
      end else begin
        if (!frame_active && s_axis_tvalid && !configuration_valid) begin
          configuration_error_sticky <= 1'b1;
          if (!invalid_request_seen) begin
            invalid_request_seen <= 1'b1;
            if (!clear_diagnostics)
              configuration_error_count <= increment64(configuration_error_count);
          end
        end else if (!s_axis_tvalid || configuration_valid) begin
          invalid_request_seen <= 1'b0;
        end

        if (core_input_transfer)
          input_hold_valid <= 1'b0;
        if (source_capture) begin
          input_hold_valid                  <= 1'b1;
          input_hold_data                   <= s_axis_tdata;
          input_hold_last                   <= s_axis_tlast;
          input_hold_discontinuity          <= s_axis_discontinuity;
        end

        if (descriptor_push) begin
          desc_timestamp[desc_write_ptr] <= s_axis_sample_timestamp;
          desc_configuration_revision[desc_write_ptr] <=
            s_axis_configuration_revision;
          desc_calibration_revision[desc_write_ptr] <=
            s_axis_calibration_revision;
          desc_product_revision[desc_write_ptr] <= cfg_product_revision;
          desc_fft_size[desc_write_ptr] <= cfg_fft_size;
          desc_encoding[desc_write_ptr] <= cfg_encoding;
          desc_discontinuity[desc_write_ptr] <= s_axis_discontinuity;
          desc_frame_error[desc_write_ptr] <= 1'b0;
          desc_overflow_count[desc_write_ptr] <= 32'd0;
          input_desc_ptr <= desc_write_ptr;
          desc_write_ptr <= increment_ptr(desc_write_ptr);
          frame_active <= 1'b1;
          config_sent <= 1'b0;
          input_index <= 13'd0;
          active_fft_size <= cfg_fft_size;
          active_encoding <= cfg_encoding;
          active_product_revision <= cfg_product_revision;
          active_configuration_revision <= s_axis_configuration_revision;
          active_calibration_revision <= s_axis_calibration_revision;
        end

        if (core_config_transfer)
          config_sent <= 1'b1;

        if (input_metadata_mismatch) begin
          desc_frame_error[input_desc_ptr] <= 1'b1;
          frame_error_sticky <= 1'b1;
          if (!clear_diagnostics)
            frame_error_count <= increment64(frame_error_count);
        end

        if (core_input_transfer) begin
          if (input_hold_discontinuity)
            desc_discontinuity[input_desc_ptr] <= 1'b1;
          if (input_last_mismatch) begin
            desc_frame_error[input_desc_ptr] <= 1'b1;
            frame_error_sticky <= 1'b1;
            if (!clear_diagnostics)
              frame_error_count <= increment64(frame_error_count);
          end
          if (expected_input_last) begin
            input_index  <= 13'd0;
            frame_active <= 1'b0;
            config_sent  <= 1'b0;
          end else begin
            input_index <= input_index + 1'b1;
          end
        end

        if (product_transfer)
          product_valid <= 1'b0;

        if (core_output_transfer) begin
          product_valid <= 1'b1;
          product_data <= desc_encoding[desc_read_ptr] == ENCODING_POWER_U32 ?
                          power_sum[31:0] : core_output_data;
          product_last <= expected_output_last;
          product_frame_start <= core_output_index == 0;
          product_block_exponent <= core_output_user;
          product_frame_error <= output_last_mismatch || exponent_mismatch;
          if (core_output_index == 0) begin
            output_block_exponent <= core_output_user;
            output_block_exponent_valid <= 1'b1;
          end
          if (output_last_mismatch || exponent_mismatch) begin
            desc_frame_error[desc_read_ptr] <= 1'b1;
            frame_error_sticky <= 1'b1;
            if (!clear_diagnostics)
              frame_error_count <= increment64(frame_error_count);
          end
          if (expected_output_last) begin
            core_output_index <= 13'd0;
            output_block_exponent_valid <= 1'b0;
          end else begin
            core_output_index <= core_output_index + 1'b1;
          end
        end

        if (descriptor_pop)
          desc_read_ptr <= increment_ptr(desc_read_ptr);
        case ({descriptor_push, descriptor_pop})
          2'b10: descriptor_count <= descriptor_count + 1'b1;
          2'b01: descriptor_count <= descriptor_count - 1'b1;
          default: descriptor_count <= descriptor_count;
        endcase
      end
    end
  end
endmodule
