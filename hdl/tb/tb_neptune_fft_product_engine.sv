`timescale 1ns/1ps
module tb_neptune_fft_product_engine;
  logic aclk = 0;
  logic aresetn = 0;
  logic flush = 0;
  logic clear_diagnostics = 0;
  logic [12:0] cfg_fft_size = 13'd256;
  logic [7:0] cfg_encoding = 8'd1;
  logic [31:0] cfg_product_revision = 32'd1;
  logic s_axis_tvalid = 0;
  logic s_axis_tready;
  logic [31:0] s_axis_tdata = 0;
  logic s_axis_tlast = 0;
  logic [63:0] s_axis_sample_timestamp = 0;
  logic [31:0] s_axis_configuration_revision = 0;
  logic [31:0] s_axis_calibration_revision = 0;
  logic s_axis_discontinuity = 0;
  logic m_axis_tvalid;
  logic m_axis_tready = 0;
  logic [31:0] m_axis_tdata;
  logic m_axis_tlast;
  logic m_axis_frame_start;
  logic [63:0] m_axis_frame_timestamp;
  logic [12:0] m_axis_fft_size;
  logic [7:0] m_axis_encoding;
  logic [31:0] m_axis_configuration_revision;
  logic [31:0] m_axis_calibration_revision;
  logic [31:0] m_axis_product_revision;
  logic m_axis_discontinuity;
  logic signed [15:0] m_axis_block_exponent;
  logic [31:0] m_axis_frame_overflow_count;
  logic m_axis_frame_error;
  logic m_axis_arithmetic_overflow;
  logic [6:0] event_pulse;
  logic [6:0] event_sticky;
  logic [63:0] event_frame_started_count;
  logic [63:0] event_tlast_unexpected_count;
  logic [63:0] event_tlast_missing_count;
  logic [63:0] event_arithmetic_overflow_count;
  logic [63:0] event_status_halt_count;
  logic [63:0] event_input_halt_count;
  logic [63:0] event_output_halt_count;
  logic [63:0] accepted_input_samples;
  logic [63:0] emitted_output_bins;
  logic [63:0] completed_frames;
  logic [63:0] configuration_error_count;
  logic [63:0] frame_error_count;
  logic [63:0] input_backpressure_cycles;
  logic [63:0] output_backpressure_cycles;
  logic [31:0] descriptor_high_watermark;
  logic configuration_error_sticky;
  logic frame_error_sticky;
  logic busy;

  integer ready_cycle = 0;
  integer expected_index = 0;
  integer observed_frames = 0;
  integer total_input_samples = 0;
  integer total_output_bins = 0;
  integer expected_size = 0;
  integer expected_encoding = 0;
  integer expected_config_revision = 0;
  integer expected_calibration_revision = 0;
  integer expected_product_revision = 0;
  reg [63:0] expected_timestamp = 0;
  reg expected_discontinuity = 0;
  reg expected_frame_error = 0;
  reg expected_special_power = 0;
  reg expected_active = 0;
  reg stall_saved = 0;
  reg [31:0] saved_data;
  reg saved_last;
  reg saved_start;
  reg [63:0] saved_timestamp;
  reg [12:0] saved_fft_size;
  reg [7:0] saved_encoding;
  reg [31:0] saved_configuration_revision;
  reg [31:0] saved_calibration_revision;
  reg [31:0] saved_product_revision;
  reg saved_discontinuity;
  reg signed [15:0] saved_exponent;
  reg [31:0] saved_overflow_count;
  reg saved_frame_error;
  reg saved_arithmetic_overflow;

  always #5 aclk = ~aclk;

  neptune_fft_product_engine #(.DESCRIPTOR_DEPTH(4)) dut (.*);

  function automatic [31:0] stimulus_word(input integer index, input integer special);
    reg [15:0] sample_i;
    reg [15:0] sample_q;
    begin
      if (special && index == 0) begin
        sample_i = 16'h8000;
        sample_q = 16'h8000;
      end else begin
        sample_i = index[15:0];
        sample_q = (index * 3 + 1) & 16'h7fff;
      end
      stimulus_word = {sample_q, sample_i};
    end
  endfunction

  function automatic [31:0] expected_power(input [31:0] word);
    reg signed [15:0] sample_i;
    reg signed [15:0] sample_q;
    reg [31:0] square_i;
    reg [31:0] square_q;
    reg [32:0] sum;
    begin
      sample_i = word[15:0];
      sample_q = word[31:16];
      square_i = sample_i * sample_i;
      square_q = sample_q * sample_q;
      sum = {1'b0, square_i} + {1'b0, square_q};
      expected_power = sum[32] ? 32'hffff_ffff : sum[31:0];
    end
  endfunction

  task automatic send_frame(
    input integer size,
    input integer encoding,
    input [63:0] timestamp,
    input integer configuration_revision,
    input integer calibration_revision,
    input integer product_revision,
    input integer discontinuity,
    input integer malformed,
    input integer special_power
  );
    integer index;
    begin
      while (expected_active) @(posedge aclk);
      @(negedge aclk);
      cfg_fft_size = size;
      cfg_encoding = encoding;
      cfg_product_revision = product_revision;
      expected_size = size;
      expected_encoding = encoding;
      expected_timestamp = timestamp;
      expected_config_revision = configuration_revision;
      expected_calibration_revision = calibration_revision;
      expected_product_revision = product_revision;
      expected_discontinuity = discontinuity;
      expected_frame_error = malformed;
      expected_special_power = special_power;
      expected_index = 0;
      expected_active = 1;

      for (index = 0; index < size; index = index + 1) begin
        s_axis_tvalid = 1'b1;
        s_axis_tdata = stimulus_word(index, special_power);
        s_axis_tlast = malformed ? (index == 7) : (index == size - 1);
        s_axis_sample_timestamp = timestamp + index;
        s_axis_configuration_revision = configuration_revision;
        s_axis_calibration_revision = calibration_revision;
        s_axis_discontinuity = discontinuity && index == 0;
        do begin
          @(posedge aclk);
        end while (!s_axis_tready);
        total_input_samples = total_input_samples + 1;
        @(negedge aclk);
      end
      s_axis_tvalid = 1'b0;
      s_axis_tlast = 1'b0;
      s_axis_discontinuity = 1'b0;
    end
  endtask

  // Deterministic downstream stalls exercise both payload and metadata hold.
  always @(negedge aclk) begin
    if (!aresetn)
      m_axis_tready = 1'b0;
    else begin
      ready_cycle = ready_cycle + 1;
      m_axis_tready = (ready_cycle % 7 != 0) && (ready_cycle % 11 != 0);
    end
  end

  always @(posedge aclk) begin
    if (stall_saved && !m_axis_tready) begin
      if (!m_axis_tvalid || m_axis_tdata !== saved_data ||
          m_axis_tlast !== saved_last ||
          m_axis_frame_start !== saved_start ||
          m_axis_frame_timestamp !== saved_timestamp ||
          m_axis_fft_size !== saved_fft_size ||
          m_axis_encoding !== saved_encoding ||
          m_axis_configuration_revision !== saved_configuration_revision ||
          m_axis_calibration_revision !== saved_calibration_revision ||
          m_axis_product_revision !== saved_product_revision ||
          m_axis_discontinuity !== saved_discontinuity ||
          m_axis_block_exponent !== saved_exponent ||
          m_axis_frame_overflow_count !== saved_overflow_count ||
          m_axis_frame_error !== saved_frame_error ||
          m_axis_arithmetic_overflow !== saved_arithmetic_overflow)
        $fatal(1, "FFT output changed while backpressured");
    end
    stall_saved = m_axis_tvalid && !m_axis_tready;
    if (stall_saved) begin
      saved_data = m_axis_tdata;
      saved_last = m_axis_tlast;
      saved_start = m_axis_frame_start;
      saved_timestamp = m_axis_frame_timestamp;
      saved_fft_size = m_axis_fft_size;
      saved_encoding = m_axis_encoding;
      saved_configuration_revision = m_axis_configuration_revision;
      saved_calibration_revision = m_axis_calibration_revision;
      saved_product_revision = m_axis_product_revision;
      saved_discontinuity = m_axis_discontinuity;
      saved_exponent = m_axis_block_exponent;
      saved_overflow_count = m_axis_frame_overflow_count;
      saved_frame_error = m_axis_frame_error;
      saved_arithmetic_overflow = m_axis_arithmetic_overflow;
    end

    if (m_axis_tvalid && m_axis_tready) begin
      if (!expected_active)
        $fatal(1, "unexpected FFT output");
      if (m_axis_tdata !==
          (expected_encoding == 1 ? stimulus_word(expected_index, expected_special_power) :
           expected_power(stimulus_word(expected_index, expected_special_power))))
        $fatal(1, "FFT product seam mismatch size=%0d bin=%0d got=%h",
               expected_size, expected_index, m_axis_tdata);
      if (m_axis_frame_start !== (expected_index == 0) ||
          m_axis_tlast !== (expected_index == expected_size - 1))
        $fatal(1, "FFT frame markers mismatch size=%0d bin=%0d", expected_size,
               expected_index);
      if (m_axis_frame_timestamp != expected_timestamp ||
          m_axis_fft_size != expected_size ||
          m_axis_encoding != expected_encoding ||
          m_axis_configuration_revision != expected_config_revision ||
          m_axis_calibration_revision != expected_calibration_revision ||
          m_axis_product_revision != expected_product_revision ||
          m_axis_discontinuity != expected_discontinuity ||
          m_axis_block_exponent != 16'sd3)
        $fatal(1, "FFT metadata mismatch size=%0d bin=%0d", expected_size,
               expected_index);
      if (m_axis_frame_error != expected_frame_error)
        $fatal(1, "FFT frame error mismatch size=%0d bin=%0d got=%b", expected_size,
               expected_index, m_axis_frame_error);
      // Two -32768 components produce exactly 2^31, which still fits U32.
      // BFP also prevents core arithmetic overflow, so this configuration's
      // overflow seam must remain explicitly zero.
      if (m_axis_arithmetic_overflow || m_axis_frame_overflow_count != 0)
        $fatal(1, "spurious FFT arithmetic overflow");

      expected_index = expected_index + 1;
      total_output_bins = total_output_bins + 1;
      if (m_axis_tlast) begin
        if (expected_index != expected_size)
          $fatal(1, "FFT output length mismatch");
        expected_active = 0;
        observed_frames = observed_frames + 1;
      end
    end
  end

  initial begin
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1'b1;

    // An invalid request is rejected without consuming its first sample and
    // counted once even while TVALID remains asserted.
    cfg_fft_size = 13'd128;
    cfg_encoding = 8'd1;
    cfg_product_revision = 32'd1;
    s_axis_tvalid = 1'b1;
    repeat (4) begin
      @(posedge aclk); #1;
      if (s_axis_tready) $fatal(1, "invalid FFT configuration was accepted");
    end
    @(negedge aclk); s_axis_tvalid = 1'b0;
    @(posedge aclk); #1;
    if (configuration_error_count != 1 || !configuration_error_sticky)
      $fatal(1, "invalid FFT configuration was not counted exactly once");

    send_frame(256,  1, 64'd1000, 11, 21, 31, 1, 0, 0);
    send_frame(512,  2, 64'd2000, 12, 22, 32, 0, 0, 1);
    send_frame(1024, 1, 64'd3000, 13, 23, 33, 0, 0, 0);
    send_frame(2048, 2, 64'd5000, 14, 24, 34, 0, 0, 0);
    send_frame(4096, 1, 64'd8000, 15, 25, 35, 0, 0, 0);
    send_frame(256,  1, 64'd13000, 16, 26, 36, 0, 1, 0);

    while (expected_active || busy) @(posedge aclk);
    repeat (4) @(posedge aclk);
    #1;
    if (observed_frames != 6 || completed_frames != 6)
      $fatal(1, "FFT completed frame count mismatch observed=%0d rtl=%0d",
             observed_frames, completed_frames);
    if (accepted_input_samples != total_input_samples ||
        emitted_output_bins != total_output_bins ||
        total_input_samples != 8192 || total_output_bins != 8192)
      $fatal(1, "FFT sample/bin counters mismatch in=%0d/%0d out=%0d/%0d",
             accepted_input_samples, total_input_samples,
             emitted_output_bins, total_output_bins);
    if (event_frame_started_count != 6 ||
        event_tlast_unexpected_count == 0 || event_tlast_missing_count == 0 ||
        event_arithmetic_overflow_count != 0 ||
        event_output_halt_count == 0 || output_backpressure_cycles == 0)
      $fatal(1, "FFT event counters incomplete");
    if (!frame_error_sticky || frame_error_count < 2 ||
        descriptor_high_watermark == 0 || descriptor_high_watermark > 4)
      $fatal(1, "FFT diagnostic state mismatch");
    if ((event_sticky & 7'b1000111) != 7'b1000111)
      $fatal(1, "FFT sticky event mask mismatch: %b", event_sticky);
    $display("tb_neptune_fft_product_engine PASS");
    $finish;
  end

  initial begin
    #3000000;
    $fatal(1, "FFT product engine timeout");
  end
endmodule
