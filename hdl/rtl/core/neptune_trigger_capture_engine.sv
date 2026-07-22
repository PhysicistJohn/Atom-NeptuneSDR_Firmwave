// SPDX-License-Identifier: MIT
// Board-independent, TX-independent triggered-capture control and stream seam.
//
// This module deliberately does not instantiate an AXI HP port or assume a
// board DDR topology.  It owns the circular sample indices and freezes the
// retained window, while a revision-matched memory bridge owns storage:
//
//   accepted sample -> mem_wr_* command/record
//   frozen capture  -> mem_rd_cmd_* -> mem_rd_rsp_* -> m_capture_*
//
// The bridge must commit a write exactly when mem_wr_valid && mem_wr_ready,
// hold read responses while mem_rd_rsp_ready is low, and return the capture ID
// and index from the corresponding read command.  At most one read is
// outstanding.  Ordinary ready/valid stalls are not sample loss; a
// non-backpressurable ingress must assert source_overflow_event if its elastic
// buffer actually loses a sample.
module neptune_trigger_capture_engine #(
  parameter integer RING_SAMPLES = 1048576
) (
  input  logic        clk,
  input  logic        rst_n,

  // Atomic arm command. A command is accepted only while idle. Invalid
  // commands are rejected without entering the armed state.
  input  logic        cfg_valid,
  output logic        cfg_ready,
  input  logic [31:0] cfg_capture_id,
  input  logic [31:0] cfg_pretrigger_samples,
  input  logic [31:0] cfg_posttrigger_samples,
  input  logic [3:0]  cfg_trigger_enable_mask,
  input  logic [63:0] cfg_trigger_timestamp,
  input  logic        cfg_sample_source, // 0: immutable raw, 1: corrected
  input  logic [7:0]  cfg_sample_format, // 1: S16, 2: S12P, 3: S8
  input  logic [3:0]  cfg_channel_mask,
  input  logic [31:0] cfg_capture_revision,
  input  logic [31:0] cfg_detector_id,
  input  logic [31:0] cfg_gpio_index,
  input  logic        abort_capture,
  input  logic        release_capture,
  input  logic        clear_diagnostics,

  // Trigger events are latched while armed. Timestamp triggering is evaluated
  // only against an accepted sample and requires exact equality.
  input  logic        trigger_software,
  input  logic        trigger_detector,
  input  logic        trigger_gpio,

  // One coherent complex-sample period. Both source representations share the
  // same metadata; cfg_sample_source chooses the bytes written to the ring.
  input  logic        s_valid,
  output logic        s_ready,
  input  logic [63:0] s_raw_data,
  input  logic [63:0] s_corrected_data,
  input  logic [63:0] s_timestamp,
  input  logic [31:0] s_config_revision,
  input  logic [31:0] s_calibration_revision,
  input  logic [31:0] s_device_state_revision,
  input  logic [31:0] s_discontinuity_revision,
  input  logic [31:0] s_flags,
  input  logic        s_discontinuity,

  // Explicit loss/error contacts from the non-backpressurable ingress and the
  // eventual AXI/DDR write bridge. Either invalidates an active capture.
  input  logic        source_overflow_event,
  input  logic        mem_wr_error,

  // Per-sample circular write seam. Index values are in [0, RING_SAMPLES).
  output logic        mem_wr_valid,
  input  logic        mem_wr_ready,
  output logic [31:0] mem_wr_capture_id,
  output logic [31:0] mem_wr_index,
  output logic [63:0] mem_wr_data,
  output logic [63:0] mem_wr_timestamp,
  output logic [31:0] mem_wr_config_revision,
  output logic [31:0] mem_wr_calibration_revision,
  output logic [31:0] mem_wr_device_state_revision,
  output logic [31:0] mem_wr_discontinuity_revision,
  output logic [31:0] mem_wr_flags,
  output logic        mem_wr_sample_source,
  output logic [7:0]  mem_wr_sample_format,
  output logic [3:0]  mem_wr_channel_mask,

  // Frozen-ring read command and tagged response seam. The bridge must not
  // return a response in the same cycle that its command is accepted.
  output logic        mem_rd_cmd_valid,
  input  logic        mem_rd_cmd_ready,
  output logic [31:0] mem_rd_cmd_capture_id,
  output logic [31:0] mem_rd_cmd_index,
  input  logic        mem_rd_rsp_valid,
  output logic        mem_rd_rsp_ready,
  input  logic        mem_rd_rsp_error,
  input  logic [31:0] mem_rd_rsp_capture_id,
  input  logic [31:0] mem_rd_rsp_index,
  input  logic [63:0] mem_rd_rsp_data,
  input  logic [63:0] mem_rd_rsp_timestamp,
  input  logic [31:0] mem_rd_rsp_config_revision,
  input  logic [31:0] mem_rd_rsp_calibration_revision,
  input  logic [31:0] mem_rd_rsp_device_state_revision,
  input  logic [31:0] mem_rd_rsp_discontinuity_revision,
  input  logic [31:0] mem_rd_rsp_flags,

  // Descriptor is held until accepted and always precedes sample readout.
  output logic        capture_desc_valid,
  input  logic        capture_desc_ready,
  output logic [31:0] capture_desc_id,
  output logic [31:0] capture_desc_revision,
  output logic [7:0]  capture_desc_trigger_source,
  output logic [63:0] capture_desc_trigger_timestamp,
  output logic [63:0] capture_desc_first_timestamp,
  output logic [31:0] capture_desc_start_index,
  output logic [31:0] capture_desc_pretrigger_samples,
  output logic [31:0] capture_desc_posttrigger_samples,
  output logic [31:0] capture_desc_sample_count,
  output logic        capture_desc_sample_source,
  output logic [7:0]  capture_desc_sample_format,
  output logic [3:0]  capture_desc_channel_mask,
  output logic [31:0] capture_desc_detector_id,
  output logic [31:0] capture_desc_gpio_index,
  output logic [31:0] capture_desc_config_revision,
  output logic [31:0] capture_desc_calibration_revision,
  output logic [31:0] capture_desc_device_state_revision,
  output logic [31:0] capture_desc_discontinuity_revision,
  output logic [31:0] capture_desc_trigger_flags,

  // Capture records are returned in logical time order, not physical ring
  // order. All fields remain stable while m_capture_ready is low because the
  // response ready is propagated to the external memory bridge.
  output logic        m_capture_valid,
  input  logic        m_capture_ready,
  output logic        m_capture_first,
  output logic        m_capture_last,
  output logic [31:0] m_capture_offset,
  output logic [31:0] m_capture_ring_index,
  output logic [63:0] m_capture_data,
  output logic [63:0] m_capture_timestamp,
  output logic [31:0] m_capture_config_revision,
  output logic [31:0] m_capture_calibration_revision,
  output logic [31:0] m_capture_device_state_revision,
  output logic [31:0] m_capture_discontinuity_revision,
  output logic [31:0] m_capture_flags,

  output logic        armed,
  output logic        primed,
  output logic        capture_active,
  output logic        capture_complete,
  output logic        capture_error,
  output logic        capture_done_pulse,
  output logic        readout_done_pulse,
  output logic [31:0] write_index,
  output logic [7:0]  error_code,
  output logic        configuration_error,
  output logic        overflow_sticky,
  output logic        discontinuity_sticky,
  output logic        memory_error_sticky,
  output logic [63:0] overflow_count,
  output logic [63:0] discontinuity_count
);
  localparam logic [3:0] TRIGGER_MASK_SOFTWARE  = 4'b0001;
  localparam logic [3:0] TRIGGER_MASK_DETECTOR  = 4'b0010;
  localparam logic [3:0] TRIGGER_MASK_GPIO      = 4'b0100;
  localparam logic [3:0] TRIGGER_MASK_TIMESTAMP = 4'b1000;

  localparam logic [7:0] TRIGGER_SOURCE_SOFTWARE  = 8'd1;
  localparam logic [7:0] TRIGGER_SOURCE_DETECTOR  = 8'd2;
  localparam logic [7:0] TRIGGER_SOURCE_GPIO      = 8'd3;
  localparam logic [7:0] TRIGGER_SOURCE_TIMESTAMP = 8'd4;

  localparam logic [7:0] FORMAT_S16  = 8'd1;
  localparam logic [7:0] FORMAT_S12P = 8'd2;
  localparam logic [7:0] FORMAT_S8   = 8'd3;

  localparam logic [7:0] ERROR_NONE               = 8'd0;
  localparam logic [7:0] ERROR_CONFIGURATION      = 8'd1;
  localparam logic [7:0] ERROR_SOURCE_OVERFLOW    = 8'd2;
  localparam logic [7:0] ERROR_SAMPLE_DISCONTINUITY = 8'd3;
  localparam logic [7:0] ERROR_TIMESTAMP_GAP      = 8'd4;
  localparam logic [7:0] ERROR_TIMESTAMP_MISSED   = 8'd5;
  localparam logic [7:0] ERROR_MEMORY_WRITE       = 8'd6;
  localparam logic [7:0] ERROR_MEMORY_READ        = 8'd7;
  localparam logic [7:0] ERROR_MEMORY_ORDER       = 8'd8;

  localparam logic [2:0] STATE_IDLE       = 3'd0;
  localparam logic [2:0] STATE_ARMED      = 3'd1;
  localparam logic [2:0] STATE_POST       = 3'd2;
  localparam logic [2:0] STATE_DESCRIPTOR = 3'd3;
  localparam logic [2:0] STATE_READOUT    = 3'd4;
  localparam logic [2:0] STATE_HOLD       = 3'd5;
  localparam logic [2:0] STATE_ERROR      = 3'd6;

  logic [2:0] state;

  logic [31:0] active_capture_id;
  logic [31:0] active_pretrigger_samples;
  logic [31:0] active_posttrigger_samples;
  logic [3:0]  active_trigger_enable_mask;
  logic [63:0] active_trigger_timestamp;
  logic        active_sample_source;
  logic [7:0]  active_sample_format;
  logic [3:0]  active_channel_mask;
  logic [31:0] active_capture_revision;
  logic [31:0] active_detector_id;
  logic [31:0] active_gpio_index;

  logic [31:0] history_count;
  logic [31:0] post_remaining;
  logic        timestamp_seen;
  logic [63:0] last_timestamp;
  logic        pending_software;
  logic        pending_detector;
  logic        pending_gpio;

  logic        rd_outstanding;
  logic [31:0] rd_completed_count;
  logic [31:0] rd_expected_capture_id;
  logic [31:0] rd_expected_index;

  logic [33:0] configured_window;
  logic        config_is_valid;
  logic        write_state;
  logic        sample_timestamp_contiguous;
  logic        input_integrity_fault;
  logic        effective_software;
  logic        effective_detector;
  logic        effective_gpio;
  logic        event_trigger_available;
  logic        timestamp_equal;
  logic        timestamp_late;
  logic        timestamp_missed;
  logic        write_accept;
  logic        trigger_fire;
  logic [7:0]  selected_trigger_source;
  logic [31:0] selected_start_index;
  logic [31:0] next_write_index;
  logic [31:0] next_read_index;
  logic        read_response_identity_valid;
  logic        read_response_accept;

  function automatic logic [31:0] increment_ring_index(
    input logic [31:0] index
  );
    begin
      if (index + 32'd1 == RING_SAMPLES)
        increment_ring_index = 32'd0;
      else
        increment_ring_index = index + 32'd1;
    end
  endfunction

  function automatic logic [31:0] subtract_ring_index(
    input logic [31:0] index,
    input logic [31:0] amount
  );
    logic [32:0] extended;
    begin
      if (index >= amount)
        subtract_ring_index = index - amount;
      else begin
        extended = {1'b0, index} + RING_SAMPLES - {1'b0, amount};
        subtract_ring_index = extended[31:0];
      end
    end
  endfunction

  function automatic logic [31:0] add_ring_index(
    input logic [31:0] index,
    input logic [31:0] amount
  );
    logic [32:0] extended;
    begin
      extended = {1'b0, index} + {1'b0, amount};
      if (extended >= RING_SAMPLES)
        add_ring_index = extended - RING_SAMPLES;
      else
        add_ring_index = extended[31:0];
    end
  endfunction

  always_comb begin
    configured_window = {2'b00, cfg_pretrigger_samples} +
                        {2'b00, cfg_posttrigger_samples} + 34'd1;
    config_is_valid = cfg_capture_id != 32'd0 &&
                      cfg_trigger_enable_mask != 4'd0 &&
                      cfg_channel_mask != 4'd0 &&
                      (cfg_sample_format == FORMAT_S16 ||
                       cfg_sample_format == FORMAT_S12P ||
                       cfg_sample_format == FORMAT_S8) &&
                      configured_window <= RING_SAMPLES;

    cfg_ready = state == STATE_IDLE;
    armed = state == STATE_ARMED;
    primed = state == STATE_ARMED &&
             history_count >= active_pretrigger_samples;
    capture_active = state == STATE_ARMED || state == STATE_POST;
    capture_complete = state == STATE_DESCRIPTOR ||
                       state == STATE_READOUT || state == STATE_HOLD;
    capture_error = state == STATE_ERROR;
    write_state = state == STATE_ARMED || state == STATE_POST;

    effective_software = pending_software || trigger_software;
    effective_detector = pending_detector || trigger_detector;
    effective_gpio = pending_gpio || trigger_gpio;
    event_trigger_available = primed &&
      (((active_trigger_enable_mask & TRIGGER_MASK_SOFTWARE) != 0 &&
        effective_software) ||
       ((active_trigger_enable_mask & TRIGGER_MASK_DETECTOR) != 0 &&
        effective_detector) ||
       ((active_trigger_enable_mask & TRIGGER_MASK_GPIO) != 0 &&
        effective_gpio));
    timestamp_equal = s_timestamp == active_trigger_timestamp;
    timestamp_late = s_timestamp > active_trigger_timestamp;

    sample_timestamp_contiguous = !timestamp_seen ||
                                  s_timestamp == last_timestamp + 64'd1;
    input_integrity_fault = s_valid && write_state &&
                            (s_discontinuity ||
                             !sample_timestamp_contiguous);

    // An enabled timestamp trigger is fail-closed if its exact sample is
    // skipped or arrives before enough pre-trigger history exists. A same-beat
    // software/detector/GPIO event wins according to the documented priority.
    timestamp_missed = state == STATE_ARMED && s_valid && mem_wr_ready &&
      !source_overflow_event && !mem_wr_error && !input_integrity_fault &&
      !event_trigger_available &&
      ((active_trigger_enable_mask & TRIGGER_MASK_TIMESTAMP) != 0) &&
      (timestamp_late || (timestamp_equal && !primed));

    mem_wr_valid = write_state && s_valid && !source_overflow_event &&
                   !mem_wr_error && !input_integrity_fault &&
                   !timestamp_missed;
    s_ready = write_state && mem_wr_ready && !source_overflow_event &&
              !mem_wr_error && !input_integrity_fault &&
              !timestamp_missed;
    write_accept = mem_wr_valid && mem_wr_ready;

    trigger_fire = state == STATE_ARMED && write_accept &&
      (event_trigger_available ||
       (((active_trigger_enable_mask & TRIGGER_MASK_TIMESTAMP) != 0) &&
        timestamp_equal && primed));

    if ((active_trigger_enable_mask & TRIGGER_MASK_SOFTWARE) != 0 &&
        effective_software)
      selected_trigger_source = TRIGGER_SOURCE_SOFTWARE;
    else if ((active_trigger_enable_mask & TRIGGER_MASK_DETECTOR) != 0 &&
             effective_detector)
      selected_trigger_source = TRIGGER_SOURCE_DETECTOR;
    else if ((active_trigger_enable_mask & TRIGGER_MASK_GPIO) != 0 &&
             effective_gpio)
      selected_trigger_source = TRIGGER_SOURCE_GPIO;
    else
      selected_trigger_source = TRIGGER_SOURCE_TIMESTAMP;

    selected_start_index = subtract_ring_index(
      write_index, active_pretrigger_samples);
    next_write_index = increment_ring_index(write_index);
    next_read_index = add_ring_index(capture_desc_start_index,
                                     rd_completed_count);

    mem_wr_capture_id = active_capture_id;
    mem_wr_index = write_index;
    mem_wr_data = active_sample_source ? s_corrected_data : s_raw_data;
    mem_wr_timestamp = s_timestamp;
    mem_wr_config_revision = s_config_revision;
    mem_wr_calibration_revision = s_calibration_revision;
    mem_wr_device_state_revision = s_device_state_revision;
    mem_wr_discontinuity_revision = s_discontinuity_revision;
    mem_wr_flags = s_flags;
    mem_wr_sample_source = active_sample_source;
    mem_wr_sample_format = active_sample_format;
    mem_wr_channel_mask = active_channel_mask;

    mem_rd_cmd_valid = state == STATE_READOUT && !rd_outstanding &&
                       rd_completed_count < capture_desc_sample_count;
    mem_rd_cmd_capture_id = capture_desc_id;
    mem_rd_cmd_index = next_read_index;

    read_response_identity_valid = rd_outstanding &&
      mem_rd_rsp_capture_id == rd_expected_capture_id &&
      mem_rd_rsp_index == rd_expected_index;
    m_capture_valid = state == STATE_READOUT && mem_rd_rsp_valid &&
                      !mem_rd_rsp_error &&
                      read_response_identity_valid;
    mem_rd_rsp_ready = state != STATE_READOUT || !mem_rd_rsp_valid ||
                       mem_rd_rsp_error || !read_response_identity_valid ||
                       m_capture_ready;
    read_response_accept = m_capture_valid && m_capture_ready;

    m_capture_first = rd_completed_count == 32'd0;
    m_capture_last = rd_completed_count + 32'd1 ==
                     capture_desc_sample_count;
    m_capture_offset = rd_completed_count;
    m_capture_ring_index = mem_rd_rsp_index;
    m_capture_data = mem_rd_rsp_data;
    m_capture_timestamp = mem_rd_rsp_timestamp;
    m_capture_config_revision = mem_rd_rsp_config_revision;
    m_capture_calibration_revision = mem_rd_rsp_calibration_revision;
    m_capture_device_state_revision = mem_rd_rsp_device_state_revision;
    m_capture_discontinuity_revision =
      mem_rd_rsp_discontinuity_revision;
    m_capture_flags = mem_rd_rsp_flags;

    capture_desc_valid = state == STATE_DESCRIPTOR;
  end

  initial begin
    if (RING_SAMPLES <= 0 || RING_SAMPLES > 32'hffff_ffff)
      $fatal(1, "RING_SAMPLES must be between 1 and 2^32-1");
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state                                  <= STATE_IDLE;
      active_capture_id                      <= 32'd0;
      active_pretrigger_samples              <= 32'd0;
      active_posttrigger_samples             <= 32'd0;
      active_trigger_enable_mask             <= 4'd0;
      active_trigger_timestamp               <= 64'd0;
      active_sample_source                   <= 1'b0;
      active_sample_format                   <= FORMAT_S16;
      active_channel_mask                    <= 4'd0;
      active_capture_revision                <= 32'd0;
      active_detector_id                     <= 32'd0;
      active_gpio_index                      <= 32'd0;
      history_count                          <= 32'd0;
      post_remaining                         <= 32'd0;
      timestamp_seen                         <= 1'b0;
      last_timestamp                         <= 64'd0;
      pending_software                       <= 1'b0;
      pending_detector                       <= 1'b0;
      pending_gpio                           <= 1'b0;
      rd_outstanding                         <= 1'b0;
      rd_completed_count                     <= 32'd0;
      rd_expected_capture_id                 <= 32'd0;
      rd_expected_index                      <= 32'd0;
      capture_desc_id                        <= 32'd0;
      capture_desc_revision                  <= 32'd0;
      capture_desc_trigger_source            <= 8'd0;
      capture_desc_trigger_timestamp         <= 64'd0;
      capture_desc_first_timestamp           <= 64'd0;
      capture_desc_start_index               <= 32'd0;
      capture_desc_pretrigger_samples        <= 32'd0;
      capture_desc_posttrigger_samples       <= 32'd0;
      capture_desc_sample_count              <= 32'd0;
      capture_desc_sample_source             <= 1'b0;
      capture_desc_sample_format             <= FORMAT_S16;
      capture_desc_channel_mask              <= 4'd0;
      capture_desc_detector_id               <= 32'd0;
      capture_desc_gpio_index                <= 32'd0;
      capture_desc_config_revision           <= 32'd0;
      capture_desc_calibration_revision      <= 32'd0;
      capture_desc_device_state_revision     <= 32'd0;
      capture_desc_discontinuity_revision    <= 32'd0;
      capture_desc_trigger_flags             <= 32'd0;
      capture_done_pulse                     <= 1'b0;
      readout_done_pulse                     <= 1'b0;
      write_index                            <= 32'd0;
      error_code                             <= ERROR_NONE;
      configuration_error                    <= 1'b0;
      overflow_sticky                        <= 1'b0;
      discontinuity_sticky                   <= 1'b0;
      memory_error_sticky                    <= 1'b0;
      overflow_count                         <= 64'd0;
      discontinuity_count                    <= 64'd0;
    end else begin
      capture_done_pulse <= 1'b0;
      readout_done_pulse <= 1'b0;

      if (clear_diagnostics) begin
        configuration_error  <= 1'b0;
        overflow_sticky      <= 1'b0;
        discontinuity_sticky <= 1'b0;
        memory_error_sticky  <= 1'b0;
        overflow_count       <= 64'd0;
        discontinuity_count  <= 64'd0;
      end

      // Diagnostics remain meaningful outside an active capture, while only
      // an active write session is invalidated by source loss.
      if (source_overflow_event) begin
        overflow_sticky <= 1'b1;
        if (overflow_count != 64'hffff_ffff_ffff_ffff)
          overflow_count <= overflow_count + 64'd1;
      end
      // Read-response sidebands are meaningful only while VALID is asserted.
      // Treating an idle bridge's don't-care error bit as a response would
      // create a false capture failure before any memory beat exists.
      if (mem_wr_error || (mem_rd_rsp_valid && mem_rd_rsp_error)) begin
        memory_error_sticky <= 1'b1;
      end

      if (abort_capture && (state == STATE_ARMED || state == STATE_POST)) begin
        state              <= STATE_IDLE;
        history_count      <= 32'd0;
        timestamp_seen     <= 1'b0;
        pending_software   <= 1'b0;
        pending_detector   <= 1'b0;
        pending_gpio       <= 1'b0;
        rd_outstanding     <= 1'b0;
        rd_completed_count <= 32'd0;
        error_code         <= ERROR_NONE;
      end else if (release_capture &&
                   (state == STATE_HOLD || state == STATE_ERROR)) begin
        state              <= STATE_IDLE;
        history_count      <= 32'd0;
        timestamp_seen     <= 1'b0;
        pending_software   <= 1'b0;
        pending_detector   <= 1'b0;
        pending_gpio       <= 1'b0;
        rd_outstanding     <= 1'b0;
        rd_completed_count <= 32'd0;
        error_code         <= ERROR_NONE;
      end else if (capture_active && source_overflow_event) begin
        state      <= STATE_ERROR;
        error_code <= ERROR_SOURCE_OVERFLOW;
      end else if (capture_active && mem_wr_error) begin
        state               <= STATE_ERROR;
        error_code          <= ERROR_MEMORY_WRITE;
        memory_error_sticky <= 1'b1;
      end else if (capture_active && s_valid && s_discontinuity) begin
        state                    <= STATE_ERROR;
        error_code               <= ERROR_SAMPLE_DISCONTINUITY;
        discontinuity_sticky     <= 1'b1;
        if (discontinuity_count != 64'hffff_ffff_ffff_ffff)
          discontinuity_count <= discontinuity_count + 64'd1;
      end else if (capture_active && s_valid &&
                   !sample_timestamp_contiguous) begin
        state                    <= STATE_ERROR;
        error_code               <= ERROR_TIMESTAMP_GAP;
        discontinuity_sticky     <= 1'b1;
        if (discontinuity_count != 64'hffff_ffff_ffff_ffff)
          discontinuity_count <= discontinuity_count + 64'd1;
      end else if (timestamp_missed) begin
        state                    <= STATE_ERROR;
        error_code               <= ERROR_TIMESTAMP_MISSED;
        discontinuity_sticky     <= 1'b1;
        if (discontinuity_count != 64'hffff_ffff_ffff_ffff)
          discontinuity_count <= discontinuity_count + 64'd1;
      end else begin
        if (state == STATE_ARMED) begin
          if (trigger_software)
            pending_software <= 1'b1;
          if (trigger_detector)
            pending_detector <= 1'b1;
          if (trigger_gpio)
            pending_gpio <= 1'b1;
        end

        case (state)
          STATE_IDLE: begin
            if (cfg_valid) begin
              if (config_is_valid) begin
                state                      <= STATE_ARMED;
                active_capture_id          <= cfg_capture_id;
                active_pretrigger_samples  <= cfg_pretrigger_samples;
                active_posttrigger_samples <= cfg_posttrigger_samples;
                active_trigger_enable_mask <= cfg_trigger_enable_mask;
                active_trigger_timestamp   <= cfg_trigger_timestamp;
                active_sample_source       <= cfg_sample_source;
                active_sample_format       <= cfg_sample_format;
                active_channel_mask        <= cfg_channel_mask;
                active_capture_revision    <= cfg_capture_revision;
                active_detector_id         <= cfg_detector_id;
                active_gpio_index          <= cfg_gpio_index;
                history_count              <= 32'd0;
                post_remaining             <= 32'd0;
                timestamp_seen             <= 1'b0;
                pending_software           <= 1'b0;
                pending_detector           <= 1'b0;
                pending_gpio               <= 1'b0;
                rd_outstanding             <= 1'b0;
                rd_completed_count         <= 32'd0;
                error_code                 <= ERROR_NONE;
                configuration_error        <= 1'b0;
              end else begin
                error_code          <= ERROR_CONFIGURATION;
                configuration_error <= 1'b1;
              end
            end
          end

          STATE_ARMED: begin
            if (write_accept) begin
              write_index    <= next_write_index;
              timestamp_seen <= 1'b1;
              last_timestamp <= s_timestamp;
              if (trigger_fire) begin
                capture_desc_id <= active_capture_id;
                capture_desc_revision <= active_capture_revision;
                capture_desc_trigger_source <= selected_trigger_source;
                capture_desc_trigger_timestamp <= s_timestamp;
                capture_desc_first_timestamp <=
                  s_timestamp - active_pretrigger_samples;
                capture_desc_start_index <= selected_start_index;
                capture_desc_pretrigger_samples <=
                  active_pretrigger_samples;
                capture_desc_posttrigger_samples <=
                  active_posttrigger_samples;
                capture_desc_sample_count <= active_pretrigger_samples +
                  active_posttrigger_samples + 32'd1;
                capture_desc_sample_source <= active_sample_source;
                capture_desc_sample_format <= active_sample_format;
                capture_desc_channel_mask <= active_channel_mask;
                capture_desc_detector_id <= active_detector_id;
                capture_desc_gpio_index <= active_gpio_index;
                capture_desc_config_revision <= s_config_revision;
                capture_desc_calibration_revision <=
                  s_calibration_revision;
                capture_desc_device_state_revision <=
                  s_device_state_revision;
                capture_desc_discontinuity_revision <=
                  s_discontinuity_revision;
                capture_desc_trigger_flags <= s_flags;
                pending_software <= 1'b0;
                pending_detector <= 1'b0;
                pending_gpio <= 1'b0;
                if (active_posttrigger_samples == 0) begin
                  state              <= STATE_DESCRIPTOR;
                  capture_done_pulse <= 1'b1;
                end else begin
                  state          <= STATE_POST;
                  post_remaining <= active_posttrigger_samples;
                end
              end else if (history_count < RING_SAMPLES) begin
                history_count <= history_count + 32'd1;
              end
            end
          end

          STATE_POST: begin
            if (write_accept) begin
              write_index    <= next_write_index;
              timestamp_seen <= 1'b1;
              last_timestamp <= s_timestamp;
              if (post_remaining == 32'd1) begin
                post_remaining     <= 32'd0;
                state              <= STATE_DESCRIPTOR;
                capture_done_pulse <= 1'b1;
              end else begin
                post_remaining <= post_remaining - 32'd1;
              end
            end
          end

          STATE_DESCRIPTOR: begin
            if (capture_desc_valid && capture_desc_ready) begin
              state              <= STATE_READOUT;
              rd_outstanding     <= 1'b0;
              rd_completed_count <= 32'd0;
            end
          end

          STATE_READOUT: begin
            if (mem_rd_rsp_valid && mem_rd_rsp_error) begin
              state               <= STATE_ERROR;
              error_code          <= ERROR_MEMORY_READ;
              rd_outstanding      <= 1'b0;
              memory_error_sticky <= 1'b1;
            end else if (mem_rd_rsp_valid &&
                         !read_response_identity_valid) begin
              state               <= STATE_ERROR;
              error_code          <= ERROR_MEMORY_ORDER;
              rd_outstanding      <= 1'b0;
              memory_error_sticky <= 1'b1;
            end else begin
              if (mem_rd_cmd_valid && mem_rd_cmd_ready) begin
                rd_outstanding         <= 1'b1;
                rd_expected_capture_id <= mem_rd_cmd_capture_id;
                rd_expected_index      <= mem_rd_cmd_index;
              end
              if (read_response_accept) begin
                rd_outstanding <= 1'b0;
                if (m_capture_last) begin
                  state                  <= STATE_HOLD;
                  readout_done_pulse     <= 1'b1;
                end else begin
                  rd_completed_count <= rd_completed_count + 32'd1;
                end
              end
            end
          end

          STATE_HOLD: begin
            // The external ring remains frozen until release_capture.
          end

          STATE_ERROR: begin
            // Fail closed. No writes, descriptors, or read commands are
            // emitted until software explicitly releases the failed capture.
            rd_outstanding <= 1'b0;
          end

          default: begin
            state      <= STATE_ERROR;
            error_code <= ERROR_CONFIGURATION;
          end
        endcase
      end
    end
  end
endmodule
