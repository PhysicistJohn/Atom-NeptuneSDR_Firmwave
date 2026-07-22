// SPDX-License-Identifier: MIT
// Portable transaction model / synthesis contact for the generated
// xilinx.com:ip:xfft:9.1 instance named neptune_xfft_4096.
//
// Icarus uses the model below to verify the surrounding controller, framing,
// metadata, and backpressure contracts without licensed vendor libraries. It
// deliberately echoes a completed frame rather than calculating a DFT and is
// therefore not a bit-accurate FFT model. Synthesis without the generated IP
// sees only a black box, so the transaction model can never become firmware.
`ifndef NEPTUNE_XFFT_VENDOR_IP
`ifdef SYNTHESIS
(* black_box *)
module neptune_xfft_4096 (
  input  wire        aclk,
  input  wire        aresetn,
  input  wire [15:0] s_axis_config_tdata,
  input  wire        s_axis_config_tvalid,
  output wire        s_axis_config_tready,
  input  wire [31:0] s_axis_data_tdata,
  input  wire        s_axis_data_tvalid,
  output wire        s_axis_data_tready,
  input  wire        s_axis_data_tlast,
  output wire [31:0] m_axis_data_tdata,
  output wire [7:0]  m_axis_data_tuser,
  output wire        m_axis_data_tvalid,
  input  wire        m_axis_data_tready,
  output wire        m_axis_data_tlast,
  output wire [7:0]  m_axis_status_tdata,
  output wire        m_axis_status_tvalid,
  input  wire        m_axis_status_tready,
  output wire        event_frame_started,
  output wire        event_tlast_unexpected,
  output wire        event_tlast_missing,
  output wire        event_status_channel_halt,
  output wire        event_data_in_channel_halt,
  output wire        event_data_out_channel_halt
);
endmodule
`else
module neptune_xfft_4096 (
  input  logic        aclk,
  input  logic        aresetn,
  input  logic [15:0] s_axis_config_tdata,
  input  logic        s_axis_config_tvalid,
  output logic        s_axis_config_tready,
  input  logic [31:0] s_axis_data_tdata,
  input  logic        s_axis_data_tvalid,
  output logic        s_axis_data_tready,
  input  logic        s_axis_data_tlast,
  output logic [31:0] m_axis_data_tdata,
  output logic [7:0]  m_axis_data_tuser,
  output logic        m_axis_data_tvalid,
  input  logic        m_axis_data_tready,
  output logic        m_axis_data_tlast,
  output logic [7:0]  m_axis_status_tdata,
  output logic        m_axis_status_tvalid,
  input  logic        m_axis_status_tready,
  output logic        event_frame_started,
  output logic        event_tlast_unexpected,
  output logic        event_tlast_missing,
  output logic        event_status_channel_halt,
  output logic        event_data_in_channel_halt,
  output logic        event_data_out_channel_halt
);
  localparam logic [7:0] MODEL_BLOCK_EXPONENT = 8'd3;

  logic [31:0] frame_memory [0:4095];
  logic [12:0] configured_size;
  logic [12:0] input_index;
  logic [12:0] output_index;
  logic        configuration_loaded;
  logic        output_active;

  assign s_axis_config_tready = !configuration_loaded && !output_active;
  assign s_axis_data_tready = configuration_loaded && !output_active;
  assign m_axis_data_tvalid = output_active;
  assign m_axis_data_tdata = frame_memory[output_index];
  assign m_axis_data_tuser = MODEL_BLOCK_EXPONENT;
  assign m_axis_data_tlast = output_active && output_index == configured_size - 1'b1;
  assign m_axis_status_tdata = MODEL_BLOCK_EXPONENT;

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      configured_size              <= 13'd0;
      input_index                  <= 13'd0;
      output_index                 <= 13'd0;
      configuration_loaded         <= 1'b0;
      output_active                <= 1'b0;
      m_axis_status_tvalid         <= 1'b0;
      event_frame_started          <= 1'b0;
      event_tlast_unexpected       <= 1'b0;
      event_tlast_missing          <= 1'b0;
      event_status_channel_halt    <= 1'b0;
      event_data_in_channel_halt   <= 1'b0;
      event_data_out_channel_halt  <= 1'b0;
    end else begin
      event_frame_started         <= 1'b0;
      event_tlast_unexpected      <= 1'b0;
      event_tlast_missing         <= 1'b0;
      event_status_channel_halt   <= m_axis_status_tvalid && !m_axis_status_tready;
      event_data_in_channel_halt  <= s_axis_data_tvalid && !s_axis_data_tready;
      event_data_out_channel_halt <= m_axis_data_tvalid && !m_axis_data_tready;

      if (m_axis_status_tvalid && m_axis_status_tready)
        m_axis_status_tvalid <= 1'b0;

      if (s_axis_config_tvalid && s_axis_config_tready) begin
        configured_size      <= 13'd1 << s_axis_config_tdata[4:0];
        input_index          <= 13'd0;
        configuration_loaded <= 1'b1;
      end

      if (s_axis_data_tvalid && s_axis_data_tready) begin
        frame_memory[input_index] <= s_axis_data_tdata;
        if (input_index == 0)
          event_frame_started <= 1'b1;
        if (s_axis_data_tlast && input_index != configured_size - 1'b1)
          event_tlast_unexpected <= 1'b1;
        if (!s_axis_data_tlast && input_index == configured_size - 1'b1)
          event_tlast_missing <= 1'b1;

        if (input_index == configured_size - 1'b1) begin
          input_index          <= 13'd0;
          output_index         <= 13'd0;
          configuration_loaded <= 1'b0;
          output_active        <= 1'b1;
          m_axis_status_tvalid <= 1'b1;
        end else begin
          input_index <= input_index + 1'b1;
        end
      end

      if (m_axis_data_tvalid && m_axis_data_tready) begin
        if (m_axis_data_tlast) begin
          output_index  <= 13'd0;
          output_active <= 1'b0;
        end else begin
          output_index <= output_index + 1'b1;
        end
      end
    end
  end
endmodule
`endif
`endif
