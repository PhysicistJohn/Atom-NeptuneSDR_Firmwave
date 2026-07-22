# SPDX-License-Identifier: MIT
# Board-independent Vivado 2023.2 synthesis check for capture control only.
# This does not synthesize or imply an AXI HP/DDR bridge.

if {$argc != 2} {
  error "usage: synth_trigger_capture_ooc.tcl REPO_ROOT OUTPUT_DIR"
}

set repo_root [file normalize [lindex $argv 0]]
set output_dir [file normalize [lindex $argv 1]]
set source_file [file join $repo_root hdl/rtl/core/neptune_trigger_capture_engine.sv]
set constraint_file [file join $repo_root hdl/scripts/neptune_trigger_capture_ooc.xdc]
set part_name xc7z020clg400-1

if {![string match "2023.2*" [version -short]]} {
  error "Vivado 2023.2 is required; running [version -short]"
}
if {![file isfile $source_file]} {
  error "missing triggered-capture RTL: $source_file"
}
if {![file isfile $constraint_file]} {
  error "missing triggered-capture OOC constraint: $constraint_file"
}
if {[file exists $output_dir] && [llength [glob -nocomplain -directory $output_dir *]] != 0} {
  error "output directory must be empty: $output_dir"
}

file mkdir $output_dir
read_verilog -sv $source_file
read_xdc -mode out_of_context $constraint_file
synth_design -mode out_of_context -top neptune_trigger_capture_engine \
  -part $part_name -flatten_hierarchy rebuilt
if {[llength [get_clocks -quiet capture_clk]] != 1} {
  error "61.44 MHz triggered-capture clock constraint was not applied"
}

set checkpoint [file join $output_dir neptune_trigger_capture_engine_synth.dcp]
set utilization [file join $output_dir neptune_trigger_capture_engine_utilization.rpt]
set timing [file join $output_dir neptune_trigger_capture_engine_timing_summary.rpt]
write_checkpoint -force $checkpoint
report_utilization -hierarchical -file $utilization
report_timing_summary -delay_type max -max_paths 10 -report_unconstrained \
  -file $timing

set failing_paths [get_timing_paths -quiet -max_paths 1 -slack_lesser_than 0]
if {[llength $failing_paths] == 0} {
  puts "NEPTUNE_TRIGGER_CAPTURE_OOC TIMING_MET"
} else {
  puts "NEPTUNE_TRIGGER_CAPTURE_OOC TIMING_NOT_MET worst_slack_ns=[get_property SLACK [lindex $failing_paths 0]]"
}
puts "NEPTUNE_TRIGGER_CAPTURE_OOC VIVADO_PASS vivado=[version -short] part=$part_name ring_samples=1048576 clock_hz=61440000 bridge=absent"
