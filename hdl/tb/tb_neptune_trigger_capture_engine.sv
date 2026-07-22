`timescale 1ns/1ps

module tb_neptune_trigger_capture_engine;
  localparam integer RING_SAMPLES = 8;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  logic cfg_valid = 1'b0;
  logic cfg_ready;
  logic [31:0] cfg_capture_id = 32'd0;
  logic [31:0] cfg_pretrigger_samples = 32'd0;
  logic [31:0] cfg_posttrigger_samples = 32'd0;
  logic [3:0] cfg_trigger_enable_mask = 4'd0;
  logic [63:0] cfg_trigger_timestamp = 64'd0;
  logic cfg_sample_source = 1'b0;
  logic [7:0] cfg_sample_format = 8'd1;
  logic [3:0] cfg_channel_mask = 4'd1;
  logic [31:0] cfg_capture_revision = 32'd0;
  logic [31:0] cfg_detector_id = 32'd0;
  logic [31:0] cfg_gpio_index = 32'd0;
  logic abort_capture = 1'b0;
  logic release_capture = 1'b0;
  logic clear_diagnostics = 1'b0;
  logic trigger_software = 1'b0;
  logic trigger_detector = 1'b0;
  logic trigger_gpio = 1'b0;

  logic s_valid = 1'b0;
  logic s_ready;
  logic [63:0] s_raw_data = 64'd0;
  logic [63:0] s_corrected_data = 64'd0;
  logic [63:0] s_timestamp = 64'd0;
  logic [31:0] s_config_revision = 32'd0;
  logic [31:0] s_calibration_revision = 32'd0;
  logic [31:0] s_device_state_revision = 32'd0;
  logic [31:0] s_discontinuity_revision = 32'd0;
  logic [31:0] s_flags = 32'd0;
  logic s_discontinuity = 1'b0;
  logic source_overflow_event = 1'b0;
  logic mem_wr_error = 1'b0;

  logic mem_wr_valid;
  logic mem_wr_ready = 1'b1;
  logic [31:0] mem_wr_capture_id;
  logic [31:0] mem_wr_index;
  logic [63:0] mem_wr_data;
  logic [63:0] mem_wr_timestamp;
  logic [31:0] mem_wr_config_revision;
  logic [31:0] mem_wr_calibration_revision;
  logic [31:0] mem_wr_device_state_revision;
  logic [31:0] mem_wr_discontinuity_revision;
  logic [31:0] mem_wr_flags;
  logic mem_wr_sample_source;
  logic [7:0] mem_wr_sample_format;
  logic [3:0] mem_wr_channel_mask;

  logic mem_rd_cmd_valid;
  logic mem_rd_cmd_ready = 1'b1;
  logic [31:0] mem_rd_cmd_capture_id;
  logic [31:0] mem_rd_cmd_index;
  logic mem_rd_rsp_valid = 1'b0;
  logic mem_rd_rsp_ready;
  logic mem_rd_rsp_error = 1'b0;
  logic [31:0] mem_rd_rsp_capture_id = 32'd0;
  logic [31:0] mem_rd_rsp_index = 32'd0;
  logic [63:0] mem_rd_rsp_data = 64'd0;
  logic [63:0] mem_rd_rsp_timestamp = 64'd0;
  logic [31:0] mem_rd_rsp_config_revision = 32'd0;
  logic [31:0] mem_rd_rsp_calibration_revision = 32'd0;
  logic [31:0] mem_rd_rsp_device_state_revision = 32'd0;
  logic [31:0] mem_rd_rsp_discontinuity_revision = 32'd0;
  logic [31:0] mem_rd_rsp_flags = 32'd0;

  logic capture_desc_valid;
  logic capture_desc_ready = 1'b0;
  logic [31:0] capture_desc_id;
  logic [31:0] capture_desc_revision;
  logic [7:0] capture_desc_trigger_source;
  logic [63:0] capture_desc_trigger_timestamp;
  logic [63:0] capture_desc_first_timestamp;
  logic [31:0] capture_desc_start_index;
  logic [31:0] capture_desc_pretrigger_samples;
  logic [31:0] capture_desc_posttrigger_samples;
  logic [31:0] capture_desc_sample_count;
  logic capture_desc_sample_source;
  logic [7:0] capture_desc_sample_format;
  logic [3:0] capture_desc_channel_mask;
  logic [31:0] capture_desc_detector_id;
  logic [31:0] capture_desc_gpio_index;
  logic [31:0] capture_desc_config_revision;
  logic [31:0] capture_desc_calibration_revision;
  logic [31:0] capture_desc_device_state_revision;
  logic [31:0] capture_desc_discontinuity_revision;
  logic [31:0] capture_desc_trigger_flags;

  logic m_capture_valid;
  logic m_capture_ready = 1'b0;
  logic m_capture_first;
  logic m_capture_last;
  logic [31:0] m_capture_offset;
  logic [31:0] m_capture_ring_index;
  logic [63:0] m_capture_data;
  logic [63:0] m_capture_timestamp;
  logic [31:0] m_capture_config_revision;
  logic [31:0] m_capture_calibration_revision;
  logic [31:0] m_capture_device_state_revision;
  logic [31:0] m_capture_discontinuity_revision;
  logic [31:0] m_capture_flags;

  logic armed;
  logic primed;
  logic capture_active;
  logic capture_complete;
  logic capture_error;
  logic capture_done_pulse;
  logic readout_done_pulse;
  logic [31:0] write_index;
  logic [7:0] error_code;
  logic configuration_error;
  logic overflow_sticky;
  logic discontinuity_sticky;
  logic memory_error_sticky;
  logic [63:0] overflow_count;
  logic [63:0] discontinuity_count;

  logic [31:0] ring_capture_id [0:RING_SAMPLES-1];
  logic [63:0] ring_data [0:RING_SAMPLES-1];
  logic [63:0] ring_timestamp [0:RING_SAMPLES-1];
  logic [31:0] ring_config_revision [0:RING_SAMPLES-1];
  logic [31:0] ring_calibration_revision [0:RING_SAMPLES-1];
  logic [31:0] ring_device_state_revision [0:RING_SAMPLES-1];
  logic [31:0] ring_discontinuity_revision [0:RING_SAMPLES-1];
  logic [31:0] ring_flags [0:RING_SAMPLES-1];

  logic response_pending = 1'b0;
  logic [31:0] pending_read_capture_id = 32'd0;
  logic [31:0] pending_read_index = 32'd0;
  integer write_handshakes = 0;
  integer read_command_handshakes = 0;
  integer capture_handshakes = 0;
  integer expected_capture_count = 0;
  logic [63:0] expected_first_timestamp = 64'd0;
  logic expected_source = 1'b0;
  logic [31:0] expected_start_index = 32'd0;
  logic scoreboard_enable = 1'b0;

  logic stalled_capture = 1'b0;
  logic [31:0] stalled_capture_offset = 32'd0;
  logic [31:0] stalled_capture_index = 32'd0;
  logic [63:0] stalled_capture_data = 64'd0;
  logic [63:0] stalled_capture_timestamp = 64'd0;
  logic [31:0] stalled_capture_flags = 32'd0;

  always #5 clk = ~clk;

  neptune_trigger_capture_engine #(
    .RING_SAMPLES(RING_SAMPLES)
  ) dut (.*);

  function automatic logic [63:0] raw_value(input logic [63:0] timestamp);
    raw_value = 64'h1000_0000_0000_0000 + timestamp;
  endfunction

  function automatic logic [63:0] corrected_value(
    input logic [63:0] timestamp
  );
    corrected_value = 64'hc000_0000_0000_0000 + timestamp;
  endfunction

  function automatic logic [31:0] config_revision_value(
    input logic [63:0] timestamp
  );
    config_revision_value = 32'h1000_0000 | timestamp[15:0];
  endfunction

  function automatic logic [31:0] calibration_revision_value(
    input logic [63:0] timestamp
  );
    calibration_revision_value = 32'h2000_0000 | timestamp[15:0];
  endfunction

  function automatic logic [31:0] device_revision_value(
    input logic [63:0] timestamp
  );
    device_revision_value = 32'h3000_0000 | timestamp[15:0];
  endfunction

  function automatic logic [31:0] discontinuity_revision_value(
    input logic [63:0] timestamp
  );
    discontinuity_revision_value = 32'h4000_0000 | timestamp[15:0];
  endfunction

  function automatic logic [31:0] flags_value(
    input logic [63:0] timestamp
  );
    flags_value = 32'h5000_0000 | timestamp[15:0];
  endfunction

  function automatic logic [31:0] expected_ring_index(
    input logic [31:0] start_index,
    input integer offset
  );
    integer sum;
    begin
      sum = start_index + offset;
      if (sum >= RING_SAMPLES)
        sum = sum - RING_SAMPLES;
      expected_ring_index = sum;
    end
  endfunction

  // Behavioral memory bridge. It accepts a tagged circular write and returns
  // exactly one registered response for each read command.
  always @(posedge clk) begin
    if (!rst_n) begin
      mem_rd_rsp_valid <= 1'b0;
      response_pending <= 1'b0;
      write_handshakes <= 0;
      read_command_handshakes <= 0;
    end else begin
      if (mem_wr_valid && mem_wr_ready) begin
        if (mem_wr_index >= RING_SAMPLES)
          $fatal(1, "write index outside configured ring");
        ring_capture_id[mem_wr_index] <= mem_wr_capture_id;
        ring_data[mem_wr_index] <= mem_wr_data;
        ring_timestamp[mem_wr_index] <= mem_wr_timestamp;
        ring_config_revision[mem_wr_index] <= mem_wr_config_revision;
        ring_calibration_revision[mem_wr_index] <=
          mem_wr_calibration_revision;
        ring_device_state_revision[mem_wr_index] <=
          mem_wr_device_state_revision;
        ring_discontinuity_revision[mem_wr_index] <=
          mem_wr_discontinuity_revision;
        ring_flags[mem_wr_index] <= mem_wr_flags;
        write_handshakes <= write_handshakes + 1;
      end

      if (mem_rd_rsp_valid && mem_rd_rsp_ready)
        mem_rd_rsp_valid <= 1'b0;

      if (response_pending &&
          (!mem_rd_rsp_valid || mem_rd_rsp_ready)) begin
        mem_rd_rsp_valid <= 1'b1;
        mem_rd_rsp_capture_id <= pending_read_capture_id;
        mem_rd_rsp_index <= pending_read_index;
        mem_rd_rsp_data <= ring_data[pending_read_index];
        mem_rd_rsp_timestamp <= ring_timestamp[pending_read_index];
        mem_rd_rsp_config_revision <=
          ring_config_revision[pending_read_index];
        mem_rd_rsp_calibration_revision <=
          ring_calibration_revision[pending_read_index];
        mem_rd_rsp_device_state_revision <=
          ring_device_state_revision[pending_read_index];
        mem_rd_rsp_discontinuity_revision <=
          ring_discontinuity_revision[pending_read_index];
        mem_rd_rsp_flags <= ring_flags[pending_read_index];
        response_pending <= 1'b0;
      end

      if (mem_rd_cmd_valid && mem_rd_cmd_ready) begin
        if (response_pending ||
            (mem_rd_rsp_valid && !mem_rd_rsp_ready))
          $fatal(1, "more than one memory read became outstanding");
        if (mem_rd_cmd_index >= RING_SAMPLES)
          $fatal(1, "read index outside configured ring");
        response_pending <= 1'b1;
        pending_read_capture_id <= mem_rd_cmd_capture_id;
        pending_read_index <= mem_rd_cmd_index;
        read_command_handshakes <= read_command_handshakes + 1;
      end
    end
  end

  // Time-ordered sample scoreboard and first/last/index assertions.
  always @(posedge clk) begin
    if (!rst_n) begin
      capture_handshakes <= 0;
    end else if (m_capture_valid && m_capture_ready) begin
      if (!scoreboard_enable)
        $fatal(1, "capture sample arrived before scoreboard was armed");
      if (m_capture_offset !== capture_handshakes)
        $fatal(1, "capture offset mismatch: got %0d expected %0d",
               m_capture_offset, capture_handshakes);
      if (m_capture_first !== (capture_handshakes == 0))
        $fatal(1, "capture first flag mismatch");
      if (m_capture_last !==
          (capture_handshakes + 1 == expected_capture_count))
        $fatal(1, "capture last flag mismatch");
      if (m_capture_timestamp !==
          expected_first_timestamp + capture_handshakes)
        $fatal(1, "capture timestamp mismatch at offset %0d",
               capture_handshakes);
      if (m_capture_ring_index !==
          expected_ring_index(expected_start_index, capture_handshakes))
        $fatal(1, "capture ring order mismatch at offset %0d",
               capture_handshakes);
      if (m_capture_data !==
          (expected_source ? corrected_value(m_capture_timestamp) :
                             raw_value(m_capture_timestamp)))
        $fatal(1, "capture data mismatch at offset %0d", capture_handshakes);
      if (m_capture_config_revision !==
          config_revision_value(m_capture_timestamp) ||
          m_capture_calibration_revision !==
          calibration_revision_value(m_capture_timestamp) ||
          m_capture_device_state_revision !==
          device_revision_value(m_capture_timestamp) ||
          m_capture_discontinuity_revision !==
          discontinuity_revision_value(m_capture_timestamp) ||
          m_capture_flags !== flags_value(m_capture_timestamp))
        $fatal(1, "capture metadata mismatch at offset %0d",
               capture_handshakes);
      capture_handshakes <= capture_handshakes + 1;
    end
  end

  // AXI stability assertion for a response stalled by the output consumer.
  always @(negedge clk) begin
    if (rst_n) begin
      if (stalled_capture) begin
        if (!m_capture_valid ||
            m_capture_offset !== stalled_capture_offset ||
            m_capture_ring_index !== stalled_capture_index ||
            m_capture_data !== stalled_capture_data ||
            m_capture_timestamp !== stalled_capture_timestamp ||
            m_capture_flags !== stalled_capture_flags)
          $fatal(1, "capture response changed under backpressure");
      end
      stalled_capture <= m_capture_valid && !m_capture_ready;
      stalled_capture_offset <= m_capture_offset;
      stalled_capture_index <= m_capture_ring_index;
      stalled_capture_data <= m_capture_data;
      stalled_capture_timestamp <= m_capture_timestamp;
      stalled_capture_flags <= m_capture_flags;
    end
  end

  task automatic issue_config(
    input logic [31:0] capture_id,
    input logic [31:0] pre_samples,
    input logic [31:0] post_samples,
    input logic [3:0] trigger_mask,
    input logic [63:0] trigger_timestamp,
    input logic sample_source,
    input logic [7:0] sample_format,
    input logic [3:0] channel_mask
  );
    begin
      @(negedge clk);
      if (!cfg_ready)
        $fatal(1, "configuration issued while engine was not idle");
      cfg_capture_id = capture_id;
      cfg_pretrigger_samples = pre_samples;
      cfg_posttrigger_samples = post_samples;
      cfg_trigger_enable_mask = trigger_mask;
      cfg_trigger_timestamp = trigger_timestamp;
      cfg_sample_source = sample_source;
      cfg_sample_format = sample_format;
      cfg_channel_mask = channel_mask;
      cfg_capture_revision = 32'h6000_0000 | capture_id;
      cfg_detector_id = 32'hd000_0000 | capture_id;
      cfg_gpio_index = 32'h9000_0000 | capture_id;
      cfg_valid = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      cfg_valid = 1'b0;
    end
  endtask

  task automatic set_sample(input logic [63:0] timestamp);
    begin
      s_timestamp = timestamp;
      s_raw_data = raw_value(timestamp);
      s_corrected_data = corrected_value(timestamp);
      s_config_revision = config_revision_value(timestamp);
      s_calibration_revision = calibration_revision_value(timestamp);
      s_device_state_revision = device_revision_value(timestamp);
      s_discontinuity_revision = discontinuity_revision_value(timestamp);
      s_flags = flags_value(timestamp);
    end
  endtask

  task automatic send_sample(
    input logic [63:0] timestamp,
    input logic [2:0] trigger_events
  );
    integer before_writes;
    integer watchdog;
    begin
      before_writes = write_handshakes;
      watchdog = 0;
      @(negedge clk);
      set_sample(timestamp);
      trigger_software = trigger_events[0];
      trigger_detector = trigger_events[1];
      trigger_gpio = trigger_events[2];
      s_valid = 1'b1;
      while (write_handshakes == before_writes) begin
        @(posedge clk);
        #1;
        watchdog = watchdog + 1;
        if (capture_error)
          $fatal(1, "sample %0d caused unexpected capture error %0d",
                 timestamp, error_code);
        if (watchdog > 20)
          $fatal(1, "sample write handshake timed out");
      end
      @(negedge clk);
      s_valid = 1'b0;
      trigger_software = 1'b0;
      trigger_detector = 1'b0;
      trigger_gpio = 1'b0;
    end
  endtask

  task automatic send_stalled_sample(
    input logic [63:0] timestamp,
    input logic [2:0] trigger_events,
    input integer stall_cycles
  );
    integer before_writes;
    integer cycle;
    logic [31:0] held_index;
    begin
      before_writes = write_handshakes;
      @(negedge clk);
      mem_wr_ready = 1'b0;
      set_sample(timestamp);
      trigger_software = trigger_events[0];
      trigger_detector = trigger_events[1];
      trigger_gpio = trigger_events[2];
      s_valid = 1'b1;
      held_index = mem_wr_index;
      for (cycle = 0; cycle < stall_cycles; cycle = cycle + 1) begin
        @(posedge clk);
        #1;
        if (write_handshakes != before_writes || s_ready ||
            !mem_wr_valid || mem_wr_index !== held_index ||
            mem_wr_timestamp !== timestamp)
          $fatal(1, "write seam did not hold under ordinary backpressure");
      end
      @(negedge clk);
      mem_wr_ready = 1'b1;
      @(posedge clk);
      #1;
      if (write_handshakes != before_writes + 1)
        $fatal(1, "stalled sample was not accepted exactly once");
      @(negedge clk);
      s_valid = 1'b0;
      trigger_software = 1'b0;
      trigger_detector = 1'b0;
      trigger_gpio = 1'b0;
    end
  endtask

  task automatic pulse_detector_without_sample;
    begin
      @(negedge clk);
      trigger_detector = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      trigger_detector = 1'b0;
    end
  endtask

  task automatic verify_descriptor_and_readout(
    input logic [31:0] expected_id,
    input logic [31:0] expected_pre,
    input logic [31:0] expected_post,
    input logic [7:0] expected_trigger_source,
    input logic [63:0] expected_trigger_timestamp,
    input logic expected_sample_source,
    input logic [7:0] expected_sample_format,
    input logic [31:0] expected_physical_start
  );
    integer watchdog;
    integer stall_cycles;
    integer writes_at_freeze;
    integer read_commands_before;
    logic [255:0] held_descriptor;
    begin
      watchdog = 0;
      while (!capture_desc_valid) begin
        @(posedge clk);
        #1;
        watchdog = watchdog + 1;
        if (watchdog > 20)
          $fatal(1, "capture descriptor timed out");
      end
      if (!capture_complete || capture_active || capture_error)
        $fatal(1, "capture did not freeze cleanly before descriptor");
      if (capture_desc_id !== expected_id ||
          capture_desc_revision !== (32'h6000_0000 | expected_id) ||
          capture_desc_pretrigger_samples !== expected_pre ||
          capture_desc_posttrigger_samples !== expected_post ||
          capture_desc_sample_count !== expected_pre + expected_post + 1 ||
          capture_desc_trigger_source !== expected_trigger_source ||
          capture_desc_trigger_timestamp !== expected_trigger_timestamp ||
          capture_desc_first_timestamp !==
            expected_trigger_timestamp - expected_pre ||
          capture_desc_sample_source !== expected_sample_source ||
          capture_desc_sample_format !== expected_sample_format ||
          capture_desc_channel_mask !== 4'b0011 ||
          capture_desc_start_index !== expected_physical_start ||
          capture_desc_detector_id !== (32'hd000_0000 | expected_id) ||
          capture_desc_gpio_index !== (32'h9000_0000 | expected_id) ||
          capture_desc_config_revision !==
            config_revision_value(expected_trigger_timestamp) ||
          capture_desc_calibration_revision !==
            calibration_revision_value(expected_trigger_timestamp) ||
          capture_desc_device_state_revision !==
            device_revision_value(expected_trigger_timestamp) ||
          capture_desc_discontinuity_revision !==
            discontinuity_revision_value(expected_trigger_timestamp) ||
          capture_desc_trigger_flags !==
            flags_value(expected_trigger_timestamp))
        $fatal(1, "capture descriptor metadata mismatch for ID %0d",
               expected_id);

      held_descriptor = {
        capture_desc_id,
        capture_desc_trigger_source,
        capture_desc_trigger_timestamp,
        capture_desc_first_timestamp,
        capture_desc_start_index,
        capture_desc_sample_count,
        capture_desc_config_revision
      };
      writes_at_freeze = write_handshakes;
      // Hold both the descriptor and an unrelated live sample for three
      // cycles. The frozen capture must neither mutate nor accept ring writes.
      @(negedge clk);
      set_sample(64'hffff);
      s_valid = 1'b1;
      capture_desc_ready = 1'b0;
      repeat (3) begin
        @(posedge clk);
        #1;
        if (!capture_desc_valid || s_ready || mem_wr_valid ||
            write_handshakes != writes_at_freeze ||
            held_descriptor !== {
              capture_desc_id,
              capture_desc_trigger_source,
              capture_desc_trigger_timestamp,
              capture_desc_first_timestamp,
              capture_desc_start_index,
              capture_desc_sample_count,
              capture_desc_config_revision
            })
          $fatal(1, "frozen capture changed before descriptor acceptance");
      end
      @(negedge clk);
      s_valid = 1'b0;

      expected_capture_count = expected_pre + expected_post + 1;
      expected_first_timestamp = expected_trigger_timestamp - expected_pre;
      expected_source = expected_sample_source;
      expected_start_index = expected_physical_start;
      capture_handshakes = 0;
      scoreboard_enable = 1'b1;
      read_commands_before = read_command_handshakes;
      capture_desc_ready = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      capture_desc_ready = 1'b0;

      // Memory response sidebands are don't-care while VALID is low. Exercise
      // an asserted idle error during READOUT before the first response; it
      // must neither poison diagnostics nor abort the capture.
      if (mem_rd_rsp_valid)
        $fatal(1, "unexpected response before idle-sideband regression");
      mem_rd_rsp_error = 1'b1;
      @(posedge clk);
      #1;
      if (capture_error || memory_error_sticky)
        $fatal(1, "idle read-response error sideband was consumed");
      @(negedge clk);
      mem_rd_rsp_error = 1'b0;
      set_sample(64'hffff_fffe);
      s_valid = 1'b1;

      watchdog = 0;
      stall_cycles = 0;
      while (!readout_done_pulse) begin
        mem_rd_cmd_ready = (stall_cycles % 4) != 0;
        m_capture_ready = (stall_cycles % 3) != 0;
        @(posedge clk);
        #1;
        watchdog = watchdog + 1;
        stall_cycles = stall_cycles + 1;
        if (s_ready || mem_wr_valid || write_handshakes != writes_at_freeze)
          $fatal(1, "readout backpressure allowed a live ring overwrite");
        if (watchdog > 300)
          $fatal(1, "capture readout timed out");
      end
      @(negedge clk);
      mem_rd_cmd_ready = 1'b1;
      m_capture_ready = 1'b0;
      s_valid = 1'b0;
      scoreboard_enable = 1'b0;
      if (capture_handshakes != expected_capture_count ||
          read_command_handshakes - read_commands_before !=
            expected_capture_count)
        $fatal(1, "capture readout count mismatch");
      if (!capture_complete || capture_error || mem_wr_valid)
        $fatal(1, "capture did not enter frozen hold state");
    end
  endtask

  task automatic release_current_capture;
    begin
      @(negedge clk);
      release_capture = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      release_capture = 1'b0;
      if (!cfg_ready || capture_complete || capture_error || capture_active)
        $fatal(1, "capture release did not return to idle");
    end
  endtask

  task automatic present_faulting_sample(
    input logic [63:0] timestamp,
    input logic discontinuity
  );
    integer before_writes;
    begin
      before_writes = write_handshakes;
      @(negedge clk);
      set_sample(timestamp);
      s_discontinuity = discontinuity;
      s_valid = 1'b1;
      @(posedge clk);
      #1;
      @(negedge clk);
      s_valid = 1'b0;
      s_discontinuity = 1'b0;
      if (write_handshakes != before_writes)
        $fatal(1, "faulting sample was written into a valid capture");
    end
  endtask

  integer sample_number;
  integer baseline_read_commands;
  integer writes_before_fault;

  initial begin
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(posedge clk);
    #1;
    if (!cfg_ready || armed || capture_active || capture_complete ||
        capture_error)
      $fatal(1, "reset state is not fail-closed idle");

    // Illegal window cannot arm or emit a write. A corrected command may be
    // accepted immediately afterward and clears the command-local error.
    issue_config(32'd1, 32'd8, 32'd0, 4'b0001, 64'd0,
                 1'b0, 8'd1, 4'b0011);
    if (!configuration_error || armed || error_code != 8'd1)
      $fatal(1, "oversized capture configuration was not rejected");

    // Wrap the 8-sample ring, hold the trigger sample under write
    // backpressure, and assert every source simultaneously. Software has
    // deterministic highest priority. Exact window: 107..112.
    issue_config(32'd10, 32'd3, 32'd2, 4'b1111, 64'd110,
                 1'b0, 8'd1, 4'b0011);
    if (!armed || configuration_error)
      $fatal(1, "valid wraparound capture did not arm");
    for (sample_number = 100; sample_number <= 109;
         sample_number = sample_number + 1)
      send_sample(sample_number, 3'b000);
    send_stalled_sample(64'd110, 3'b111, 3);
    send_sample(64'd111, 3'b000);
    send_sample(64'd112, 3'b000);
    verify_descriptor_and_readout(32'd10, 32'd3, 32'd2, 8'd1,
                                  64'd110, 1'b0, 8'd1, 32'd7);
    release_current_capture();

    // Detector pulse is retained without an accepted sample. Corrected data
    // and S12P format are snapshots in the descriptor and write seam.
    issue_config(32'd11, 32'd1, 32'd0, 4'b0010, 64'd0,
                 1'b1, 8'd2, 4'b0011);
    send_sample(64'd200, 3'b000);
    pulse_detector_without_sample();
    send_sample(64'd201, 3'b000);
    verify_descriptor_and_readout(32'd11, 32'd1, 32'd0, 8'd2,
                                  64'd201, 1'b1, 8'd2, 32'd5);
    release_current_capture();

    // GPIO with zero pre-trigger and one exact post-trigger sample.
    issue_config(32'd12, 32'd0, 32'd1, 4'b0100, 64'd0,
                 1'b0, 8'd3, 4'b0011);
    send_sample(64'd300, 3'b100);
    send_sample(64'd301, 3'b000);
    verify_descriptor_and_readout(32'd12, 32'd0, 32'd1, 8'd3,
                                  64'd300, 1'b0, 8'd3, 32'd7);
    release_current_capture();

    // Timestamp source fires only on exact equality after prefill.
    issue_config(32'd13, 32'd2, 32'd1, 4'b1000, 64'd403,
                 1'b1, 8'd1, 4'b0011);
    send_sample(64'd400, 3'b000);
    send_sample(64'd401, 3'b000);
    send_sample(64'd402, 3'b000);
    send_sample(64'd403, 3'b000);
    send_sample(64'd404, 3'b000);
    verify_descriptor_and_readout(32'd13, 32'd2, 32'd1, 8'd4,
                                  64'd403, 1'b1, 8'd1, 32'd2);
    release_current_capture();

    // A real source overflow invalidates the capture and cannot emit a
    // descriptor or stale read command. Explicit release permits rearm; the
    // sticky diagnostic survives the successful next capture.
    issue_config(32'd14, 32'd1, 32'd1, 4'b0001, 64'd0,
                 1'b0, 8'd1, 4'b0011);
    send_sample(64'd500, 3'b000);
    writes_before_fault = write_handshakes;
    baseline_read_commands = read_command_handshakes;
    @(negedge clk);
    source_overflow_event = 1'b1;
    @(posedge clk);
    #1;
    @(negedge clk);
    source_overflow_event = 1'b0;
    if (!capture_error || error_code != 8'd2 || !overflow_sticky ||
        overflow_count != 64'd1 || capture_desc_valid || mem_rd_cmd_valid ||
        write_handshakes != writes_before_fault ||
        read_command_handshakes != baseline_read_commands)
      $fatal(1, "source overflow did not fail closed");
    release_current_capture();

    issue_config(32'd15, 32'd0, 32'd0, 4'b0001, 64'd0,
                 1'b0, 8'd1, 4'b0011);
    send_sample(64'd600, 3'b001);
    verify_descriptor_and_readout(32'd15, 32'd0, 32'd0, 8'd1,
                                  64'd600, 1'b0, 8'd1, 32'd7);
    if (!overflow_sticky || overflow_count != 64'd1)
      $fatal(1, "successful rearm erased overflow diagnostics");
    release_current_capture();
    @(negedge clk);
    clear_diagnostics = 1'b1;
    @(posedge clk);
    #1;
    @(negedge clk);
    clear_diagnostics = 1'b0;
    if (overflow_sticky || overflow_count != 0)
      $fatal(1, "explicit diagnostic clear failed");

    // A discontinuity-tagged sample is never admitted into a valid capture.
    issue_config(32'd16, 32'd0, 32'd0, 4'b0001, 64'd0,
                 1'b0, 8'd1, 4'b0011);
    present_faulting_sample(64'd700, 1'b1);
    if (!capture_error || error_code != 8'd3 ||
        !discontinuity_sticky || discontinuity_count != 64'd1)
      $fatal(1, "sample discontinuity did not fail closed");
    release_current_capture();

    // Exact timestamp capture cannot silently shift when its target occurs
    // before the requested pre-trigger history exists.
    issue_config(32'd17, 32'd2, 32'd0, 4'b1000, 64'd800,
                 1'b0, 8'd1, 4'b0011);
    present_faulting_sample(64'd800, 1'b0);
    if (!capture_error || error_code != 8'd5 ||
        discontinuity_count != 64'd2)
      $fatal(1, "early timestamp target did not fail closed");
    release_current_capture();

    if (memory_error_sticky)
      $fatal(1, "memory seam reported an unexpected error");
    $display("tb_neptune_trigger_capture_engine PASS");
    $finish;
  end
endmodule
