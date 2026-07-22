// SPDX-License-Identifier: MIT
// STFT control/product composition.  Continuous samples are written through an
// explicit overlap-store seam and frame requests identify the exact retained
// sample sequence to replay.  This module intentionally does not pretend that
// a single-clock register array can sustain arbitrary overlap at full rate.
// The replay stream is windowed here and then passed to the generated-XFFT
// controller through neptune_fft_product_engine.
module neptune_stft_product_engine #(
  parameter int REQUEST_DEPTH = 4,
  parameter int SUMMARY_DEPTH = 4,
  parameter int MAX_FFT_LOG2 = 12
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        flush,
  input  logic        clear_diagnostics,

  input  logic        cfg_commit_valid,
  output logic        cfg_commit_ready,
  input  logic [63:0] cfg_activation_timestamp,
  input  logic [31:0] cfg_stft_revision,
  input  logic [31:0] cfg_product_revision,
  input  logic [12:0] cfg_fft_size,
  input  logic [12:0] cfg_hop_size,
  input  logic [31:0] cfg_input_timestamp_step,
  input  logic [7:0]  cfg_fft_encoding,
  input  logic        cfg_window_bypass,
  input  logic [15:0] cfg_window_id,
  output logic        cfg_applied_valid,
  input  logic        cfg_applied_ready,
  output logic [63:0] cfg_applied_timestamp,
  output logic [31:0] cfg_applied_stft_revision,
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

  // Accepted samples are written to an external overlap store.  Sequence is
  // monotonic across scheduler resets and is the unambiguous replay key.
  output logic        m_store_valid,
  input  logic        m_store_ready,
  output logic [31:0] m_store_data,
  output logic [63:0] m_store_sequence,
  output logic [63:0] m_store_sample_timestamp,
  output logic [31:0] m_store_configuration_revision,
  output logic [31:0] m_store_calibration_revision,
  output logic        m_store_discontinuity,

  // A request is retired only after the overlap-store controller accepts it.
  // center_timestamp_x2 is exact for even FFT sizes: divide by two to recover
  // the center instant without rounding away the half-sample position.
  output logic        m_request_valid,
  input  logic        m_request_ready,
  output logic [63:0] m_request_first_sequence,
  output logic [63:0] m_request_first_timestamp,
  output logic [64:0] m_request_center_timestamp_x2,
  output logic [63:0] m_request_frame_index,
  output logic [12:0] m_request_fft_size,
  output logic [12:0] m_request_hop_size,
  output logic [31:0] m_request_input_timestamp_step,
  output logic [7:0]  m_request_fft_encoding,
  output logic        m_request_window_bypass,
  output logic [15:0] m_request_window_id,
  output logic [31:0] m_request_configuration_revision,
  output logic [31:0] m_request_calibration_revision,
  output logic [31:0] m_request_stft_revision,
  output logic [31:0] m_request_product_revision,
  output logic        m_request_discontinuity,

  // Replay response.  The controller validates both sequence and timestamp;
  // coefficients are supplied by the selected window bank as signed Q1.17.
  input  logic        s_frame_tvalid,
  output logic        s_frame_tready,
  input  logic [31:0] s_frame_tdata,
  input  logic        s_frame_tlast,
  input  logic [63:0] s_frame_source_sequence,
  input  logic [63:0] s_frame_sample_timestamp,
  input  logic signed [17:0] s_frame_window_coefficient,

  output logic        m_axis_tvalid,
  input  logic        m_axis_tready,
  output logic [31:0] m_axis_tdata,
  output logic        m_axis_tlast,
  output logic        m_axis_frame_start,
  output logic [63:0] m_axis_frame_timestamp,
  output logic [64:0] m_axis_center_timestamp_x2,
  output logic [63:0] m_axis_frame_index,
  output logic [12:0] m_axis_fft_size,
  output logic [12:0] m_axis_hop_size,
  output logic [31:0] m_axis_input_timestamp_step,
  output logic [7:0]  m_axis_encoding,
  output logic [15:0] m_axis_window_id,
  output logic [31:0] m_axis_configuration_revision,
  output logic [31:0] m_axis_calibration_revision,
  output logic [31:0] m_axis_stft_revision,
  output logic [31:0] m_axis_product_revision,
  output logic        m_axis_discontinuity,
  output logic signed [15:0] m_axis_block_exponent,
  output logic [31:0] m_axis_window_clipping_count,
  output logic        m_axis_frame_error,
  output logic        m_axis_arithmetic_overflow,

  output logic [6:0]  fft_event_pulse,
  output logic [6:0]  fft_event_sticky,
  output logic [63:0] accepted_source_samples,
  output logic [63:0] preconfiguration_drop_count,
  output logic [63:0] scheduled_frame_count,
  output logic [63:0] accepted_request_count,
  output logic [63:0] accepted_frame_samples,
  output logic [63:0] completed_frame_input_count,
  output logic [63:0] emitted_output_bins,
  output logic [63:0] completed_output_frames,
  output logic [63:0] configuration_reject_count,
  output logic [63:0] activation_missed_count,
  output logic [63:0] source_discontinuity_count,
  output logic [63:0] window_clipping_count,
  output logic [63:0] feeder_error_count,
  output logic [63:0] request_overflow_count,
  output logic [63:0] store_backpressure_cycles,
  output logic [63:0] request_backpressure_cycles,
  output logic [63:0] frame_input_backpressure_cycles,
  output logic [63:0] output_backpressure_cycles,
  output logic [63:0] flush_drop_count,
  output logic [31:0] request_high_watermark,
  output logic        configuration_error_sticky,
  output logic        feeder_error_sticky,
  output logic        request_overflow_sticky,
  output logic        busy
);
  localparam int REQ_PTR_WIDTH = REQUEST_DEPTH <= 2 ? 1 : $clog2(REQUEST_DEPTH);
  localparam int REQ_COUNT_WIDTH = $clog2(REQUEST_DEPTH + 1);
  localparam int SUM_PTR_WIDTH = SUMMARY_DEPTH <= 2 ? 1 : $clog2(SUMMARY_DEPTH);
  localparam int SUM_COUNT_WIDTH = $clog2(SUMMARY_DEPTH + 1);
  localparam logic [63:0] NEXT_SAFE_BOUNDARY_TIMESTAMP =
    64'hffff_ffff_ffff_ffff;

  logic        pending_valid;
  logic        pending_next_safe_boundary;
  logic [63:0] pending_activation_timestamp;
  logic [31:0] pending_stft_revision;
  logic [31:0] pending_product_revision;
  logic [12:0] pending_fft_size;
  logic [12:0] pending_hop_size;
  logic [31:0] pending_timestamp_step;
  logic [7:0]  pending_fft_encoding;
  logic        pending_window_bypass;
  logic [15:0] pending_window_id;

  logic        active_valid;
  logic [31:0] active_stft_revision;
  logic [31:0] active_product_revision;
  logic [12:0] active_fft_size;
  logic [12:0] active_hop_size;
  logic [31:0] active_timestamp_step;
  logic [7:0]  active_fft_encoding;
  logic        active_window_bypass;
  logic [15:0] active_window_id;

  logic        epoch_valid;
  logic [31:0] epoch_configuration_revision;
  logic [31:0] epoch_calibration_revision;
  logic        last_timestamp_valid;
  logic [63:0] last_timestamp;
  logic        boundary_prepared;
  logic        frame_discontinuity_pending;
  logic [63:0] next_store_sequence;
  logic [63:0] next_frame_index;

  logic [63:0] last_store_sequence;
  logic [63:0] last_sample_timestamp;
  logic [31:0] last_configuration_revision;
  logic [31:0] last_calibration_revision;
  logic [31:0] last_stft_revision;
  logic [31:0] last_product_revision;
  logic [12:0] last_fft_size;
  logic [12:0] last_hop_size;
  logic [31:0] last_timestamp_step;
  logic [7:0]  last_fft_encoding;
  logic        last_window_bypass;
  logic [15:0] last_window_id;

  logic [63:0] req_first_sequence [0:REQUEST_DEPTH-1];
  logic [63:0] req_first_timestamp [0:REQUEST_DEPTH-1];
  logic [64:0] req_center_timestamp_x2 [0:REQUEST_DEPTH-1];
  logic [63:0] req_frame_index [0:REQUEST_DEPTH-1];
  logic [12:0] req_fft_size [0:REQUEST_DEPTH-1];
  logic [12:0] req_hop_size [0:REQUEST_DEPTH-1];
  logic [31:0] req_timestamp_step [0:REQUEST_DEPTH-1];
  logic [7:0]  req_fft_encoding [0:REQUEST_DEPTH-1];
  logic        req_window_bypass [0:REQUEST_DEPTH-1];
  logic [15:0] req_window_id [0:REQUEST_DEPTH-1];
  logic [31:0] req_configuration_revision [0:REQUEST_DEPTH-1];
  logic [31:0] req_calibration_revision [0:REQUEST_DEPTH-1];
  logic [31:0] req_stft_revision [0:REQUEST_DEPTH-1];
  logic [31:0] req_product_revision [0:REQUEST_DEPTH-1];
  logic        req_discontinuity [0:REQUEST_DEPTH-1];
  logic [REQ_PTR_WIDTH-1:0] req_write_ptr;
  logic [REQ_PTR_WIDTH-1:0] req_read_ptr;
  logic [REQ_COUNT_WIDTH-1:0] req_count;

  logic        frame_active;
  logic [63:0] frame_first_sequence;
  logic [63:0] frame_first_timestamp;
  logic [64:0] frame_center_timestamp_x2;
  logic [63:0] frame_number;
  logic [12:0] frame_fft_size;
  logic [12:0] frame_hop_size;
  logic [31:0] frame_timestamp_step;
  logic [7:0]  frame_fft_encoding;
  logic        frame_window_bypass;
  logic [15:0] frame_window_id;
  logic [31:0] frame_configuration_revision;
  logic [31:0] frame_calibration_revision;
  logic [31:0] frame_stft_revision;
  logic [31:0] frame_product_revision;
  logic        frame_discontinuity;
  logic [12:0] frame_input_index;
  logic [31:0] frame_window_clips;
  logic        frame_feeder_error;

  logic [64:0] sum_center_timestamp_x2 [0:SUMMARY_DEPTH-1];
  logic [63:0] sum_frame_index [0:SUMMARY_DEPTH-1];
  logic [12:0] sum_hop_size [0:SUMMARY_DEPTH-1];
  logic [31:0] sum_timestamp_step [0:SUMMARY_DEPTH-1];
  logic [15:0] sum_window_id [0:SUMMARY_DEPTH-1];
  logic [31:0] sum_stft_revision [0:SUMMARY_DEPTH-1];
  logic [31:0] sum_window_clips [0:SUMMARY_DEPTH-1];
  logic        sum_feeder_error [0:SUMMARY_DEPTH-1];
  logic [SUM_PTR_WIDTH-1:0] sum_write_ptr;
  logic [SUM_PTR_WIDTH-1:0] sum_read_ptr;
  logic [SUM_COUNT_WIDTH-1:0] sum_count;

  logic        scheduler_frame_valid;
  logic [63:0] scheduler_frame_timestamp_unused;
  logic [63:0] scheduler_frame_index;
  logic        scheduler_configuration_error;
  logic        scheduler_flush;
  logic signed [15:0] windowed_i;
  logic signed [15:0] windowed_q;
  logic        window_clipped;

  logic        fft_s_tvalid;
  logic        fft_s_tready;
  logic [31:0] fft_s_tdata;
  logic        fft_m_tvalid;
  logic        fft_m_tready;
  logic [31:0] fft_m_tdata;
  logic        fft_m_tlast;
  logic        fft_m_frame_start;
  logic [63:0] fft_m_frame_timestamp;
  logic [12:0] fft_m_fft_size;
  logic [7:0]  fft_m_encoding;
  logic [31:0] fft_m_configuration_revision;
  logic [31:0] fft_m_calibration_revision;
  logic [31:0] fft_m_product_revision;
  logic        fft_m_discontinuity;
  logic signed [15:0] fft_m_block_exponent;
  logic [31:0] fft_m_frame_overflow_count;
  logic        fft_m_frame_error;
  logic        fft_m_arithmetic_overflow;
  logic [63:0] fft_configuration_error_count;
  logic [63:0] fft_frame_error_count;
  logic        fft_busy;

  logic        commit_configuration_valid;
  logic        commit_transfer;
  logic        immediate_initial_activation;
  logic        pending_exact;
  logic        pending_skipped;
  logic        pending_activation;
  logic        metadata_boundary;
  logic        timestamp_boundary;
  logic        source_boundary;
  logic        source_transfer;
  logic        preconfiguration_transfer;
  logic        request_queue_capacity;
  logic        request_push;
  logic        request_pop;
  logic        summary_push;
  logic        summary_pop;
  logic        frame_transfer;
  logic        frame_expected_last;
  logic        frame_identity_error;
  logic        frame_error_next;
  logic [31:0] frame_clips_next;
  logic        output_transfer;
  logic [44:0] frame_span;
  logic [63:0] calculated_first_timestamp;
  logic [64:0] calculated_center_timestamp_x2;
  logic [63:0] expected_frame_timestamp;
  logic [31:0] next_request_occupancy;
  integer request_index;
  integer summary_index;

  function automatic logic [63:0] increment64(input logic [63:0] value);
    increment64 = value + 64'd1;
  endfunction

  function automatic logic [REQ_PTR_WIDTH-1:0] increment_req_ptr(
    input logic [REQ_PTR_WIDTH-1:0] value
  );
    if (value == REQUEST_DEPTH - 1)
      increment_req_ptr = '0;
    else
      increment_req_ptr = value + 1'b1;
  endfunction

  function automatic logic [SUM_PTR_WIDTH-1:0] increment_sum_ptr(
    input logic [SUM_PTR_WIDTH-1:0] value
  );
    if (value == SUMMARY_DEPTH - 1)
      increment_sum_ptr = '0;
    else
      increment_sum_ptr = value + 1'b1;
  endfunction

  function automatic logic supported_fft_size(input logic [12:0] value);
    case (value)
      13'd256, 13'd512, 13'd1024, 13'd2048, 13'd4096:
        supported_fft_size = 1'b1;
      default: supported_fft_size = 1'b0;
    endcase
  endfunction

  assign commit_configuration_valid = cfg_stft_revision != 0 &&
    cfg_product_revision != 0 && supported_fft_size(cfg_fft_size) &&
    cfg_hop_size != 0 && cfg_hop_size <= cfg_fft_size &&
    cfg_input_timestamp_step != 0 &&
    (cfg_fft_encoding == 8'd1 || cfg_fft_encoding == 8'd2) &&
    (cfg_window_bypass || cfg_window_id != 0);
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
  assign pending_activation = pending_valid && s_axis_tvalid &&
                              (pending_next_safe_boundary || pending_exact);
  assign metadata_boundary = active_valid && epoch_valid &&
    (s_axis_configuration_revision != epoch_configuration_revision ||
     s_axis_calibration_revision != epoch_calibration_revision);
  assign timestamp_boundary = active_valid && last_timestamp_valid &&
    s_axis_sample_timestamp != last_timestamp + active_timestamp_step;
  assign source_boundary = s_axis_tvalid && !boundary_prepared &&
    (pending_activation || (active_valid &&
     (metadata_boundary || timestamp_boundary || s_axis_discontinuity)));
  assign scheduler_flush = flush || source_boundary ||
                           immediate_initial_activation;

  assign request_queue_capacity = req_count +
                                  (scheduler_frame_valid ? 1'b1 : 1'b0) <
                                  REQUEST_DEPTH;
  always_comb begin
    if (!rst_n || flush || source_boundary ||
        immediate_initial_activation)
      s_axis_tready = 1'b0;
    else if (!active_valid)
      s_axis_tready = !pending_exact;
    else
      s_axis_tready = m_store_ready && request_queue_capacity;
  end
  assign source_transfer = s_axis_tvalid && s_axis_tready && active_valid;
  assign preconfiguration_transfer = s_axis_tvalid && s_axis_tready &&
                                     !active_valid;

  assign m_store_valid = rst_n && !flush && active_valid && s_axis_tvalid &&
                         !source_boundary && request_queue_capacity;
  assign m_store_data = s_axis_tdata;
  assign m_store_sequence = next_store_sequence;
  assign m_store_sample_timestamp = s_axis_sample_timestamp;
  assign m_store_configuration_revision = s_axis_configuration_revision;
  assign m_store_calibration_revision = s_axis_calibration_revision;
  assign m_store_discontinuity = frame_discontinuity_pending ||
                                 s_axis_discontinuity;

  neptune_stft_scheduler #(.MAX_FFT_LOG2(MAX_FFT_LOG2)) scheduler (
    .clk(clk),
    .rst_n(rst_n),
    .flush(scheduler_flush),
    .sample_valid(source_transfer),
    .sample_timestamp(s_axis_sample_timestamp),
    .fft_size(active_fft_size),
    .hop_size(active_hop_size),
    .frame_valid(scheduler_frame_valid),
    .frame_timestamp(scheduler_frame_timestamp_unused),
    .frame_index(scheduler_frame_index),
    .configuration_error(scheduler_configuration_error)
  );

  assign frame_span = (last_fft_size - 1'b1) * last_timestamp_step;
  assign calculated_first_timestamp = last_sample_timestamp - frame_span;
  assign calculated_center_timestamp_x2 =
    {calculated_first_timestamp, 1'b0} + frame_span;
  assign request_push = scheduler_frame_valid && !flush &&
                        req_count < REQUEST_DEPTH;

  assign m_request_valid = req_count != 0 && !frame_active &&
                           sum_count < SUMMARY_DEPTH && !flush;
  assign m_request_first_sequence = req_count != 0 ?
                                     req_first_sequence[req_read_ptr] : 64'd0;
  assign m_request_first_timestamp = req_count != 0 ?
                                      req_first_timestamp[req_read_ptr] : 64'd0;
  assign m_request_center_timestamp_x2 = req_count != 0 ?
    req_center_timestamp_x2[req_read_ptr] : 65'd0;
  assign m_request_frame_index = req_count != 0 ?
                                  req_frame_index[req_read_ptr] : 64'd0;
  assign m_request_fft_size = req_count != 0 ?
                               req_fft_size[req_read_ptr] : 13'd0;
  assign m_request_hop_size = req_count != 0 ?
                               req_hop_size[req_read_ptr] : 13'd0;
  assign m_request_input_timestamp_step = req_count != 0 ?
    req_timestamp_step[req_read_ptr] : 32'd0;
  assign m_request_fft_encoding = req_count != 0 ?
                                   req_fft_encoding[req_read_ptr] : 8'd0;
  assign m_request_window_bypass = req_count != 0 &&
                                    req_window_bypass[req_read_ptr];
  assign m_request_window_id = req_count != 0 ?
                                req_window_id[req_read_ptr] : 16'd0;
  assign m_request_configuration_revision = req_count != 0 ?
    req_configuration_revision[req_read_ptr] : 32'd0;
  assign m_request_calibration_revision = req_count != 0 ?
    req_calibration_revision[req_read_ptr] : 32'd0;
  assign m_request_stft_revision = req_count != 0 ?
    req_stft_revision[req_read_ptr] : 32'd0;
  assign m_request_product_revision = req_count != 0 ?
    req_product_revision[req_read_ptr] : 32'd0;
  assign m_request_discontinuity = req_count != 0 &&
                                    req_discontinuity[req_read_ptr];
  assign request_pop = m_request_valid && m_request_ready;

  neptune_window_multiply window_multiply (
    .bypass(frame_window_bypass),
    .sample_i($signed(s_frame_tdata[15:0])),
    .sample_q($signed(s_frame_tdata[31:16])),
    .coefficient(s_frame_window_coefficient),
    .windowed_i(windowed_i),
    .windowed_q(windowed_q),
    .clipped(window_clipped)
  );

  assign frame_expected_last = frame_input_index == frame_fft_size - 1'b1;
  assign expected_frame_timestamp = frame_first_timestamp +
                                    frame_input_index * frame_timestamp_step;
  assign frame_identity_error = s_frame_source_sequence !=
      frame_first_sequence + frame_input_index ||
    s_frame_sample_timestamp != expected_frame_timestamp ||
    s_frame_tlast != frame_expected_last;
  assign frame_error_next = frame_feeder_error || frame_identity_error;
  assign frame_clips_next = frame_window_clips +
                            (window_clipped ? 32'd1 : 32'd0);

  assign fft_s_tvalid = s_frame_tvalid && frame_active &&
                        sum_count < SUMMARY_DEPTH;
  assign fft_s_tdata = {windowed_q, windowed_i};
  assign s_frame_tready = frame_active && sum_count < SUMMARY_DEPTH &&
                          fft_s_tready && !flush;
  assign frame_transfer = s_frame_tvalid && s_frame_tready;
  assign summary_push = frame_transfer && frame_expected_last;

  neptune_fft_product_engine #(.DESCRIPTOR_DEPTH(SUMMARY_DEPTH)) fft_engine (
    .aclk(clk),
    .aresetn(rst_n),
    .flush(flush),
    .clear_diagnostics(clear_diagnostics),
    .cfg_fft_size(frame_fft_size),
    .cfg_encoding(frame_fft_encoding),
    .cfg_product_revision(frame_product_revision),
    .s_axis_tvalid(fft_s_tvalid),
    .s_axis_tready(fft_s_tready),
    .s_axis_tdata(fft_s_tdata),
    .s_axis_tlast(s_frame_tlast),
    .s_axis_sample_timestamp(frame_first_timestamp),
    .s_axis_configuration_revision(frame_configuration_revision),
    .s_axis_calibration_revision(frame_calibration_revision),
    .s_axis_discontinuity(frame_discontinuity),
    .m_axis_tvalid(fft_m_tvalid),
    .m_axis_tready(fft_m_tready),
    .m_axis_tdata(fft_m_tdata),
    .m_axis_tlast(fft_m_tlast),
    .m_axis_frame_start(fft_m_frame_start),
    .m_axis_frame_timestamp(fft_m_frame_timestamp),
    .m_axis_fft_size(fft_m_fft_size),
    .m_axis_encoding(fft_m_encoding),
    .m_axis_configuration_revision(fft_m_configuration_revision),
    .m_axis_calibration_revision(fft_m_calibration_revision),
    .m_axis_product_revision(fft_m_product_revision),
    .m_axis_discontinuity(fft_m_discontinuity),
    .m_axis_block_exponent(fft_m_block_exponent),
    .m_axis_frame_overflow_count(fft_m_frame_overflow_count),
    .m_axis_frame_error(fft_m_frame_error),
    .m_axis_arithmetic_overflow(fft_m_arithmetic_overflow),
    .event_pulse(fft_event_pulse),
    .event_sticky(fft_event_sticky),
    .configuration_error_count(fft_configuration_error_count),
    .frame_error_count(fft_frame_error_count),
    .busy(fft_busy)
  );

  assign fft_m_tready = m_axis_tready && sum_count != 0;
  assign m_axis_tvalid = fft_m_tvalid && sum_count != 0;
  assign m_axis_tdata = fft_m_tdata;
  assign m_axis_tlast = m_axis_tvalid && fft_m_tlast;
  assign m_axis_frame_start = m_axis_tvalid && fft_m_frame_start;
  assign m_axis_frame_timestamp = fft_m_frame_timestamp;
  assign m_axis_center_timestamp_x2 = sum_count != 0 ?
    sum_center_timestamp_x2[sum_read_ptr] : 65'd0;
  assign m_axis_frame_index = sum_count != 0 ?
                              sum_frame_index[sum_read_ptr] : 64'd0;
  assign m_axis_fft_size = fft_m_fft_size;
  assign m_axis_hop_size = sum_count != 0 ?
                            sum_hop_size[sum_read_ptr] : 13'd0;
  assign m_axis_input_timestamp_step = sum_count != 0 ?
    sum_timestamp_step[sum_read_ptr] : 32'd0;
  assign m_axis_encoding = fft_m_encoding;
  assign m_axis_window_id = sum_count != 0 ?
                             sum_window_id[sum_read_ptr] : 16'd0;
  assign m_axis_configuration_revision = fft_m_configuration_revision;
  assign m_axis_calibration_revision = fft_m_calibration_revision;
  assign m_axis_stft_revision = sum_count != 0 ?
    sum_stft_revision[sum_read_ptr] : 32'd0;
  assign m_axis_product_revision = fft_m_product_revision;
  assign m_axis_discontinuity = fft_m_discontinuity;
  assign m_axis_block_exponent = fft_m_block_exponent;
  assign m_axis_window_clipping_count = sum_count != 0 ?
    sum_window_clips[sum_read_ptr] : 32'd0;
  assign m_axis_frame_error = fft_m_frame_error ||
    (sum_count != 0 && sum_feeder_error[sum_read_ptr]);
  assign m_axis_arithmetic_overflow = fft_m_arithmetic_overflow;
  assign output_transfer = m_axis_tvalid && m_axis_tready;
  assign summary_pop = output_transfer && fft_m_tlast;

  always_comb begin
    next_request_occupancy = req_count;
    if (request_push && !request_pop)
      next_request_occupancy = req_count + 1'b1;
    else if (!request_push && request_pop)
      next_request_occupancy = req_count - 1'b1;
  end

  assign busy = pending_valid || req_count != 0 || frame_active ||
                sum_count != 0 || fft_busy || scheduler_frame_valid;

  initial begin
    if (REQUEST_DEPTH < 2 ||
        (REQUEST_DEPTH & (REQUEST_DEPTH - 1)) != 0)
      $fatal(1, "REQUEST_DEPTH must be a power of two at least two");
    if (SUMMARY_DEPTH < 2 ||
        (SUMMARY_DEPTH & (SUMMARY_DEPTH - 1)) != 0)
      $fatal(1, "SUMMARY_DEPTH must be a power of two at least two");
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pending_valid                    <= 1'b0;
      pending_next_safe_boundary       <= 1'b0;
      pending_activation_timestamp     <= 64'd0;
      pending_stft_revision            <= 32'd0;
      pending_product_revision         <= 32'd0;
      pending_fft_size                 <= 13'd256;
      pending_hop_size                 <= 13'd256;
      pending_timestamp_step           <= 32'd1;
      pending_fft_encoding             <= 8'd1;
      pending_window_bypass            <= 1'b1;
      pending_window_id                <= 16'd0;
      active_valid                     <= 1'b0;
      active_stft_revision             <= 32'd0;
      active_product_revision          <= 32'd0;
      active_fft_size                  <= 13'd256;
      active_hop_size                  <= 13'd256;
      active_timestamp_step            <= 32'd1;
      active_fft_encoding              <= 8'd1;
      active_window_bypass             <= 1'b1;
      active_window_id                 <= 16'd0;
      epoch_valid                      <= 1'b0;
      epoch_configuration_revision     <= 32'd0;
      epoch_calibration_revision       <= 32'd0;
      last_timestamp_valid             <= 1'b0;
      last_timestamp                   <= 64'd0;
      boundary_prepared                <= 1'b0;
      frame_discontinuity_pending      <= 1'b0;
      next_store_sequence              <= 64'd0;
      next_frame_index                 <= 64'd1;
      last_store_sequence              <= 64'd0;
      last_sample_timestamp            <= 64'd0;
      last_configuration_revision      <= 32'd0;
      last_calibration_revision        <= 32'd0;
      last_stft_revision               <= 32'd0;
      last_product_revision            <= 32'd0;
      last_fft_size                    <= 13'd256;
      last_hop_size                    <= 13'd256;
      last_timestamp_step              <= 32'd1;
      last_fft_encoding                <= 8'd1;
      last_window_bypass               <= 1'b1;
      last_window_id                   <= 16'd0;
      req_write_ptr                    <= '0;
      req_read_ptr                     <= '0;
      req_count                        <= '0;
      frame_active                     <= 1'b0;
      frame_first_sequence             <= 64'd0;
      frame_first_timestamp            <= 64'd0;
      frame_center_timestamp_x2        <= 65'd0;
      frame_number                     <= 64'd0;
      frame_fft_size                   <= 13'd256;
      frame_hop_size                   <= 13'd256;
      frame_timestamp_step             <= 32'd1;
      frame_fft_encoding               <= 8'd1;
      frame_window_bypass              <= 1'b1;
      frame_window_id                  <= 16'd0;
      frame_configuration_revision     <= 32'd0;
      frame_calibration_revision       <= 32'd0;
      frame_stft_revision              <= 32'd0;
      frame_product_revision           <= 32'd0;
      frame_discontinuity              <= 1'b0;
      frame_input_index                <= 13'd0;
      frame_window_clips               <= 32'd0;
      frame_feeder_error               <= 1'b0;
      sum_write_ptr                    <= '0;
      sum_read_ptr                     <= '0;
      sum_count                        <= '0;
      cfg_applied_valid                <= 1'b0;
      cfg_applied_timestamp            <= 64'd0;
      cfg_applied_stft_revision        <= 32'd0;
      cfg_activation_missed            <= 1'b0;
      cfg_activation_missed_sticky     <= 1'b0;
      cfg_rejected                     <= 1'b0;
      accepted_source_samples          <= 64'd0;
      preconfiguration_drop_count      <= 64'd0;
      scheduled_frame_count            <= 64'd0;
      accepted_request_count           <= 64'd0;
      accepted_frame_samples           <= 64'd0;
      completed_frame_input_count      <= 64'd0;
      emitted_output_bins              <= 64'd0;
      completed_output_frames          <= 64'd0;
      configuration_reject_count       <= 64'd0;
      activation_missed_count          <= 64'd0;
      source_discontinuity_count       <= 64'd0;
      window_clipping_count            <= 64'd0;
      feeder_error_count               <= 64'd0;
      request_overflow_count           <= 64'd0;
      store_backpressure_cycles        <= 64'd0;
      request_backpressure_cycles      <= 64'd0;
      frame_input_backpressure_cycles  <= 64'd0;
      output_backpressure_cycles       <= 64'd0;
      flush_drop_count                 <= 64'd0;
      request_high_watermark           <= 32'd0;
      configuration_error_sticky       <= 1'b0;
      feeder_error_sticky              <= 1'b0;
      request_overflow_sticky          <= 1'b0;
      for (request_index = 0; request_index < REQUEST_DEPTH;
           request_index = request_index + 1) begin
        req_first_sequence[request_index]          <= 64'd0;
        req_first_timestamp[request_index]         <= 64'd0;
        req_center_timestamp_x2[request_index]     <= 65'd0;
        req_frame_index[request_index]             <= 64'd0;
        req_fft_size[request_index]                <= 13'd0;
        req_hop_size[request_index]                <= 13'd0;
        req_timestamp_step[request_index]          <= 32'd0;
        req_fft_encoding[request_index]            <= 8'd0;
        req_window_bypass[request_index]           <= 1'b1;
        req_window_id[request_index]               <= 16'd0;
        req_configuration_revision[request_index]  <= 32'd0;
        req_calibration_revision[request_index]    <= 32'd0;
        req_stft_revision[request_index]           <= 32'd0;
        req_product_revision[request_index]        <= 32'd0;
        req_discontinuity[request_index]           <= 1'b0;
      end
      for (summary_index = 0; summary_index < SUMMARY_DEPTH;
           summary_index = summary_index + 1) begin
        sum_center_timestamp_x2[summary_index] <= 65'd0;
        sum_frame_index[summary_index]         <= 64'd0;
        sum_hop_size[summary_index]            <= 13'd0;
        sum_timestamp_step[summary_index]      <= 32'd0;
        sum_window_id[summary_index]           <= 16'd0;
        sum_stft_revision[summary_index]       <= 32'd0;
        sum_window_clips[summary_index]        <= 32'd0;
        sum_feeder_error[summary_index]        <= 1'b0;
      end
    end else begin
      cfg_activation_missed <= 1'b0;
      if (cfg_applied_valid && cfg_applied_ready)
        cfg_applied_valid <= 1'b0;
      cfg_rejected           <= 1'b0;

      if (clear_diagnostics) begin
        accepted_source_samples         <= 64'd0;
        preconfiguration_drop_count     <= 64'd0;
        scheduled_frame_count           <= 64'd0;
        accepted_request_count          <= 64'd0;
        accepted_frame_samples          <= 64'd0;
        completed_frame_input_count     <= 64'd0;
        emitted_output_bins             <= 64'd0;
        completed_output_frames         <= 64'd0;
        configuration_reject_count      <= 64'd0;
        activation_missed_count         <= 64'd0;
        cfg_activation_missed_sticky    <= 1'b0;
        source_discontinuity_count      <= 64'd0;
        window_clipping_count           <= 64'd0;
        feeder_error_count              <= 64'd0;
        request_overflow_count          <= 64'd0;
        store_backpressure_cycles       <= 64'd0;
        request_backpressure_cycles     <= 64'd0;
        frame_input_backpressure_cycles <= 64'd0;
        output_backpressure_cycles      <= 64'd0;
        flush_drop_count                <= 64'd0;
        request_high_watermark          <= req_count;
        configuration_error_sticky      <= 1'b0;
        feeder_error_sticky             <= 1'b0;
        request_overflow_sticky         <= 1'b0;
      end else begin
        if (source_transfer)
          accepted_source_samples <= increment64(accepted_source_samples);
        if (preconfiguration_transfer) begin
          preconfiguration_drop_count <= increment64(preconfiguration_drop_count);
          configuration_error_sticky <= 1'b1;
        end
        if (request_push)
          scheduled_frame_count <= increment64(scheduled_frame_count);
        if (request_pop)
          accepted_request_count <= increment64(accepted_request_count);
        if (frame_transfer)
          accepted_frame_samples <= increment64(accepted_frame_samples);
        if (summary_push)
          completed_frame_input_count <= increment64(completed_frame_input_count);
        if (output_transfer)
          emitted_output_bins <= increment64(emitted_output_bins);
        if (summary_pop)
          completed_output_frames <= increment64(completed_output_frames);
        if (source_boundary &&
            (s_axis_discontinuity || metadata_boundary || timestamp_boundary))
          source_discontinuity_count <= increment64(source_discontinuity_count);
        if (frame_transfer && window_clipped)
          window_clipping_count <= increment64(window_clipping_count);
        if (summary_push && frame_error_next) begin
          feeder_error_count <= increment64(feeder_error_count);
          feeder_error_sticky <= 1'b1;
        end
        if (active_valid && s_axis_tvalid && !m_store_ready &&
            !source_boundary)
          store_backpressure_cycles <= increment64(store_backpressure_cycles);
        if (m_request_valid && !m_request_ready)
          request_backpressure_cycles <= increment64(request_backpressure_cycles);
        if (s_frame_tvalid && !s_frame_tready)
          frame_input_backpressure_cycles <=
            increment64(frame_input_backpressure_cycles);
        if (m_axis_tvalid && !m_axis_tready)
          output_backpressure_cycles <= increment64(output_backpressure_cycles);
        if (next_request_occupancy > request_high_watermark)
          request_high_watermark <= next_request_occupancy;
        if (flush && (req_count != 0 || frame_active || sum_count != 0 ||
                      fft_busy || scheduler_frame_valid))
          flush_drop_count <= increment64(flush_drop_count);
      end

      if (commit_transfer) begin
        if (!commit_configuration_valid) begin
          cfg_rejected <= 1'b1;
          configuration_error_sticky <= 1'b1;
          if (!clear_diagnostics)
            configuration_reject_count <= increment64(configuration_reject_count);
        end else if (!immediate_initial_activation) begin
          pending_valid                <= 1'b1;
          pending_next_safe_boundary   <=
            cfg_activation_timestamp == NEXT_SAFE_BOUNDARY_TIMESTAMP;
          pending_activation_timestamp <= cfg_activation_timestamp;
          pending_stft_revision        <= cfg_stft_revision;
          pending_product_revision     <= cfg_product_revision;
          pending_fft_size             <= cfg_fft_size;
          pending_hop_size             <= cfg_hop_size;
          pending_timestamp_step       <= cfg_input_timestamp_step;
          pending_fft_encoding         <= cfg_fft_encoding;
          pending_window_bypass        <= cfg_window_bypass;
          pending_window_id            <= cfg_window_id;
        end
      end

      if (immediate_initial_activation) begin
        active_valid            <= 1'b1;
        active_stft_revision    <= cfg_stft_revision;
        active_product_revision <= cfg_product_revision;
        active_fft_size         <= cfg_fft_size;
        active_hop_size         <= cfg_hop_size;
        active_timestamp_step   <= cfg_input_timestamp_step;
        active_fft_encoding     <= cfg_fft_encoding;
        active_window_bypass    <= cfg_window_bypass;
        active_window_id        <= cfg_window_id;
        cfg_applied_valid       <= 1'b1;
        cfg_applied_timestamp   <= 64'd0;
        cfg_applied_stft_revision <= cfg_stft_revision;
        frame_discontinuity_pending <= 1'b1;
      end

      if (source_boundary) begin
        boundary_prepared           <= 1'b1;
        epoch_valid                 <= 1'b0;
        last_timestamp_valid        <= 1'b0;
        frame_discontinuity_pending <= 1'b1;
        if (pending_activation) begin
          active_valid             <= 1'b1;
          active_stft_revision     <= pending_stft_revision;
          active_product_revision  <= pending_product_revision;
          active_fft_size          <= pending_fft_size;
          active_hop_size          <= pending_hop_size;
          active_timestamp_step    <= pending_timestamp_step;
          active_fft_encoding      <= pending_fft_encoding;
          active_window_bypass     <= pending_window_bypass;
          active_window_id         <= pending_window_id;
          pending_valid            <= 1'b0;
          pending_next_safe_boundary <= 1'b0;
          cfg_applied_valid        <= 1'b1;
          cfg_applied_timestamp    <= s_axis_sample_timestamp;
          cfg_applied_stft_revision <= pending_stft_revision;
        end
      end

      if (pending_skipped) begin
        // A finite activation target is exact.  Seeing a later timestamp
        // proves the request can no longer be honored; do not flush scheduler
        // history or alter any active product state.
        pending_valid             <= 1'b0;
        pending_next_safe_boundary <= 1'b0;
        cfg_activation_missed     <= 1'b1;
        cfg_activation_missed_sticky <= 1'b1;
        configuration_error_sticky <= 1'b1;
        if (!clear_diagnostics)
          activation_missed_count <= increment64(activation_missed_count);
      end

      if (source_transfer) begin
        boundary_prepared <= 1'b0;
        if (!epoch_valid) begin
          epoch_valid <= 1'b1;
          epoch_configuration_revision <= s_axis_configuration_revision;
          epoch_calibration_revision <= s_axis_calibration_revision;
        end
        last_timestamp_valid <= 1'b1;
        last_timestamp <= s_axis_sample_timestamp;
        last_store_sequence <= next_store_sequence;
        last_sample_timestamp <= s_axis_sample_timestamp;
        last_configuration_revision <= s_axis_configuration_revision;
        last_calibration_revision <= s_axis_calibration_revision;
        last_stft_revision <= active_stft_revision;
        last_product_revision <= active_product_revision;
        last_fft_size <= active_fft_size;
        last_hop_size <= active_hop_size;
        last_timestamp_step <= active_timestamp_step;
        last_fft_encoding <= active_fft_encoding;
        last_window_bypass <= active_window_bypass;
        last_window_id <= active_window_id;
        next_store_sequence <= next_store_sequence + 64'd1;
      end

      if (request_push) begin
        req_first_sequence[req_write_ptr] <=
          last_store_sequence - (last_fft_size - 1'b1);
        req_first_timestamp[req_write_ptr] <= calculated_first_timestamp;
        req_center_timestamp_x2[req_write_ptr] <=
          calculated_center_timestamp_x2;
        req_frame_index[req_write_ptr] <= next_frame_index;
        req_fft_size[req_write_ptr] <= last_fft_size;
        req_hop_size[req_write_ptr] <= last_hop_size;
        req_timestamp_step[req_write_ptr] <= last_timestamp_step;
        req_fft_encoding[req_write_ptr] <= last_fft_encoding;
        req_window_bypass[req_write_ptr] <= last_window_bypass;
        req_window_id[req_write_ptr] <= last_window_id;
        req_configuration_revision[req_write_ptr] <=
          last_configuration_revision;
        req_calibration_revision[req_write_ptr] <=
          last_calibration_revision;
        req_stft_revision[req_write_ptr] <= last_stft_revision;
        req_product_revision[req_write_ptr] <= last_product_revision;
        req_discontinuity[req_write_ptr] <= frame_discontinuity_pending;
        req_write_ptr <= increment_req_ptr(req_write_ptr);
        next_frame_index <= next_frame_index + 64'd1;
        // A boundary may coincide with retirement of the final old-epoch
        // scheduler pulse.  That old frame consumes the old pending flag; the
        // new epoch must still retain its own discontinuity for its first
        // complete frame.
        if (!source_boundary)
          frame_discontinuity_pending <= 1'b0;
      end else if (scheduler_frame_valid && !flush) begin
        request_overflow_sticky <= 1'b1;
        if (!clear_diagnostics)
          request_overflow_count <= increment64(request_overflow_count);
      end

      if (request_pop) begin
        frame_active                 <= 1'b1;
        frame_first_sequence         <= req_first_sequence[req_read_ptr];
        frame_first_timestamp        <= req_first_timestamp[req_read_ptr];
        frame_center_timestamp_x2    <= req_center_timestamp_x2[req_read_ptr];
        frame_number                 <= req_frame_index[req_read_ptr];
        frame_fft_size               <= req_fft_size[req_read_ptr];
        frame_hop_size               <= req_hop_size[req_read_ptr];
        frame_timestamp_step         <= req_timestamp_step[req_read_ptr];
        frame_fft_encoding           <= req_fft_encoding[req_read_ptr];
        frame_window_bypass          <= req_window_bypass[req_read_ptr];
        frame_window_id              <= req_window_id[req_read_ptr];
        frame_configuration_revision <=
          req_configuration_revision[req_read_ptr];
        frame_calibration_revision   <=
          req_calibration_revision[req_read_ptr];
        frame_stft_revision          <= req_stft_revision[req_read_ptr];
        frame_product_revision       <= req_product_revision[req_read_ptr];
        frame_discontinuity          <= req_discontinuity[req_read_ptr];
        frame_input_index            <= 13'd0;
        frame_window_clips           <= 32'd0;
        frame_feeder_error           <= 1'b0;
        req_read_ptr                 <= increment_req_ptr(req_read_ptr);
      end

      case ({request_push, request_pop})
        2'b10: req_count <= req_count + 1'b1;
        2'b01: req_count <= req_count - 1'b1;
        default: req_count <= req_count;
      endcase

      if (frame_transfer) begin
        frame_window_clips <= frame_clips_next;
        frame_feeder_error <= frame_error_next;
        if (frame_expected_last) begin
          frame_active <= 1'b0;
          frame_input_index <= 13'd0;
        end else begin
          frame_input_index <= frame_input_index + 1'b1;
        end
      end

      if (summary_push) begin
        sum_center_timestamp_x2[sum_write_ptr] <= frame_center_timestamp_x2;
        sum_frame_index[sum_write_ptr] <= frame_number;
        sum_hop_size[sum_write_ptr] <= frame_hop_size;
        sum_timestamp_step[sum_write_ptr] <= frame_timestamp_step;
        sum_window_id[sum_write_ptr] <= frame_window_id;
        sum_stft_revision[sum_write_ptr] <= frame_stft_revision;
        sum_window_clips[sum_write_ptr] <= frame_clips_next;
        sum_feeder_error[sum_write_ptr] <= frame_error_next;
        sum_write_ptr <= increment_sum_ptr(sum_write_ptr);
      end
      if (summary_pop)
        sum_read_ptr <= increment_sum_ptr(sum_read_ptr);
      case ({summary_push, summary_pop})
        2'b10: sum_count <= sum_count + 1'b1;
        2'b01: sum_count <= sum_count - 1'b1;
        default: sum_count <= sum_count;
      endcase

      if (flush) begin
        req_write_ptr               <= '0;
        req_read_ptr                <= '0;
        req_count                   <= '0;
        frame_active               <= 1'b0;
        frame_input_index          <= 13'd0;
        frame_window_clips         <= 32'd0;
        frame_feeder_error         <= 1'b0;
        sum_write_ptr              <= '0;
        sum_read_ptr               <= '0;
        sum_count                  <= '0;
        epoch_valid               <= 1'b0;
        last_timestamp_valid      <= 1'b0;
        boundary_prepared         <= 1'b0;
        frame_discontinuity_pending <= 1'b1;
      end

      if (!clear_diagnostics &&
          (scheduler_configuration_error || fft_configuration_error_count != 0))
        configuration_error_sticky <= 1'b1;
    end
  end
endmodule
