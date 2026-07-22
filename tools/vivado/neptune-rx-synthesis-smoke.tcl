# SPDX-License-Identifier: MIT
# Vivado 2023.2 out-of-context synthesis smoke for the board-independent RX
# pipeline. This flow intentionally does not run implementation or write a
# board bitstream.

if {$argc != 2} {
  error "usage: neptune-rx-synthesis-smoke.tcl REPO_ROOT OUTPUT_DIR"
}

set repo_root [file normalize [lindex $argv 0]]
set output_dir [file normalize [lindex $argv 1]]
set top_name neptune_rx_pipeline
set part_name xc7z020clg400-1
set required_vivado_version 2023.2
set constraint_file tools/vivado/neptune-rx-synthesis-smoke.xdc

set running_vivado_version [version -short]
if {![string match "${required_vivado_version}*" $running_vivado_version]} {
  error "Vivado $required_vivado_version is required; running $running_vivado_version"
}

# Keep this list explicit and ordered. The generated board FIR wrapper will
# replace the final synthesis stub in a board project; the stub is sufficient
# to prove the surrounding RTL elaborates and synthesizes against XC7Z020.
set rtl_dependencies [list \
  hdl/rtl/core/neptune_sample_clock.sv \
  hdl/rtl/core/neptune_rx_ingress.sv \
  hdl/rtl/core/neptune_dc_correct.sv \
  hdl/rtl/core/neptune_widely_linear_correct.sv \
  hdl/rtl/core/neptune_dual_correction_pipeline.sv \
  hdl/rtl/vendor/neptune_fractional_fir_stage_stub.sv \
  hdl/rtl/core/neptune_resampler_timebase.sv \
  hdl/rtl/core/neptune_resampler_55m.sv \
  hdl/rtl/core/neptune_s8bf_buffer.sv \
  hdl/rtl/core/neptune_quantize_s8.sv \
  hdl/rtl/core/neptune_pack_samples.sv \
  hdl/rtl/core/neptune_rx_pipeline.sv \
]

file mkdir $output_dir

foreach relative_path [concat $rtl_dependencies [list $constraint_file]] {
  set absolute_path [file join $repo_root $relative_path]
  if {![file isfile $absolute_path]} {
    error "required synthesis input is missing: $absolute_path"
  }
}

set checkpoint [file join $output_dir neptune_rx_pipeline_synth.dcp]
set utilization_report [file join $output_dir neptune_rx_pipeline_utilization.rpt]
set timing_report [file join $output_dir neptune_rx_pipeline_timing_summary.rpt]
set timing_checks [file join $output_dir neptune_rx_pipeline_timing_checks.rpt]

# Remove only the named products so a failed rerun cannot leave a stale PASS
# artifact looking current.
foreach artifact [list $checkpoint $utilization_report $timing_report $timing_checks] {
  file delete -force $artifact
}

foreach relative_path $rtl_dependencies {
  read_verilog -sv [file join $repo_root $relative_path]
}
read_xdc -mode out_of_context [file join $repo_root $constraint_file]

synth_design \
  -mode out_of_context \
  -top $top_name \
  -part $part_name \
  -flatten_hierarchy rebuilt

if {[get_property PART [current_design]] ne $part_name} {
  error "synthesized design part does not match $part_name"
}
if {[llength [get_clocks -quiet sample_clk]] != 1} {
  error "61.44 MHz sample_clk constraint was not applied"
}

write_checkpoint -force $checkpoint
report_utilization -hierarchical -file $utilization_report
report_timing_summary \
  -delay_type max \
  -max_paths 10 \
  -report_unconstrained \
  -file $timing_report
check_timing -verbose -file $timing_checks

foreach artifact [list $checkpoint $utilization_report $timing_report $timing_checks] {
  if {![file isfile $artifact] || [file size $artifact] == 0} {
    error "Vivado did not emit required artifact: $artifact"
  }
}

set failing_timing_paths [get_timing_paths -quiet -max_paths 1 -slack_lesser_than 0]
if {[llength $failing_timing_paths] == 0} {
  puts "NEPTUNE_VIVADO_SYNTH_SMOKE TIMING_MET"
} else {
  set worst_slack [get_property SLACK [lindex $failing_timing_paths 0]]
  puts "NEPTUNE_VIVADO_SYNTH_SMOKE TIMING_NOT_MET worst_slack_ns=$worst_slack"
}
puts "NEPTUNE_VIVADO_SYNTH_SMOKE VIVADO_PASS vivado=$running_vivado_version part=$part_name top=$top_name scope=out-of-context-synthesis-only"
