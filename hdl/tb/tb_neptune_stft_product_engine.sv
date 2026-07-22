`timescale 1ns/1ps
module tb_neptune_stft_product_engine;
  logic clk = 0;
  logic rst_n = 0;
  logic flush = 0;
  logic clear_diagnostics = 0;
  logic cfg_commit_valid = 0;
  logic cfg_commit_ready;
  logic [63:0] cfg_activation_timestamp = 0;
  logic [31:0] cfg_stft_revision = 0;
  logic [31:0] cfg_product_revision = 0;
  logic [12:0] cfg_fft_size = 256;
  logic [12:0] cfg_hop_size = 128;
  logic [31:0] cfg_input_timestamp_step = 2;
  logic [7:0] cfg_fft_encoding = 1;
  logic cfg_window_bypass = 1;
  logic [15:0] cfg_window_id = 0;
  logic cfg_applied_valid;
  logic cfg_applied_ready = 0;
  logic [63:0] cfg_applied_timestamp;
  logic [31:0] cfg_applied_stft_revision;
  logic cfg_activation_missed;
  logic cfg_activation_missed_sticky;
  logic cfg_rejected;
  logic s_axis_tvalid = 0;
  logic s_axis_tready;
  logic [31:0] s_axis_tdata = 0;
  logic [63:0] s_axis_sample_timestamp = 0;
  logic [31:0] s_axis_configuration_revision = 11;
  logic [31:0] s_axis_calibration_revision = 21;
  logic s_axis_discontinuity = 0;
  logic m_store_valid;
  logic m_store_ready = 1;
  logic [31:0] m_store_data;
  logic [63:0] m_store_sequence;
  logic [63:0] m_store_sample_timestamp;
  logic [31:0] m_store_configuration_revision;
  logic [31:0] m_store_calibration_revision;
  logic m_store_discontinuity;
  logic m_request_valid;
  logic m_request_ready = 0;
  logic [63:0] m_request_first_sequence;
  logic [63:0] m_request_first_timestamp;
  logic [64:0] m_request_center_timestamp_x2;
  logic [63:0] m_request_frame_index;
  logic [12:0] m_request_fft_size;
  logic [12:0] m_request_hop_size;
  logic [31:0] m_request_input_timestamp_step;
  logic [7:0] m_request_fft_encoding;
  logic m_request_window_bypass;
  logic [15:0] m_request_window_id;
  logic [31:0] m_request_configuration_revision;
  logic [31:0] m_request_calibration_revision;
  logic [31:0] m_request_stft_revision;
  logic [31:0] m_request_product_revision;
  logic m_request_discontinuity;
  logic s_frame_tvalid = 0;
  logic s_frame_tready;
  logic [31:0] s_frame_tdata = 0;
  logic s_frame_tlast = 0;
  logic [63:0] s_frame_source_sequence = 0;
  logic [63:0] s_frame_sample_timestamp = 0;
  logic signed [17:0] s_frame_window_coefficient = 18'sd0;
  logic m_axis_tvalid;
  logic m_axis_tready = 0;
  logic [31:0] m_axis_tdata;
  logic m_axis_tlast;
  logic m_axis_frame_start;
  logic [63:0] m_axis_frame_timestamp;
  logic [64:0] m_axis_center_timestamp_x2;
  logic [63:0] m_axis_frame_index;
  logic [12:0] m_axis_fft_size;
  logic [12:0] m_axis_hop_size;
  logic [31:0] m_axis_input_timestamp_step;
  logic [7:0] m_axis_encoding;
  logic [15:0] m_axis_window_id;
  logic [31:0] m_axis_configuration_revision;
  logic [31:0] m_axis_calibration_revision;
  logic [31:0] m_axis_stft_revision;
  logic [31:0] m_axis_product_revision;
  logic m_axis_discontinuity;
  logic signed [15:0] m_axis_block_exponent;
  logic [31:0] m_axis_window_clipping_count;
  logic m_axis_frame_error;
  logic m_axis_arithmetic_overflow;
  logic [6:0] fft_event_pulse;
  logic [6:0] fft_event_sticky;
  logic [63:0] accepted_source_samples;
  logic [63:0] preconfiguration_drop_count;
  logic [63:0] scheduled_frame_count;
  logic [63:0] accepted_request_count;
  logic [63:0] accepted_frame_samples;
  logic [63:0] completed_frame_input_count;
  logic [63:0] emitted_output_bins;
  logic [63:0] completed_output_frames;
  logic [63:0] configuration_reject_count;
  logic [63:0] activation_missed_count;
  logic [63:0] source_discontinuity_count;
  logic [63:0] window_clipping_count;
  logic [63:0] feeder_error_count;
  logic [63:0] request_overflow_count;
  logic [63:0] store_backpressure_cycles;
  logic [63:0] request_backpressure_cycles;
  logic [63:0] frame_input_backpressure_cycles;
  logic [63:0] output_backpressure_cycles;
  logic [63:0] flush_drop_count;
  logic [31:0] request_high_watermark;
  logic configuration_error_sticky;
  logic feeder_error_sticky;
  logic request_overflow_sticky;
  logic busy;

  logic [31:0] store_data [0:1023];
  logic [63:0] store_timestamp [0:1023];
  integer checked_frame = 0;
  integer checked_bin = 0;
  logic held_output = 0;
  logic [31:0] held_output_data;
  logic [64:0] held_output_center;

  always #5 clk = ~clk;

  neptune_stft_product_engine dut (.*);

  function automatic [31:0] source_word(input integer seq_num);
    logic signed [15:0] word_i;
    logic signed [15:0] word_q;
    begin
      word_i = seq_num;
      word_q = -seq_num;
      source_word = {word_q, word_i};
    end
  endfunction

  function automatic [31:0] third_frame_power(input integer bin_index);
    integer signed value_i;
    integer signed value_q;
    integer unsigned power;
    begin
      if (bin_index == 0) begin
        value_i = 32767;
        value_q = 0;
      end else begin
        value_i = 1000 + bin_index;
        value_q = -(500 + bin_index);
      end
      power = value_i * value_i + value_q * value_q;
      third_frame_power = power[31:0];
    end
  endfunction

  task automatic commit_config(
    input [63:0] activation,
    input [31:0] stft_revision,
    input [31:0] product_revision,
    input [12:0] fft_size,
    input [12:0] hop_size,
    input [31:0] timestamp_step,
    input [7:0] encoding,
    input window_bypass,
    input [15:0] window_id
  );
    begin
      @(negedge clk);
      cfg_activation_timestamp = activation;
      cfg_stft_revision = stft_revision;
      cfg_product_revision = product_revision;
      cfg_fft_size = fft_size;
      cfg_hop_size = hop_size;
      cfg_input_timestamp_step = timestamp_step;
      cfg_fft_encoding = encoding;
      cfg_window_bypass = window_bypass;
      cfg_window_id = window_id;
      cfg_commit_valid = 1'b1;
      do @(posedge clk); while (!cfg_commit_ready);
      #1;
      @(negedge clk); cfg_commit_valid = 1'b0;
    end
  endtask

  task automatic send_source(
    input integer seq_num,
    input [31:0] configuration_revision,
    input [31:0] calibration_revision
  );
    begin
      @(negedge clk);
      s_axis_tdata = source_word(seq_num);
      s_axis_sample_timestamp = 64'd1000 + seq_num * 2;
      s_axis_configuration_revision = configuration_revision;
      s_axis_calibration_revision = calibration_revision;
      s_axis_discontinuity = 1'b0;
      s_axis_tvalid = 1'b1;
      #1;
      while (!s_axis_tready) begin
        @(negedge clk); #1;
      end
      @(posedge clk); #1;
      @(negedge clk); s_axis_tvalid = 1'b0;
    end
  endtask

  task automatic accept_request(
    input [63:0] expected_sequence,
    input [63:0] expected_timestamp,
    input [64:0] expected_center_x2,
    input [63:0] expected_frame_index,
    input [12:0] expected_hop,
    input [7:0] expected_encoding,
    input [15:0] expected_window,
    input [31:0] expected_config_revision,
    input [31:0] expected_calibration_revision,
    input [31:0] expected_stft_revision,
    input [31:0] expected_product_revision,
    input expected_discontinuity
  );
    begin
      wait (m_request_valid);
      @(negedge clk);
      if (m_request_first_sequence != expected_sequence ||
          m_request_first_timestamp != expected_timestamp ||
          m_request_center_timestamp_x2 != expected_center_x2 ||
          m_request_frame_index != expected_frame_index ||
          m_request_fft_size != 256 || m_request_hop_size != expected_hop ||
          m_request_input_timestamp_step != 2 ||
          m_request_fft_encoding != expected_encoding ||
          m_request_window_id != expected_window ||
          m_request_configuration_revision != expected_config_revision ||
          m_request_calibration_revision != expected_calibration_revision ||
          m_request_stft_revision != expected_stft_revision ||
          m_request_product_revision != expected_product_revision ||
          m_request_discontinuity != expected_discontinuity)
        $fatal(1, "STFT request descriptor mismatch frame=%0d",
               expected_frame_index);
      m_request_ready = 1'b1;
      @(posedge clk); #1;
      @(negedge clk); m_request_ready = 1'b0;
    end
  endtask

  task automatic send_frame(
    input integer first_sequence,
    input [63:0] first_timestamp,
    input integer frame_ordinal,
    input inject_identity_error
  );
    integer bin_index;
    logic signed [15:0] frame_i;
    logic signed [15:0] frame_q;
    begin
      for (bin_index = 0; bin_index < 256; bin_index = bin_index + 1) begin
        @(negedge clk);
        if (frame_ordinal == 3) begin
          if (bin_index == 0) begin
            frame_i = -32768;
            frame_q = 0;
            s_frame_window_coefficient = -18'sd131072;
          end else begin
            frame_i = 2000 + 2 * bin_index;
            frame_q = -(1000 + 2 * bin_index);
            s_frame_window_coefficient = 18'sd65536;
          end
          s_frame_tdata = {frame_q, frame_i};
        end else begin
          s_frame_tdata = store_data[first_sequence + bin_index];
          s_frame_window_coefficient = 18'sd12345;
        end
        s_frame_source_sequence = first_sequence + bin_index;
        s_frame_sample_timestamp = first_timestamp + bin_index * 2;
        if (inject_identity_error && bin_index == 10)
          s_frame_sample_timestamp = s_frame_sample_timestamp + 1'b1;
        s_frame_tlast = bin_index == 255;
        s_frame_tvalid = 1'b1;
        #1;
        while (!s_frame_tready) begin
          @(negedge clk); #1;
        end
        @(posedge clk); #1;
        @(negedge clk); s_frame_tvalid = 1'b0;
      end
    end
  endtask

  always @(posedge clk) begin
    if (m_store_valid && m_store_ready) begin
      if (m_store_data !== source_word(m_store_sequence) ||
          m_store_sample_timestamp != 1000 + m_store_sequence * 2)
        $fatal(1, "STFT overlap-store write mismatch sequence=%0d",
               m_store_sequence);
      store_data[m_store_sequence] = m_store_data;
      store_timestamp[m_store_sequence] = m_store_sample_timestamp;
    end

    if (m_axis_tvalid && !m_axis_tready) begin
      if (held_output &&
          (m_axis_tdata !== held_output_data ||
           m_axis_center_timestamp_x2 !== held_output_center))
        $fatal(1, "STFT output changed under backpressure");
      held_output = 1'b1;
      held_output_data = m_axis_tdata;
      held_output_center = m_axis_center_timestamp_x2;
    end else begin
      held_output = 1'b0;
    end

    if (m_axis_tvalid && m_axis_tready) begin
      if (m_axis_frame_start != (checked_bin == 0) ||
          m_axis_tlast != (checked_bin == 255) ||
          m_axis_fft_size != 256 || m_axis_input_timestamp_step != 2 ||
          m_axis_block_exponent != 3 || m_axis_arithmetic_overflow)
        $fatal(1, "STFT frame marker/common metadata mismatch");
      case (checked_frame)
        0: begin
          if (m_axis_tdata !== source_word(checked_bin) ||
              m_axis_frame_timestamp != 1000 ||
              m_axis_center_timestamp_x2 != 65'd2510 ||
              m_axis_frame_index != 1 || m_axis_hop_size != 128 ||
              m_axis_encoding != 1 || m_axis_window_id != 0 ||
              m_axis_configuration_revision != 11 ||
              m_axis_calibration_revision != 21 ||
              m_axis_stft_revision != 1 || m_axis_product_revision != 101 ||
              !m_axis_discontinuity || m_axis_frame_error ||
              m_axis_window_clipping_count != 0)
            $fatal(1, "first STFT output mismatch bin=%0d", checked_bin);
        end
        1: begin
          if (m_axis_tdata !== source_word(128 + checked_bin) ||
              m_axis_frame_timestamp != 1256 ||
              m_axis_center_timestamp_x2 != 65'd3022 ||
              m_axis_frame_index != 2 || m_axis_hop_size != 128 ||
              m_axis_encoding != 1 || m_axis_window_id != 0 ||
              m_axis_configuration_revision != 11 ||
              m_axis_calibration_revision != 21 ||
              m_axis_stft_revision != 1 || m_axis_product_revision != 101 ||
              m_axis_discontinuity || m_axis_frame_error ||
              m_axis_window_clipping_count != 0)
            $fatal(1, "second STFT output mismatch bin=%0d", checked_bin);
        end
        2: begin
          if (m_axis_tdata !== third_frame_power(checked_bin) ||
              m_axis_frame_timestamp != 1770 ||
              m_axis_center_timestamp_x2 != 65'd4050 ||
              m_axis_frame_index != 3 || m_axis_hop_size != 256 ||
              m_axis_encoding != 2 || m_axis_window_id != 7 ||
              m_axis_configuration_revision != 12 ||
              m_axis_calibration_revision != 22 ||
              m_axis_stft_revision != 2 || m_axis_product_revision != 102 ||
              !m_axis_discontinuity || !m_axis_frame_error ||
              m_axis_window_clipping_count != 1)
            $fatal(1, "third STFT output mismatch bin=%0d got=%h expected=%h",
                   checked_bin, m_axis_tdata, third_frame_power(checked_bin));
        end
        default: $fatal(1, "unexpected STFT output frame");
      endcase
      if (checked_bin == 255) begin
        checked_bin = 0;
        checked_frame = checked_frame + 1;
      end else begin
        checked_bin = checked_bin + 1;
      end
    end
  end

  integer source_index;
  initial begin
    repeat (4) @(posedge clk);
    @(negedge clk); rst_n = 1'b1;

    commit_config(0, 1, 1, 128, 64, 2, 1, 1, 0);
    if (!cfg_rejected || configuration_reject_count != 1)
      $fatal(1, "invalid STFT configuration was not rejected");

    // A source beat offered on the timestamp-zero bootstrap edge must be held
    // while the configuration becomes active.  It is not a preconfiguration
    // drop and cannot leak into the overlap store or scheduler.
    @(negedge clk);
    cfg_activation_timestamp = 0;
    cfg_stft_revision = 1;
    cfg_product_revision = 101;
    cfg_fft_size = 256;
    cfg_hop_size = 128;
    cfg_input_timestamp_step = 2;
    cfg_fft_encoding = 1;
    cfg_window_bypass = 1'b1;
    cfg_window_id = 0;
    cfg_commit_valid = 1'b1;
    s_axis_tdata = source_word(0);
    s_axis_sample_timestamp = 0;
    s_axis_configuration_revision = 11;
    s_axis_calibration_revision = 21;
    s_axis_discontinuity = 1'b0;
    s_axis_tvalid = 1'b1;
    #1;
    if (!cfg_commit_ready || s_axis_tready || m_store_valid)
      $fatal(1, "STFT bootstrap did not hold the concurrent source beat");
    @(posedge clk); #1;
    if (!cfg_applied_valid || cfg_applied_stft_revision != 1 ||
        accepted_source_samples != 0 || preconfiguration_drop_count != 0 ||
        scheduled_frame_count != 0 || m_request_valid || m_axis_tvalid)
      $fatal(1, "STFT bootstrap accepted or scheduled the concurrent source beat");
    @(negedge clk);
    cfg_commit_valid = 1'b0;
    s_axis_tvalid = 1'b0;
    #1;
    if (m_store_valid)
      $fatal(1, "STFT bootstrap produced a phantom overlap-store offer");
    @(posedge clk); #1;
    if (accepted_source_samples != 0 || preconfiguration_drop_count != 0 ||
        scheduled_frame_count != 0 || m_store_valid || m_request_valid ||
        m_axis_tvalid)
      $fatal(1, "STFT bootstrap produced a phantom source transfer");

    // Successful activation records remain stable and block the command slot
    // until the control consumer acknowledges them.
    @(negedge clk);
    cfg_activation_timestamp = 999;
    cfg_stft_revision = 99;
    cfg_product_revision = 99;
    cfg_commit_valid = 1'b1;
    repeat (4) begin
      @(posedge clk); #1;
      if (!cfg_applied_valid || cfg_applied_timestamp != 0 ||
          cfg_applied_stft_revision != 1 || cfg_commit_ready)
        $fatal(1, "STFT applied record was not held under backpressure");
    end
    @(negedge clk); cfg_commit_valid = 1'b0; cfg_applied_ready = 1'b1;
    @(posedge clk); #1;
    if (cfg_applied_valid)
      $fatal(1, "STFT applied record did not retire on handshake");

    // Store backpressure must propagate without changing the offered beat.
    @(negedge clk); m_store_ready = 1'b0;
    fork
      begin
        repeat (4) @(posedge clk);
        @(negedge clk); m_store_ready = 1'b1;
      end
      begin
        send_source(0, 11, 21);
      end
    join
    for (source_index = 1; source_index < 384;
         source_index = source_index + 1)
      send_source(source_index, 11, 21);
    wait (scheduled_frame_count == 2);

    // Keep requests stalled long enough to exercise descriptor stability.
    repeat (5) @(posedge clk);
    accept_request(0, 1000, 65'd2510, 1, 128, 1, 0, 11, 21, 1, 101, 1);
    send_frame(0, 1000, 1, 0);
    wait (m_axis_tvalid);
    repeat (4) @(posedge clk);
    @(negedge clk); m_axis_tready = 1'b1;
    wait (checked_frame == 1);

    accept_request(128, 1256, 65'd3022, 2, 128, 1, 0, 11, 21, 1, 101, 0);
    send_frame(128, 1256, 2, 0);
    wait (checked_frame == 2);

    // UINT64_MAX applies at the next offered safe boundary and reports that
    // beat's actual timestamp.  A following finite request remains exact.
    commit_config(64'hffff_ffff_ffff_ffff, 5, 105,
                  256, 128, 2, 1, 1, 0);
    send_source(384, 11, 21);
    if (dut.active_stft_revision != 5 || cfg_applied_timestamp != 1768 ||
        cfg_applied_stft_revision != 5 || cfg_activation_missed)
      $fatal(1, "next-safe-boundary STFT activation mismatch");

    // Exact reconfiguration resets only scheduler history and preserves the
    // monotonic frame index.
    commit_config(1770, 2, 102, 256, 256, 2, 2, 0, 7);
    for (source_index = 385; source_index <= 640;
         source_index = source_index + 1)
      send_source(source_index, 12, 22);
    wait (scheduled_frame_count == 3);
    if (cfg_applied_timestamp != 1770 || cfg_applied_stft_revision != 2 ||
        cfg_activation_missed || activation_missed_count != 0)
      $fatal(1, "STFT atomic activation mismatch");

    accept_request(385, 1770, 65'd4050, 3, 256, 2, 7, 12, 22, 2, 102, 1);
    send_frame(385, 1770, 3, 1);
    wait (checked_frame == 3);

    // The next legal sample timestamp is 2282.  A finite request for 2281 is
    // already impossible when that beat is offered and must be rejected
    // without an applied record or any active-state mutation.
    commit_config(2281, 3, 103, 256, 128, 2, 1, 1, 0);
    send_source(641, 12, 22);
    if (!cfg_activation_missed || cfg_applied_valid || !cfg_commit_ready ||
        !cfg_activation_missed_sticky || dut.active_stft_revision != 2 ||
        dut.active_hop_size != 256 || dut.active_fft_encoding != 2)
      $fatal(1, "skipped STFT target did not fail closed");

    // A new exact transaction is accepted immediately after the failed one.
    commit_config(2284, 4, 104, 256, 256, 2, 1, 1, 0);
    send_source(642, 12, 22);
    if (dut.active_stft_revision != 4 || cfg_applied_timestamp != 2284 ||
        cfg_applied_stft_revision != 4)
      $fatal(1, "post-miss STFT activation mismatch");
    repeat (6) @(posedge clk); #1;

    if (accepted_source_samples != 643 || preconfiguration_drop_count != 0 ||
        scheduled_frame_count != 3 || accepted_request_count != 3 ||
        accepted_frame_samples != 768 || completed_frame_input_count != 3 ||
        emitted_output_bins != 768 || completed_output_frames != 3 ||
        configuration_reject_count != 1 || activation_missed_count != 1 ||
        !cfg_activation_missed_sticky || window_clipping_count != 1 ||
        feeder_error_count != 1 || request_overflow_count != 0 ||
        store_backpressure_cycles == 0 || request_backpressure_cycles == 0 ||
        output_backpressure_cycles == 0 || request_high_watermark < 2 ||
        !configuration_error_sticky || !feeder_error_sticky ||
        request_overflow_sticky || flush_drop_count != 0)
      $fatal(1, "STFT diagnostics mismatch");
    $display("tb_neptune_stft_product_engine PASS");
    $finish;
  end

  initial begin
    #12000000;
    $fatal(1, "STFT product engine timeout");
  end
endmodule
