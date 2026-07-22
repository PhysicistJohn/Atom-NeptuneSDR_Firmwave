// SPDX-License-Identifier: MIT
// Five-stage elastic input/pre-shift/scale/complex-calibration pipeline for TX.
module neptune_tx_transform #(
  parameter integer COEFFICIENT_FRACTION_BITS = 16
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               flush,
  input  logic signed [4:0]  scale_power,
  input  logic [1:0]         channel_enable,
  input  logic [1:0]         calibration_enable,
  input  logic signed [17:0] cal_real_ch0,
  input  logic signed [17:0] cal_imag_ch0,
  input  logic signed [17:0] cal_real_ch1,
  input  logic signed [17:0] cal_imag_ch1,
  input  logic               s_valid,
  output logic               s_ready,
  input  logic [63:0]        s_data,
  output logic               m_valid,
  input  logic               m_ready,
  output logic signed [15:0] m_i_ch0,
  output logic signed [15:0] m_q_ch0,
  output logic signed [15:0] m_i_ch1,
  output logic signed [15:0] m_q_ch1,
  output logic [2:0]         m_scale_saturations,
  output logic [2:0]         m_cal_saturations
);
  logic input_valid;
  logic shift_stage_valid;
  logic stage0_valid;
  logic stage1_valid;
  logic stage2_valid;
  logic input_ready;
  logic shift_stage_ready;
  logic stage0_ready;
  logic stage1_ready;
  logic stage2_ready;

  logic [63:0]        input_data;
  logic signed [4:0]  input_scale_power;
  logic [1:0]         input_channel_enable;
  logic [1:0]         input_calibration_enable;
  logic signed [17:0] input_cal_real_ch0;
  logic signed [17:0] input_cal_imag_ch0;
  logic signed [17:0] input_cal_real_ch1;
  logic signed [17:0] input_cal_imag_ch1;

  logic               shift_stage_right;
  logic signed [31:0] shift_stage_wide_i_ch0;
  logic signed [31:0] shift_stage_wide_q_ch0;
  logic signed [31:0] shift_stage_wide_i_ch1;
  logic signed [31:0] shift_stage_wide_q_ch1;
  logic               shift_stage_sign_i_ch0;
  logic               shift_stage_sign_q_ch0;
  logic               shift_stage_sign_i_ch1;
  logic               shift_stage_sign_q_ch1;
  logic [15:0]        shift_stage_remainder_i_ch0;
  logic [15:0]        shift_stage_remainder_q_ch0;
  logic [15:0]        shift_stage_remainder_i_ch1;
  logic [15:0]        shift_stage_remainder_q_ch1;
  logic [15:0]        shift_stage_halfway;
  logic [1:0]         shift_stage_channel_enable;
  logic [1:0]         shift_stage_calibration_enable;
  logic signed [17:0] shift_stage_cal_real_ch0;
  logic signed [17:0] shift_stage_cal_imag_ch0;
  logic signed [17:0] shift_stage_cal_real_ch1;
  logic signed [17:0] shift_stage_cal_imag_ch1;

  logic signed [15:0] stage0_i_ch0;
  logic signed [15:0] stage0_q_ch0;
  logic signed [15:0] stage0_i_ch1;
  logic signed [15:0] stage0_q_ch1;
  logic [1:0]         stage0_channel_enable;
  logic [1:0]         stage0_calibration_enable;
  logic [2:0]         stage0_scale_saturations;
  logic signed [17:0] stage0_cal_real_ch0;
  logic signed [17:0] stage0_cal_imag_ch0;
  logic signed [17:0] stage0_cal_real_ch1;
  logic signed [17:0] stage0_cal_imag_ch1;

  logic signed [34:0] stage1_i_ch0;
  logic signed [34:0] stage1_q_ch0;
  logic signed [34:0] stage1_i_ch1;
  logic signed [34:0] stage1_q_ch1;
  logic [1:0]         stage1_channel_enable;
  logic [1:0]         stage1_calibration_enable;
  logic [2:0]         stage1_scale_saturations;

  logic signed [31:0] scaled_wide_i_ch0;
  logic signed [31:0] scaled_wide_q_ch0;
  logic signed [31:0] scaled_wide_i_ch1;
  logic signed [31:0] scaled_wide_q_ch1;
  logic signed [33:0] product_rr_ch0;
  logic signed [33:0] product_ii_ch0;
  logic signed [33:0] product_ri_ch0;
  logic signed [33:0] product_ir_ch0;
  logic signed [33:0] product_rr_ch1;
  logic signed [33:0] product_ii_ch1;
  logic signed [33:0] product_ri_ch1;
  logic signed [33:0] product_ir_ch1;
  logic signed [35:0] rounded_i_ch0;
  logic signed [35:0] rounded_q_ch0;
  logic signed [35:0] rounded_i_ch1;
  logic signed [35:0] rounded_q_ch1;

  logic               pre_shift_right;
  logic [4:0]         pre_shift_amount;
  logic [15:0]        pre_shift_mask;
  logic [15:0]        pre_shift_halfway;
  logic [15:0]        pre_magnitude_i_ch0;
  logic [15:0]        pre_magnitude_q_ch0;
  logic [15:0]        pre_magnitude_i_ch1;
  logic [15:0]        pre_magnitude_q_ch1;
  logic signed [31:0] pre_wide_i_ch0;
  logic signed [31:0] pre_wide_q_ch0;
  logic signed [31:0] pre_wide_i_ch1;
  logic signed [31:0] pre_wide_q_ch1;
  logic [15:0]        pre_remainder_i_ch0;
  logic [15:0]        pre_remainder_q_ch0;
  logic [15:0]        pre_remainder_i_ch1;
  logic [15:0]        pre_remainder_q_ch1;

  function automatic logic signed [31:0] finish_scale_round_even(
    input logic               right_shift,
    input logic               negative,
    input logic signed [31:0] wide_value,
    input logic [15:0]        remainder,
    input logic [15:0]        halfway
  );
    logic [31:0] rounded_magnitude;
    begin
      if (!right_shift) begin
        finish_scale_round_even = wide_value;
      end else begin
        rounded_magnitude = $unsigned(wide_value);
        if ((remainder > halfway) ||
            ((remainder == halfway) && wide_value[0]))
          rounded_magnitude = rounded_magnitude + 32'd1;
        finish_scale_round_even = negative
          ? -$signed(rounded_magnitude) : $signed(rounded_magnitude);
      end
    end
  endfunction

  function automatic logic signed [15:0] saturate_s16_32(
    input logic signed [31:0] value
  );
    begin
      if (value > 32'sd32767)
        saturate_s16_32 = 16'sh7fff;
      else if (value < -32'sd32768)
        saturate_s16_32 = -16'sd32768;
      else
        saturate_s16_32 = value[15:0];
    end
  endfunction

  function automatic logic outside_s16_32(input logic signed [31:0] value);
    begin
      outside_s16_32 = (value > 32'sd32767) || (value < -32'sd32768);
    end
  endfunction

  function automatic logic signed [35:0] calibration_round_even(
    input logic signed [34:0] value
  );
    logic [35:0] magnitude;
    logic [35:0] quotient;
    logic [COEFFICIENT_FRACTION_BITS-1:0] remainder;
    logic [COEFFICIENT_FRACTION_BITS-1:0] halfway;
    logic [35:0] rounded_magnitude;
    begin
      magnitude = value[34]
        ? $unsigned(-$signed({value[34], value}))
        : $unsigned({value[34], value});
      quotient = magnitude >> COEFFICIENT_FRACTION_BITS;
      remainder = magnitude[COEFFICIENT_FRACTION_BITS-1:0];
      halfway = {1'b1, {(COEFFICIENT_FRACTION_BITS-1){1'b0}}};
      rounded_magnitude = quotient;
      if ((remainder > halfway) ||
          ((remainder == halfway) && quotient[0]))
        rounded_magnitude = quotient + 36'd1;
      calibration_round_even = value[34]
        ? -$signed(rounded_magnitude) : $signed(rounded_magnitude);
    end
  endfunction

  function automatic logic signed [15:0] saturate_s16_36(
    input logic signed [35:0] value
  );
    begin
      if (value > 36'sd32767)
        saturate_s16_36 = 16'sh7fff;
      else if (value < -36'sd32768)
        saturate_s16_36 = -16'sd32768;
      else
        saturate_s16_36 = value[15:0];
    end
  endfunction

  function automatic logic outside_s16_36(input logic signed [35:0] value);
    begin
      outside_s16_36 = (value > 36'sd32767) || (value < -36'sd32768);
    end
  endfunction

  assign stage2_ready = !stage2_valid || m_ready;
  assign stage1_ready = !stage1_valid || stage2_ready;
  assign stage0_ready = !stage0_valid || stage1_ready;
  assign shift_stage_ready = !shift_stage_valid || stage0_ready;
  assign input_ready = !input_valid || shift_stage_ready;
  assign s_ready = input_ready && !flush;
  assign m_valid = stage2_valid;

  always_comb begin
    pre_shift_right = input_scale_power < 0;
    pre_shift_amount = pre_shift_right ? -input_scale_power : 5'd0;
    pre_shift_mask = pre_shift_right
      ? ((16'h1 << pre_shift_amount) - 16'd1) : 16'd0;
    pre_shift_halfway = pre_shift_right
      ? (16'h1 << (pre_shift_amount - 1'b1)) : 16'd0;
    pre_magnitude_i_ch0 = input_data[15]
      ? $unsigned(-$signed(input_data[15:0])) : input_data[15:0];
    pre_magnitude_q_ch0 = input_data[31]
      ? $unsigned(-$signed(input_data[31:16])) : input_data[31:16];
    pre_magnitude_i_ch1 = input_data[47]
      ? $unsigned(-$signed(input_data[47:32])) : input_data[47:32];
    pre_magnitude_q_ch1 = input_data[63]
      ? $unsigned(-$signed(input_data[63:48])) : input_data[63:48];
    pre_wide_i_ch0 = pre_shift_right
      ? $signed({16'd0, pre_magnitude_i_ch0 >> pre_shift_amount})
      : $signed({{16{input_data[15]}}, input_data[15:0]})
        <<< input_scale_power;
    pre_wide_q_ch0 = pre_shift_right
      ? $signed({16'd0, pre_magnitude_q_ch0 >> pre_shift_amount})
      : $signed({{16{input_data[31]}}, input_data[31:16]})
        <<< input_scale_power;
    pre_wide_i_ch1 = pre_shift_right
      ? $signed({16'd0, pre_magnitude_i_ch1 >> pre_shift_amount})
      : $signed({{16{input_data[47]}}, input_data[47:32]})
        <<< input_scale_power;
    pre_wide_q_ch1 = pre_shift_right
      ? $signed({16'd0, pre_magnitude_q_ch1 >> pre_shift_amount})
      : $signed({{16{input_data[63]}}, input_data[63:48]})
        <<< input_scale_power;
    pre_remainder_i_ch0 = pre_magnitude_i_ch0 & pre_shift_mask;
    pre_remainder_q_ch0 = pre_magnitude_q_ch0 & pre_shift_mask;
    pre_remainder_i_ch1 = pre_magnitude_i_ch1 & pre_shift_mask;
    pre_remainder_q_ch1 = pre_magnitude_q_ch1 & pre_shift_mask;

    scaled_wide_i_ch0 = finish_scale_round_even(
      shift_stage_right, shift_stage_sign_i_ch0, shift_stage_wide_i_ch0,
      shift_stage_remainder_i_ch0, shift_stage_halfway);
    scaled_wide_q_ch0 = finish_scale_round_even(
      shift_stage_right, shift_stage_sign_q_ch0, shift_stage_wide_q_ch0,
      shift_stage_remainder_q_ch0, shift_stage_halfway);
    scaled_wide_i_ch1 = finish_scale_round_even(
      shift_stage_right, shift_stage_sign_i_ch1, shift_stage_wide_i_ch1,
      shift_stage_remainder_i_ch1, shift_stage_halfway);
    scaled_wide_q_ch1 = finish_scale_round_even(
      shift_stage_right, shift_stage_sign_q_ch1, shift_stage_wide_q_ch1,
      shift_stage_remainder_q_ch1, shift_stage_halfway);

    product_rr_ch0 = $signed(stage0_i_ch0) * $signed(stage0_cal_real_ch0);
    product_ii_ch0 = $signed(stage0_q_ch0) * $signed(stage0_cal_imag_ch0);
    product_ri_ch0 = $signed(stage0_i_ch0) * $signed(stage0_cal_imag_ch0);
    product_ir_ch0 = $signed(stage0_q_ch0) * $signed(stage0_cal_real_ch0);
    product_rr_ch1 = $signed(stage0_i_ch1) * $signed(stage0_cal_real_ch1);
    product_ii_ch1 = $signed(stage0_q_ch1) * $signed(stage0_cal_imag_ch1);
    product_ri_ch1 = $signed(stage0_i_ch1) * $signed(stage0_cal_imag_ch1);
    product_ir_ch1 = $signed(stage0_q_ch1) * $signed(stage0_cal_real_ch1);

    rounded_i_ch0 = calibration_round_even(stage1_i_ch0);
    rounded_q_ch0 = calibration_round_even(stage1_q_ch0);
    rounded_i_ch1 = calibration_round_even(stage1_i_ch1);
    rounded_q_ch1 = calibration_round_even(stage1_q_ch1);
  end

  always_ff @(posedge clk) begin
    if (!rst_n || flush) begin
      input_valid               <= 1'b0;
      input_data                <= 64'd0;
      input_scale_power         <= 5'sd0;
      input_channel_enable      <= 2'b00;
      input_calibration_enable  <= 2'b00;
      input_cal_real_ch0        <= 18'sd0;
      input_cal_imag_ch0        <= 18'sd0;
      input_cal_real_ch1        <= 18'sd0;
      input_cal_imag_ch1        <= 18'sd0;
      shift_stage_valid         <= 1'b0;
      shift_stage_right         <= 1'b0;
      shift_stage_wide_i_ch0    <= 32'sd0;
      shift_stage_wide_q_ch0    <= 32'sd0;
      shift_stage_wide_i_ch1    <= 32'sd0;
      shift_stage_wide_q_ch1    <= 32'sd0;
      shift_stage_sign_i_ch0    <= 1'b0;
      shift_stage_sign_q_ch0    <= 1'b0;
      shift_stage_sign_i_ch1    <= 1'b0;
      shift_stage_sign_q_ch1    <= 1'b0;
      shift_stage_remainder_i_ch0 <= 16'd0;
      shift_stage_remainder_q_ch0 <= 16'd0;
      shift_stage_remainder_i_ch1 <= 16'd0;
      shift_stage_remainder_q_ch1 <= 16'd0;
      shift_stage_halfway       <= 16'd0;
      shift_stage_channel_enable <= 2'b00;
      shift_stage_calibration_enable <= 2'b00;
      shift_stage_cal_real_ch0  <= 18'sd0;
      shift_stage_cal_imag_ch0  <= 18'sd0;
      shift_stage_cal_real_ch1  <= 18'sd0;
      shift_stage_cal_imag_ch1  <= 18'sd0;
      stage0_valid              <= 1'b0;
      stage1_valid              <= 1'b0;
      stage2_valid              <= 1'b0;
      stage0_i_ch0              <= 16'sd0;
      stage0_q_ch0              <= 16'sd0;
      stage0_i_ch1              <= 16'sd0;
      stage0_q_ch1              <= 16'sd0;
      stage0_channel_enable     <= 2'b00;
      stage0_calibration_enable <= 2'b00;
      stage0_scale_saturations  <= 3'd0;
      stage0_cal_real_ch0       <= 18'sd0;
      stage0_cal_imag_ch0       <= 18'sd0;
      stage0_cal_real_ch1       <= 18'sd0;
      stage0_cal_imag_ch1       <= 18'sd0;
      stage1_i_ch0              <= 35'sd0;
      stage1_q_ch0              <= 35'sd0;
      stage1_i_ch1              <= 35'sd0;
      stage1_q_ch1              <= 35'sd0;
      stage1_channel_enable     <= 2'b00;
      stage1_calibration_enable <= 2'b00;
      stage1_scale_saturations  <= 3'd0;
      m_i_ch0                   <= 16'sd0;
      m_q_ch0                   <= 16'sd0;
      m_i_ch1                   <= 16'sd0;
      m_q_ch1                   <= 16'sd0;
      m_scale_saturations       <= 3'd0;
      m_cal_saturations         <= 3'd0;
    end else begin
      if (stage2_ready) begin
        stage2_valid <= stage1_valid;
        if (stage1_valid) begin
          m_i_ch0 <= stage1_channel_enable[0]
            ? saturate_s16_36(rounded_i_ch0) : 16'sd0;
          m_q_ch0 <= stage1_channel_enable[0]
            ? saturate_s16_36(rounded_q_ch0) : 16'sd0;
          m_i_ch1 <= stage1_channel_enable[1]
            ? saturate_s16_36(rounded_i_ch1) : 16'sd0;
          m_q_ch1 <= stage1_channel_enable[1]
            ? saturate_s16_36(rounded_q_ch1) : 16'sd0;
          m_scale_saturations <= stage1_scale_saturations;
          m_cal_saturations <=
            (stage1_channel_enable[0] && stage1_calibration_enable[0] &&
             outside_s16_36(rounded_i_ch0)) +
            (stage1_channel_enable[0] && stage1_calibration_enable[0] &&
             outside_s16_36(rounded_q_ch0)) +
            (stage1_channel_enable[1] && stage1_calibration_enable[1] &&
             outside_s16_36(rounded_i_ch1)) +
            (stage1_channel_enable[1] && stage1_calibration_enable[1] &&
             outside_s16_36(rounded_q_ch1));
        end
      end

      if (stage1_ready) begin
        stage1_valid <= stage0_valid;
        if (stage0_valid) begin
          stage1_i_ch0 <= stage0_calibration_enable[0]
            ? $signed(product_rr_ch0) - $signed(product_ii_ch0)
            : $signed({{19{stage0_i_ch0[15]}}, stage0_i_ch0})
              <<< COEFFICIENT_FRACTION_BITS;
          stage1_q_ch0 <= stage0_calibration_enable[0]
            ? $signed(product_ri_ch0) + $signed(product_ir_ch0)
            : $signed({{19{stage0_q_ch0[15]}}, stage0_q_ch0})
              <<< COEFFICIENT_FRACTION_BITS;
          stage1_i_ch1 <= stage0_calibration_enable[1]
            ? $signed(product_rr_ch1) - $signed(product_ii_ch1)
            : $signed({{19{stage0_i_ch1[15]}}, stage0_i_ch1})
              <<< COEFFICIENT_FRACTION_BITS;
          stage1_q_ch1 <= stage0_calibration_enable[1]
            ? $signed(product_ri_ch1) + $signed(product_ir_ch1)
            : $signed({{19{stage0_q_ch1[15]}}, stage0_q_ch1})
              <<< COEFFICIENT_FRACTION_BITS;
          stage1_channel_enable     <= stage0_channel_enable;
          stage1_calibration_enable <= stage0_calibration_enable;
          stage1_scale_saturations  <= stage0_scale_saturations;
        end
      end

      if (stage0_ready) begin
        stage0_valid <= shift_stage_valid;
        if (shift_stage_valid) begin
          stage0_i_ch0 <= shift_stage_channel_enable[0]
            ? saturate_s16_32(scaled_wide_i_ch0) : 16'sd0;
          stage0_q_ch0 <= shift_stage_channel_enable[0]
            ? saturate_s16_32(scaled_wide_q_ch0) : 16'sd0;
          stage0_i_ch1 <= shift_stage_channel_enable[1]
            ? saturate_s16_32(scaled_wide_i_ch1) : 16'sd0;
          stage0_q_ch1 <= shift_stage_channel_enable[1]
            ? saturate_s16_32(scaled_wide_q_ch1) : 16'sd0;
          stage0_channel_enable     <= shift_stage_channel_enable;
          stage0_calibration_enable <= shift_stage_calibration_enable;
          stage0_cal_real_ch0       <= shift_stage_cal_real_ch0;
          stage0_cal_imag_ch0       <= shift_stage_cal_imag_ch0;
          stage0_cal_real_ch1       <= shift_stage_cal_real_ch1;
          stage0_cal_imag_ch1       <= shift_stage_cal_imag_ch1;
          stage0_scale_saturations <=
            (shift_stage_channel_enable[0] &&
             outside_s16_32(scaled_wide_i_ch0)) +
            (shift_stage_channel_enable[0] &&
             outside_s16_32(scaled_wide_q_ch0)) +
            (shift_stage_channel_enable[1] &&
             outside_s16_32(scaled_wide_i_ch1)) +
            (shift_stage_channel_enable[1] &&
             outside_s16_32(scaled_wide_q_ch1));
        end
      end

      if (shift_stage_ready) begin
        shift_stage_valid <= input_valid;
        if (input_valid) begin
          shift_stage_right          <= pre_shift_right;
          shift_stage_wide_i_ch0     <= pre_wide_i_ch0;
          shift_stage_wide_q_ch0     <= pre_wide_q_ch0;
          shift_stage_wide_i_ch1     <= pre_wide_i_ch1;
          shift_stage_wide_q_ch1     <= pre_wide_q_ch1;
          shift_stage_sign_i_ch0     <= input_data[15];
          shift_stage_sign_q_ch0     <= input_data[31];
          shift_stage_sign_i_ch1     <= input_data[47];
          shift_stage_sign_q_ch1     <= input_data[63];
          shift_stage_remainder_i_ch0 <= pre_remainder_i_ch0;
          shift_stage_remainder_q_ch0 <= pre_remainder_q_ch0;
          shift_stage_remainder_i_ch1 <= pre_remainder_i_ch1;
          shift_stage_remainder_q_ch1 <= pre_remainder_q_ch1;
          shift_stage_halfway        <= pre_shift_halfway;
          shift_stage_channel_enable <= input_channel_enable;
          shift_stage_calibration_enable <= input_calibration_enable;
          shift_stage_cal_real_ch0   <= input_cal_real_ch0;
          shift_stage_cal_imag_ch0   <= input_cal_imag_ch0;
          shift_stage_cal_real_ch1   <= input_cal_real_ch1;
          shift_stage_cal_imag_ch1   <= input_cal_imag_ch1;
        end
      end

      if (input_ready) begin
        input_valid <= s_valid;
        if (s_valid) begin
          input_data               <= s_data;
          input_scale_power        <= scale_power;
          input_channel_enable     <= channel_enable;
          input_calibration_enable <= calibration_enable;
          input_cal_real_ch0       <= cal_real_ch0;
          input_cal_imag_ch0       <= cal_imag_ch0;
          input_cal_real_ch1       <= cal_real_ch1;
          input_cal_imag_ch1       <= cal_imag_ch1;
        end
      end
    end
  end
endmodule
