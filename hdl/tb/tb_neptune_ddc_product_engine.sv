`timescale 1ns/1ps
module tb_neptune_ddc_product_engine;
  logic clk = 0;
  logic rst_n = 0;
  logic flush = 0;
  logic clear_diagnostics = 0;
  logic cfg_commit_valid = 0;
  logic cfg_commit_ready;
  logic [63:0] cfg_activation_timestamp = 0;
  logic [31:0] cfg_ddc_revision = 0;
  logic [31:0] cfg_product_revision = 0;
  logic [31:0] cfg_phase_offset = 0;
  logic [31:0] cfg_phase_increment = 0;
  logic cfg_mixer_bypass = 1;
  logic cfg_decimator_bypass = 0;
  logic [15:0] cfg_decimation_rate = 2;
  logic [5:0] cfg_output_right_shift = 0;
  logic cfg_applied_valid;
  logic cfg_applied_ready = 0;
  logic [63:0] cfg_applied_timestamp;
  logic [31:0] cfg_applied_ddc_revision;
  logic cfg_activation_missed;
  logic cfg_activation_missed_sticky;
  logic cfg_rejected;
  logic s_axis_tvalid = 0;
  logic s_axis_tready;
  logic [31:0] s_axis_tdata = 0;
  logic [63:0] s_axis_sample_timestamp = 0;
  logic [31:0] s_axis_configuration_revision = 0;
  logic [31:0] s_axis_calibration_revision = 0;
  logic s_axis_discontinuity = 0;
  logic signed [15:0] s_axis_nco_cosine = 16'sh7fff;
  logic signed [15:0] s_axis_nco_sine = 16'sd0;
  logic [31:0] nco_lookup_phase;
  logic m_axis_tvalid;
  logic m_axis_tready = 0;
  logic [31:0] m_axis_tdata;
  logic [63:0] m_axis_first_sample_timestamp;
  logic [15:0] m_axis_input_sample_count;
  logic [31:0] m_axis_configuration_revision;
  logic [31:0] m_axis_calibration_revision;
  logic [31:0] m_axis_ddc_revision;
  logic [31:0] m_axis_product_revision;
  logic m_axis_discontinuity;
  logic m_axis_metadata_error;
  logic [31:0] m_axis_clipping_count;
  logic [63:0] accepted_input_samples;
  logic [63:0] emitted_output_samples;
  logic [63:0] preconfiguration_drop_count;
  logic [63:0] configuration_reject_count;
  logic [63:0] activation_missed_count;
  logic [63:0] mixer_clipping_count;
  logic [63:0] cic_clipping_count;
  logic [63:0] metadata_error_count;
  logic [63:0] input_backpressure_cycles;
  logic [63:0] output_backpressure_cycles;
  logic [63:0] output_overflow_count;
  logic [63:0] flush_drop_count;
  logic error_sticky;
  logic busy;
  integer output_index = 0;
  logic [31:0] held_data;
  logic [63:0] held_timestamp;
  logic held_valid = 0;

  always #5 clk = ~clk;

  neptune_ddc_product_engine #(
    .CIC_STAGES(1),
    .CIC_ACCUMULATOR_BITS(32),
    .MAX_DECIMATION_RATE(8)
  ) dut (.*);

  task automatic commit_config(
    input [63:0] activation,
    input [31:0] revision,
    input [31:0] product_revision,
    input [31:0] phase_offset,
    input [31:0] phase_increment,
    input bypass_decimator,
    input [15:0] rate
  );
    begin
      @(negedge clk);
      cfg_activation_timestamp = activation;
      cfg_ddc_revision = revision;
      cfg_product_revision = product_revision;
      cfg_phase_offset = phase_offset;
      cfg_phase_increment = phase_increment;
      cfg_mixer_bypass = 1'b1;
      cfg_decimator_bypass = bypass_decimator;
      cfg_decimation_rate = rate;
      cfg_output_right_shift = 0;
      cfg_commit_valid = 1'b1;
      do @(posedge clk); while (!cfg_commit_ready);
      #1;
      @(negedge clk); cfg_commit_valid = 1'b0;
    end
  endtask

  task automatic send_sample(
    input signed [15:0] sample_i,
    input signed [15:0] sample_q,
    input [63:0] timestamp,
    input [31:0] configuration_revision,
    input [31:0] calibration_revision,
    input discontinuity,
    input [31:0] expected_phase
  );
    begin
      @(negedge clk);
      s_axis_tdata = {sample_q, sample_i};
      s_axis_sample_timestamp = timestamp;
      s_axis_configuration_revision = configuration_revision;
      s_axis_calibration_revision = calibration_revision;
      s_axis_discontinuity = discontinuity;
      s_axis_tvalid = 1'b1;
      #1;
      while (!s_axis_tready) begin
        @(negedge clk); #1;
      end
      if (nco_lookup_phase !== expected_phase)
        $fatal(1, "DDC NCO phase mismatch ts=%0d got=%h expected=%h",
               timestamp, nco_lookup_phase, expected_phase);
      @(posedge clk); #1;
      @(negedge clk); s_axis_tvalid = 1'b0;
    end
  endtask

  always @(posedge clk) begin
    if (m_axis_tvalid && !m_axis_tready) begin
      if (held_valid &&
          (m_axis_tdata !== held_data ||
           m_axis_first_sample_timestamp !== held_timestamp))
        $fatal(1, "DDC output changed under backpressure");
      held_valid = 1'b1;
      held_data = m_axis_tdata;
      held_timestamp = m_axis_first_sample_timestamp;
    end else begin
      held_valid = 1'b0;
    end

    if (m_axis_tvalid && m_axis_tready) begin
      case (output_index)
        0: begin
          if ($signed(m_axis_tdata[15:0]) !== 30 ||
              $signed(m_axis_tdata[31:16]) !== -30 ||
              m_axis_first_sample_timestamp != 100 ||
              m_axis_input_sample_count != 2 ||
              m_axis_configuration_revision != 7 ||
              m_axis_calibration_revision != 9 ||
              m_axis_ddc_revision != 1 || m_axis_product_revision != 11 ||
              m_axis_discontinuity || m_axis_metadata_error ||
              m_axis_clipping_count != 0)
            $fatal(1, "first DDC product mismatch");
        end
        1: begin
          if ($signed(m_axis_tdata[15:0]) !== 8 ||
              $signed(m_axis_tdata[31:16]) !== -8 ||
              m_axis_first_sample_timestamp != 102 ||
              m_axis_ddc_revision != 5 || m_axis_product_revision != 15 ||
              !m_axis_discontinuity || !m_axis_metadata_error)
            $fatal(1, "DDC metadata-error product mismatch");
        end
        2: begin
          if ($signed(m_axis_tdata[15:0]) !== 9 ||
              $signed(m_axis_tdata[31:16]) !== -9 ||
              m_axis_first_sample_timestamp != 104 ||
              m_axis_input_sample_count != 1 ||
              m_axis_ddc_revision != 2 || m_axis_product_revision != 12 ||
              !m_axis_discontinuity)
            $fatal(1, "activated rate-one DDC product mismatch");
        end
        3: begin
          if ($signed(m_axis_tdata[15:0]) !== 13 ||
              $signed(m_axis_tdata[31:16]) !== -13 ||
              m_axis_first_sample_timestamp != 106 ||
              !m_axis_discontinuity)
            $fatal(1, "post-flush DDC product mismatch");
        end
        4: begin
          if ($signed(m_axis_tdata[15:0]) !== 17 ||
              $signed(m_axis_tdata[31:16]) !== -17 ||
              m_axis_first_sample_timestamp != 108 ||
              m_axis_ddc_revision != 2 || m_axis_product_revision != 12 ||
              m_axis_discontinuity)
            $fatal(1, "late DDC request changed active state");
        end
        5: begin
          if ($signed(m_axis_tdata[15:0]) !== 19 ||
              $signed(m_axis_tdata[31:16]) !== -19 ||
              m_axis_first_sample_timestamp != 109 ||
              m_axis_ddc_revision != 4 || m_axis_product_revision != 14 ||
              !m_axis_discontinuity)
            $fatal(1, "post-miss exact DDC activation mismatch");
        end
        default: $fatal(1, "unexpected DDC output");
      endcase
      output_index = output_index + 1;
    end
  end

  initial begin
    repeat (4) @(posedge clk);
    @(negedge clk); rst_n = 1'b1;

    // Invalid zero-rate config is consumed and rejected observably.
    commit_config(0, 1, 1, 0, 0, 0, 0);
    if (!cfg_rejected || configuration_reject_count != 1)
      $fatal(1, "invalid DDC configuration was not rejected");

    // A source beat offered on the same edge as the timestamp-zero bootstrap
    // commit must see an activation bubble.  It is neither accepted under the
    // old, unconfigured state nor silently counted as a preconfiguration drop.
    @(negedge clk);
    cfg_activation_timestamp = 0;
    cfg_ddc_revision = 1;
    cfg_product_revision = 11;
    cfg_phase_offset = 32'h100;
    cfg_phase_increment = 32'h3;
    cfg_mixer_bypass = 1'b1;
    cfg_decimator_bypass = 1'b0;
    cfg_decimation_rate = 2;
    cfg_output_right_shift = 0;
    cfg_commit_valid = 1'b1;
    s_axis_tdata = {-16'sd1, 16'sd1};
    s_axis_sample_timestamp = 0;
    s_axis_configuration_revision = 7;
    s_axis_calibration_revision = 9;
    s_axis_discontinuity = 1'b0;
    s_axis_tvalid = 1'b1;
    #1;
    if (!cfg_commit_ready || s_axis_tready)
      $fatal(1, "DDC bootstrap did not hold the concurrent source beat");
    @(posedge clk); #1;
    if (!cfg_applied_valid || cfg_applied_ddc_revision != 1 ||
        accepted_input_samples != 0 || preconfiguration_drop_count != 0 ||
        m_axis_tvalid || dut.group_position != 0)
      $fatal(1, "DDC bootstrap accepted or emitted the concurrent source beat");
    @(negedge clk);
    cfg_commit_valid = 1'b0;
    s_axis_tvalid = 1'b0;
    @(posedge clk); #1;
    if (accepted_input_samples != 0 || preconfiguration_drop_count != 0 ||
        m_axis_tvalid)
      $fatal(1, "DDC bootstrap produced a phantom source transfer");

    // A successful-activation record is lossless.  Its fields remain stable,
    // and no later command can be accepted, until the consumer acknowledges.
    @(negedge clk);
    cfg_activation_timestamp = 999;
    cfg_ddc_revision = 99;
    cfg_product_revision = 99;
    cfg_commit_valid = 1'b1;
    repeat (4) begin
      @(posedge clk); #1;
      if (!cfg_applied_valid || cfg_applied_timestamp != 0 ||
          cfg_applied_ddc_revision != 1 || cfg_commit_ready)
        $fatal(1, "DDC applied record was not held under backpressure");
    end
    @(negedge clk); cfg_commit_valid = 1'b0; cfg_applied_ready = 1'b1;
    @(posedge clk); #1;
    if (cfg_applied_valid)
      $fatal(1, "DDC applied record did not retire on handshake");

    // Hold the first output for several clocks and prove all data/metadata are
    // elastic.  The input must stop while that slot is occupied.
    send_sample(10, -10, 100, 7, 9, 0, 32'h100);
    // UINT64_MAX means the next safe boundary.  A request issued halfway
    // through this rate-two CIC group remains pending; it cannot split the
    // group or report success until the following group starts.
    commit_config(64'hffff_ffff_ffff_ffff, 5, 15, 32'h500, 32'h3, 0, 2);
    if (!dut.pending_valid || !dut.pending_next_safe_boundary ||
        dut.active_ddc_revision != 1 || cfg_applied_valid)
      $fatal(1, "next-boundary DDC request did not remain pending");
    send_sample(20, -20, 101, 7, 9, 0, 32'h103);
    if (!dut.pending_valid || dut.active_ddc_revision != 1 ||
        cfg_applied_valid)
      $fatal(1, "next-boundary DDC request split an in-progress group");
    wait (m_axis_tvalid);
    repeat (4) @(posedge clk);
    if (output_backpressure_cycles == 0)
      $fatal(1, "DDC output backpressure was not counted");
    @(negedge clk); m_axis_tready = 1'b1;
    wait (output_index == 1);

    send_sample(3, -3, 102, 7, 9, 0, 32'h500);
    if (cfg_applied_timestamp != 102 || cfg_applied_ddc_revision != 5 ||
        dut.active_ddc_revision != 5)
      $fatal(1, "next-safe-boundary DDC activation mismatch");
    send_sample(5, -5, 103, 8, 9, 0, 32'h503);
    wait (output_index == 2);

    // Atomic reconfiguration happens at the held sample boundary.  That
    // sample is not consumed by the activation bubble and uses the new phase.
    commit_config(104, 2, 12, 32'h200, 32'h5, 1, 1);
    send_sample(9, -9, 104, 10, 20, 0, 32'h200);
    wait (output_index == 3);
    if (cfg_applied_timestamp != 104 || cfg_applied_ddc_revision != 2 ||
        cfg_activation_missed || activation_missed_count != 0)
      $fatal(1, "DDC activation metadata mismatch");

    // Flush while a product is held.  The dropped result is counted and the
    // first following result carries discontinuity.
    @(negedge clk); m_axis_tready = 1'b0;
    send_sample(11, -11, 105, 10, 20, 0, 32'h205);
    wait (m_axis_tvalid);
    @(negedge clk); flush = 1'b1;
    @(posedge clk); #1;
    @(negedge clk); flush = 1'b0; m_axis_tready = 1'b1;
    send_sample(13, -13, 106, 10, 20, 0, 32'h200);
    wait (output_index == 4);

    // Finite targets are exact.  Offering 108 after requesting 107 must drop
    // the pending request without generating a successful-applied record or
    // changing the active revision.  A fresh command is then accepted.
    commit_config(107, 3, 13, 32'h300, 32'h7, 1, 1);
    send_sample(17, -17, 108, 10, 20, 0, 32'h205);
    if (!cfg_activation_missed || cfg_applied_valid || !cfg_commit_ready ||
        !cfg_activation_missed_sticky)
      $fatal(1, "skipped DDC target did not fail closed");
    wait (output_index == 5);
    commit_config(109, 4, 14, 32'h400, 32'h9, 1, 1);
    send_sample(19, -19, 109, 10, 20, 0, 32'h400);
    wait (output_index == 6);
    repeat (3) @(posedge clk); #1;

    if (accepted_input_samples != 9 || emitted_output_samples != 6 ||
        metadata_error_count != 1 || flush_drop_count != 1 ||
        output_overflow_count != 0 || mixer_clipping_count != 0 ||
        cic_clipping_count != 0 || preconfiguration_drop_count != 0 ||
        activation_missed_count != 1 || !cfg_activation_missed_sticky ||
        !error_sticky) begin
      $display("diag accepted=%0d emitted=%0d meta=%0d flush=%0d overflow=%0d mix=%0d cic=%0d pre=%0d sticky=%b",
               accepted_input_samples, emitted_output_samples,
               metadata_error_count, flush_drop_count, output_overflow_count,
               mixer_clipping_count, cic_clipping_count,
               preconfiguration_drop_count, error_sticky);
      $fatal(1, "DDC diagnostics mismatch");
    end
    $display("tb_neptune_ddc_product_engine PASS");
    $finish;
  end

  initial begin
    #500000;
    $fatal(1, "DDC product engine timeout");
  end
endmodule
