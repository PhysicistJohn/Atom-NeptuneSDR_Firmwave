// SPDX-License-Identifier: MIT
// Board-independent transmit stream controller.  This block deliberately
// stops at a dual-channel sample/ready contact; the revision-matched AD9361
// interface, clocking, interpolation filter, and pins belong in the board top.
module neptune_tx_datapath #(
  parameter integer MAX_INTERPOLATION = 16,
  parameter integer COEFFICIENT_FRACTION_BITS = 16,
  parameter integer CALIBRATION_L1_LIMIT = 131072
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic [63:0]        sample_timestamp,

  // The PS authenticates the arm operation.  The existing PL safety gate is
  // still authoritative after that authentication.
  input  logic               persistent_inhibit,
  input  logic               hard_disable,
  input  logic               thermal_fault,
  input  logic               watchdog_fault,
  input  logic               rf_pll_locked,
  input  logic               authenticated_arm_pulse,
  input  logic               authenticated_disarm_pulse,
  input  logic               clear_faults_pulse,

  // One atomic schedule command.  A continuous command requires a zero burst
  // length; a burst command requires a nonzero length.  The start timestamp
  // must be strictly in the future when the command is accepted.
  input  logic               schedule_valid,
  output logic               schedule_ready,
  input  logic               schedule_explicit_enable,
  input  logic               schedule_source_generated,
  input  logic               schedule_continuous,
  input  logic [1:0]         schedule_channel_enable,
  input  logic [63:0]        schedule_start_timestamp,
  input  logic [63:0]        schedule_burst_sample_count,
  input  logic [7:0]         schedule_interpolation_factor,
  input  logic signed [4:0]  schedule_scale_power,
  input  logic [1:0]         schedule_calibration_enable,
  input  logic signed [17:0] schedule_cal_real_ch0,
  input  logic signed [17:0] schedule_cal_imag_ch0,
  input  logic signed [17:0] schedule_cal_real_ch1,
  input  logic signed [17:0] schedule_cal_imag_ch1,

  // Packed little-lane sample words: ch0 I, ch0 Q, ch1 I, ch1 Q.
  input  logic               s_host_valid,
  output logic               s_host_ready,
  input  logic [63:0]        s_host_data,
  input  logic               s_generated_valid,
  output logic               s_generated_ready,
  input  logic [63:0]        s_generated_data,

  // Narrow board-facing contact.  Both channels transfer atomically.  A
  // disabled channel is zero and its enable bit remains low.
  output logic               m_tx_valid,
  input  logic               m_tx_ready,
  output logic [63:0]        m_tx_timestamp,
  output logic [1:0]         m_tx_channel_enable,
  output logic signed [15:0] m_tx_i_ch0,
  output logic signed [15:0] m_tx_q_ch0,
  output logic signed [15:0] m_tx_i_ch1,
  output logic signed [15:0] m_tx_q_ch1,
  output logic [1:0]         rf_tx_enable,

  // State and telemetry contacts for the register/status plane.
  output logic               tx_armed,
  output logic               schedule_pending,
  output logic               running,
  output logic               schedule_accepted_pulse,
  output logic               start_rejected_pulse,
  output logic [3:0]         last_start_reject_reason,
  output logic               burst_complete_pulse,
  output logic               underflow_sticky,
  output logic               malformed_start_sticky,
  output logic               late_start_sticky,
  output logic               datapath_fault_sticky,
  output logic               discontinuity_sticky,
  output logic [31:0]        discontinuity_revision,
  output logic [31:0]        tx_disarm_revision,
  output logic [7:0]         last_disarm_reason,
  output logic [63:0]        tx_sample_count,
  output logic [63:0]        session_sample_count,
  output logic [63:0]        burst_samples_remaining,
  output logic [63:0]        source_sample_count,
  output logic [63:0]        underflow_count,
  output logic [63:0]        backpressure_cycle_count,
  output logic [63:0]        scale_saturation_count,
  output logic [63:0]        calibration_saturation_count
);
  localparam logic [3:0] REJECT_NONE        = 4'd0;
  localparam logic [3:0] REJECT_MALFORMED   = 4'd1;
  localparam logic [3:0] REJECT_LATE        = 4'd2;
  localparam logic [3:0] REJECT_MISSED      = 4'd3;
  localparam logic [3:0] REJECT_NOT_ARMED   = 4'd4;
  localparam logic [3:0] REJECT_UNDERFLOW   = 4'd5;
  localparam logic [3:0] REJECT_UNSAFE      = 4'd6;

  logic               cfg_explicit_enable;
  logic               cfg_source_generated;
  logic               cfg_continuous;
  logic [1:0]         cfg_channel_enable;
  logic [63:0]        cfg_start_timestamp;
  logic [7:0]         cfg_interpolation_factor;
  logic signed [4:0]  cfg_scale_power;
  logic [1:0]         cfg_calibration_enable;
  logic signed [17:0] cfg_cal_real_ch0;
  logic signed [17:0] cfg_cal_imag_ch0;
  logic signed [17:0] cfg_cal_real_ch1;
  logic signed [17:0] cfg_cal_imag_ch1;

  logic               sample_buffer_valid;
  logic signed [15:0] sample_buffer_i_ch0;
  logic signed [15:0] sample_buffer_q_ch0;
  logic signed [15:0] sample_buffer_i_ch1;
  logic signed [15:0] sample_buffer_q_ch1;
  logic [2:0]         sample_buffer_scale_saturations;
  logic [2:0]         sample_buffer_cal_saturations;
  logic [7:0]         repeat_samples_remaining;
  logic [63:0]        next_output_timestamp;

  logic               selected_source_valid;
  logic               selected_source_ready;
  logic [63:0]        selected_source_data;
  logic               source_fire;
  logic               transform_flush;
  logic               transform_s_valid;
  logic               transform_s_ready;
  logic               transform_m_valid;
  logic               transform_m_ready;
  logic               transform_fire;
  logic signed [15:0] transform_i_ch0;
  logic signed [15:0] transform_q_ch0;
  logic signed [15:0] transform_i_ch1;
  logic signed [15:0] transform_q_ch1;
  logic [2:0]         transform_scale_saturations;
  logic [2:0]         transform_cal_saturations;
  logic               output_fire;
  logic               output_phase;
  logic               start_due;
  logic               start_missed;
  logic               burst_last_now;
  logic               buffer_released_now;
  logic               source_accept_window;
  logic               unsafe_external;
  logic               unsafe_session_now;
  logic               start_auth_failure_now;
  logic               start_underflow_now;
  logic               running_underflow_now;
  logic               fatal_session_fault_now;
  logic               internal_watchdog_fault;
  logic               internal_disarm_pulse;
  logic               pre_safety_valid;

  logic               gate0_armed;
  logic               gate1_armed;
  logic               gate0_valid;
  logic               gate1_valid;
  logic signed [15:0] gate0_i;
  logic signed [15:0] gate0_q;
  logic signed [15:0] gate1_i;
  logic signed [15:0] gate1_q;
  logic [31:0]        gate1_disarm_revision;
  logic [7:0]         gate1_disarm_reason;

  logic               malformed_command;
  logic               late_command;
  logic               unsafe_command;
  logic               coefficient_command_valid;

  function automatic [18:0] coefficient_magnitude(
    input logic signed [17:0] value
  );
    logic signed [18:0] extended_value;
    begin
      extended_value = {value[17], value};
      coefficient_magnitude = extended_value < 0
        ? $unsigned(-extended_value) : $unsigned(extended_value);
    end
  endfunction

  wire [19:0] command_l1_ch0 =
    coefficient_magnitude(schedule_cal_real_ch0) +
    coefficient_magnitude(schedule_cal_imag_ch0);
  wire [19:0] command_l1_ch1 =
    coefficient_magnitude(schedule_cal_real_ch1) +
    coefficient_magnitude(schedule_cal_imag_ch1);

  always_comb begin
    coefficient_command_valid =
      (!schedule_calibration_enable[0] ||
       command_l1_ch0 <= CALIBRATION_L1_LIMIT) &&
      (!schedule_calibration_enable[1] ||
       command_l1_ch1 <= CALIBRATION_L1_LIMIT);
    malformed_command = !schedule_explicit_enable ||
      schedule_channel_enable == 2'b00 ||
      schedule_interpolation_factor == 0 ||
      schedule_interpolation_factor > MAX_INTERPOLATION ||
      schedule_scale_power == -5'sd16 ||
      (schedule_continuous
        ? schedule_burst_sample_count != 0
        : schedule_burst_sample_count == 0) ||
      !coefficient_command_valid;
    late_command = schedule_start_timestamp <= sample_timestamp;
    unsafe_command = unsafe_external || datapath_fault_sticky;
  end

  assign schedule_ready = !schedule_pending && !running;

  always_comb begin
    selected_source_valid = cfg_source_generated
      ? s_generated_valid : s_host_valid;
    selected_source_data = cfg_source_generated
      ? s_generated_data : s_host_data;
    s_host_ready = !cfg_source_generated && selected_source_ready;
    s_generated_ready = cfg_source_generated && selected_source_ready;
  end

  assign unsafe_external = persistent_inhibit || hard_disable ||
                           thermal_fault || watchdog_fault || !rf_pll_locked;
  assign start_due = schedule_pending &&
                     sample_timestamp == cfg_start_timestamp;
  assign start_missed = schedule_pending &&
                        sample_timestamp > cfg_start_timestamp;
  assign start_auth_failure_now = start_due && !tx_armed;
  assign start_underflow_now = start_due && !sample_buffer_valid;
  assign running_underflow_now = running && m_tx_ready &&
                                 !sample_buffer_valid;
  assign fatal_session_fault_now = start_missed ||
                                   start_auth_failure_now ||
                                   start_underflow_now ||
                                   running_underflow_now;
  assign unsafe_session_now = (schedule_pending || running) && unsafe_external;
  assign internal_watchdog_fault = watchdog_fault ||
                                    datapath_fault_sticky ||
                                    fatal_session_fault_now;

  assign output_phase = running || start_due;
  assign pre_safety_valid = output_phase && sample_buffer_valid &&
                            cfg_explicit_enable &&
                            !authenticated_disarm_pulse;
  assign output_fire = m_tx_valid && m_tx_ready;
  assign burst_last_now = output_fire && !cfg_continuous &&
                          burst_samples_remaining == 64'd1;
  assign internal_disarm_pulse = authenticated_disarm_pulse ||
                                 burst_last_now;
  assign buffer_released_now = output_fire &&
                               repeat_samples_remaining == 8'd1 &&
                               !burst_last_now;
  assign source_accept_window =
    (schedule_pending && sample_timestamp < cfg_start_timestamp) ||
    running ||
    (start_due && sample_buffer_valid && tx_armed);
  wire source_accept_enable = source_accept_window &&
                              !unsafe_external &&
                              !datapath_fault_sticky &&
                              !fatal_session_fault_now;
  assign transform_s_valid = selected_source_valid && source_accept_enable;
  assign selected_source_ready = source_accept_enable && transform_s_ready;
  assign source_fire = selected_source_valid && selected_source_ready;
  assign transform_m_ready = (!sample_buffer_valid || buffer_released_now) &&
                             (schedule_pending || running || start_due) &&
                             !fatal_session_fault_now && !unsafe_external;
  assign transform_fire = transform_m_valid && transform_m_ready;
  assign transform_flush = unsafe_session_now ||
                           authenticated_disarm_pulse ||
                           fatal_session_fault_now || burst_last_now ||
                           (schedule_valid && schedule_ready);

  neptune_tx_transform #(
    .COEFFICIENT_FRACTION_BITS(COEFFICIENT_FRACTION_BITS)
  ) transform (
    .clk(clk),
    .rst_n(rst_n),
    .flush(transform_flush),
    .scale_power(cfg_scale_power),
    .channel_enable(cfg_channel_enable),
    .calibration_enable(cfg_calibration_enable),
    .cal_real_ch0(cfg_cal_real_ch0),
    .cal_imag_ch0(cfg_cal_imag_ch0),
    .cal_real_ch1(cfg_cal_real_ch1),
    .cal_imag_ch1(cfg_cal_imag_ch1),
    .s_valid(transform_s_valid),
    .s_ready(transform_s_ready),
    .s_data(selected_source_data),
    .m_valid(transform_m_valid),
    .m_ready(transform_m_ready),
    .m_i_ch0(transform_i_ch0),
    .m_q_ch0(transform_q_ch0),
    .m_i_ch1(transform_i_ch1),
    .m_q_ch1(transform_q_ch1),
    .m_scale_saturations(transform_scale_saturations),
    .m_cal_saturations(transform_cal_saturations)
  );

  neptune_tx_safety_gate safety_ch0 (
    .clk(clk),
    .rst_n(rst_n),
    .persistent_inhibit(persistent_inhibit),
    .hard_disable(hard_disable),
    .thermal_fault(thermal_fault),
    .watchdog_fault(internal_watchdog_fault),
    .rf_pll_locked(rf_pll_locked),
    .authenticated_arm_pulse(authenticated_arm_pulse),
    .authenticated_disarm_pulse(internal_disarm_pulse),
    .sample_valid(pre_safety_valid),
    .sample_i(cfg_channel_enable[0] ? sample_buffer_i_ch0 : 16'sd0),
    .sample_q(cfg_channel_enable[0] ? sample_buffer_q_ch0 : 16'sd0),
    .tx_armed(gate0_armed),
    .tx_sample_valid(gate0_valid),
    .tx_sample_i(gate0_i),
    .tx_sample_q(gate0_q),
    .disarm_revision(tx_disarm_revision),
    .last_disarm_reason(last_disarm_reason)
  );

  neptune_tx_safety_gate safety_ch1 (
    .clk(clk),
    .rst_n(rst_n),
    .persistent_inhibit(persistent_inhibit),
    .hard_disable(hard_disable),
    .thermal_fault(thermal_fault),
    .watchdog_fault(internal_watchdog_fault),
    .rf_pll_locked(rf_pll_locked),
    .authenticated_arm_pulse(authenticated_arm_pulse),
    .authenticated_disarm_pulse(internal_disarm_pulse),
    .sample_valid(pre_safety_valid),
    .sample_i(cfg_channel_enable[1] ? sample_buffer_i_ch1 : 16'sd0),
    .sample_q(cfg_channel_enable[1] ? sample_buffer_q_ch1 : 16'sd0),
    .tx_armed(gate1_armed),
    .tx_sample_valid(gate1_valid),
    .tx_sample_i(gate1_i),
    .tx_sample_q(gate1_q),
    .disarm_revision(gate1_disarm_revision),
    .last_disarm_reason(gate1_disarm_reason)
  );

  always_comb begin
    tx_armed = gate0_armed && gate1_armed;
    m_tx_valid = gate0_valid && gate1_valid;
    m_tx_timestamp = next_output_timestamp;
    m_tx_channel_enable = m_tx_valid ? cfg_channel_enable : 2'b00;
    m_tx_i_ch0 = gate0_i;
    m_tx_q_ch0 = gate0_q;
    m_tx_i_ch1 = gate1_i;
    m_tx_q_ch1 = gate1_q;
    rf_tx_enable = m_tx_valid ? cfg_channel_enable : 2'b00;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cfg_explicit_enable              <= 1'b0;
      cfg_source_generated             <= 1'b0;
      cfg_continuous                   <= 1'b0;
      cfg_channel_enable               <= 2'b00;
      cfg_start_timestamp              <= 64'd0;
      cfg_interpolation_factor         <= 8'd1;
      cfg_scale_power                  <= 5'sd0;
      cfg_calibration_enable           <= 2'b00;
      cfg_cal_real_ch0                 <= 18'sd65536;
      cfg_cal_imag_ch0                 <= 18'sd0;
      cfg_cal_real_ch1                 <= 18'sd65536;
      cfg_cal_imag_ch1                 <= 18'sd0;
      schedule_pending                 <= 1'b0;
      running                          <= 1'b0;
      schedule_accepted_pulse          <= 1'b0;
      start_rejected_pulse             <= 1'b0;
      last_start_reject_reason         <= REJECT_NONE;
      burst_complete_pulse             <= 1'b0;
      sample_buffer_valid              <= 1'b0;
      sample_buffer_i_ch0              <= 16'sd0;
      sample_buffer_q_ch0              <= 16'sd0;
      sample_buffer_i_ch1              <= 16'sd0;
      sample_buffer_q_ch1              <= 16'sd0;
      sample_buffer_scale_saturations  <= 3'd0;
      sample_buffer_cal_saturations    <= 3'd0;
      repeat_samples_remaining         <= 8'd0;
      next_output_timestamp            <= 64'd0;
      underflow_sticky                 <= 1'b0;
      malformed_start_sticky           <= 1'b0;
      late_start_sticky                <= 1'b0;
      datapath_fault_sticky            <= 1'b0;
      discontinuity_sticky             <= 1'b0;
      discontinuity_revision           <= 32'd1;
      tx_sample_count                  <= 64'd0;
      session_sample_count             <= 64'd0;
      burst_samples_remaining          <= 64'd0;
      source_sample_count              <= 64'd0;
      underflow_count                  <= 64'd0;
      backpressure_cycle_count         <= 64'd0;
      scale_saturation_count           <= 64'd0;
      calibration_saturation_count     <= 64'd0;
    end else begin
      schedule_accepted_pulse <= 1'b0;
      start_rejected_pulse    <= 1'b0;
      burst_complete_pulse    <= 1'b0;

      if (m_tx_valid && !m_tx_ready)
        backpressure_cycle_count <= backpressure_cycle_count + 64'd1;

      if (clear_faults_pulse && !tx_armed &&
          !schedule_pending && !running) begin
        underflow_sticky       <= 1'b0;
        malformed_start_sticky <= 1'b0;
        late_start_sticky      <= 1'b0;
        datapath_fault_sticky  <= 1'b0;
        discontinuity_sticky   <= 1'b0;
      end

      if (unsafe_session_now) begin
        schedule_pending        <= 1'b0;
        running                 <= 1'b0;
        cfg_explicit_enable     <= 1'b0;
        cfg_channel_enable      <= 2'b00;
        sample_buffer_valid     <= 1'b0;
        repeat_samples_remaining <= 8'd0;
        burst_samples_remaining <= 64'd0;
        discontinuity_sticky    <= 1'b1;
        discontinuity_revision  <= discontinuity_revision + 32'd1;
        if (thermal_fault || watchdog_fault || !rf_pll_locked)
          datapath_fault_sticky <= 1'b1;
      end else if (authenticated_disarm_pulse) begin
        schedule_pending         <= 1'b0;
        running                  <= 1'b0;
        cfg_explicit_enable      <= 1'b0;
        cfg_channel_enable       <= 2'b00;
        sample_buffer_valid      <= 1'b0;
        repeat_samples_remaining <= 8'd0;
        burst_samples_remaining  <= 64'd0;
      end else if (fatal_session_fault_now) begin
        schedule_pending         <= 1'b0;
        running                  <= 1'b0;
        cfg_explicit_enable      <= 1'b0;
        cfg_channel_enable       <= 2'b00;
        sample_buffer_valid      <= 1'b0;
        repeat_samples_remaining <= 8'd0;
        burst_samples_remaining  <= 64'd0;
        start_rejected_pulse     <= 1'b1;
        datapath_fault_sticky    <= 1'b1;
        discontinuity_sticky     <= 1'b1;
        discontinuity_revision   <= discontinuity_revision + 32'd1;
        if (start_missed) begin
          last_start_reject_reason <= REJECT_MISSED;
          late_start_sticky        <= 1'b1;
        end else if (start_auth_failure_now) begin
          last_start_reject_reason <= REJECT_NOT_ARMED;
        end else begin
          last_start_reject_reason <= REJECT_UNDERFLOW;
          underflow_sticky         <= 1'b1;
          underflow_count          <= underflow_count + 64'd1;
        end
      end else begin
        if (schedule_valid && schedule_ready) begin
          if (malformed_command) begin
            start_rejected_pulse       <= 1'b1;
            malformed_start_sticky     <= 1'b1;
            last_start_reject_reason   <= REJECT_MALFORMED;
          end else if (late_command) begin
            start_rejected_pulse       <= 1'b1;
            late_start_sticky          <= 1'b1;
            last_start_reject_reason   <= REJECT_LATE;
          end else if (unsafe_command) begin
            start_rejected_pulse       <= 1'b1;
            last_start_reject_reason   <= REJECT_UNSAFE;
          end else begin
            cfg_explicit_enable        <= schedule_explicit_enable;
            cfg_source_generated       <= schedule_source_generated;
            cfg_continuous             <= schedule_continuous;
            cfg_channel_enable         <= schedule_channel_enable;
            cfg_start_timestamp        <= schedule_start_timestamp;
            cfg_interpolation_factor   <= schedule_interpolation_factor;
            cfg_scale_power            <= schedule_scale_power;
            cfg_calibration_enable     <= schedule_calibration_enable;
            cfg_cal_real_ch0           <= schedule_cal_real_ch0;
            cfg_cal_imag_ch0           <= schedule_cal_imag_ch0;
            cfg_cal_real_ch1           <= schedule_cal_real_ch1;
            cfg_cal_imag_ch1           <= schedule_cal_imag_ch1;
            schedule_pending           <= 1'b1;
            running                    <= 1'b0;
            schedule_accepted_pulse    <= 1'b1;
            last_start_reject_reason   <= REJECT_NONE;
            sample_buffer_valid        <= 1'b0;
            repeat_samples_remaining   <= 8'd0;
            next_output_timestamp      <= schedule_start_timestamp;
            session_sample_count       <= 64'd0;
            burst_samples_remaining    <= schedule_burst_sample_count;
          end
        end

        if (start_due) begin
          schedule_pending <= 1'b0;
          running          <= 1'b1;
        end

        if (source_fire) begin
          source_sample_count <= source_sample_count + 64'd1;
        end

        if (transform_fire) begin
          sample_buffer_valid             <= 1'b1;
          sample_buffer_i_ch0             <= transform_i_ch0;
          sample_buffer_q_ch0             <= transform_q_ch0;
          sample_buffer_i_ch1             <= transform_i_ch1;
          sample_buffer_q_ch1             <= transform_q_ch1;
          sample_buffer_scale_saturations <= transform_scale_saturations;
          sample_buffer_cal_saturations   <= transform_cal_saturations;
          repeat_samples_remaining        <= cfg_interpolation_factor;
        end

        if (output_fire) begin
          tx_sample_count              <= tx_sample_count + 64'd1;
          session_sample_count         <= session_sample_count + 64'd1;
          next_output_timestamp        <= next_output_timestamp + 64'd1;
          scale_saturation_count       <= scale_saturation_count +
                                          sample_buffer_scale_saturations;
          calibration_saturation_count <= calibration_saturation_count +
                                          sample_buffer_cal_saturations;
          if (!cfg_continuous)
            burst_samples_remaining <= burst_samples_remaining - 64'd1;

          if (repeat_samples_remaining > 8'd1) begin
            repeat_samples_remaining <= repeat_samples_remaining - 8'd1;
          end else if (!transform_fire) begin
            sample_buffer_valid      <= 1'b0;
            repeat_samples_remaining <= 8'd0;
          end

          if (burst_last_now) begin
            schedule_pending         <= 1'b0;
            running                  <= 1'b0;
            cfg_explicit_enable      <= 1'b0;
            cfg_channel_enable       <= 2'b00;
            sample_buffer_valid      <= 1'b0;
            repeat_samples_remaining <= 8'd0;
            burst_samples_remaining  <= 64'd0;
            burst_complete_pulse     <= 1'b1;
          end
        end
      end
    end
  end
endmodule
