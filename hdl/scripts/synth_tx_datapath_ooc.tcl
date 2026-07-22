# SPDX-License-Identifier: MIT
# Board-independent Vivado 2023.2 synthesis check for the minimum TX stream
# controller.  This does not synthesize or imply an AD9361 board interface.

if {$argc != 2} {
  error "usage: synth_tx_datapath_ooc.tcl REPO_ROOT OUTPUT_DIR"
}

set repo_root [file normalize [lindex $argv 0]]
set output_dir [file normalize [lindex $argv 1]]
set safety_file [file join $repo_root hdl/rtl/core/neptune_tx_safety_gate.sv]
set transform_file [file join $repo_root hdl/rtl/core/neptune_tx_transform.sv]
set datapath_file [file join $repo_root hdl/rtl/core/neptune_tx_datapath.sv]
set constraint_file [file join $repo_root hdl/scripts/neptune_tx_datapath_ooc.xdc]
set part_name xc7z020clg400-1

if {![string match "2023.2*" [version -short]]} {
  error "Vivado 2023.2 is required; running [version -short]"
}
foreach source_file [list $safety_file $transform_file $datapath_file $constraint_file] {
  if {![file isfile $source_file]} {
    error "missing TX OOC input: $source_file"
  }
}
if {[file exists $output_dir] && [llength [glob -nocomplain -directory $output_dir *]] != 0} {
  error "output directory must be empty: $output_dir"
}

file mkdir $output_dir
read_verilog -sv [list $safety_file $transform_file $datapath_file]
read_xdc -mode out_of_context $constraint_file
synth_design -mode out_of_context -top neptune_tx_datapath \
  -part $part_name -flatten_hierarchy rebuilt
if {[llength [get_clocks -quiet tx_clk]] != 1} {
  error "61.44 MHz TX clock constraint was not applied"
}

set checkpoint [file join $output_dir neptune_tx_datapath_synth.dcp]
set utilization [file join $output_dir neptune_tx_datapath_utilization.rpt]
set timing [file join $output_dir neptune_tx_datapath_timing_summary.rpt]
write_checkpoint -force $checkpoint
report_utilization -hierarchical -file $utilization
report_timing_summary -delay_type max -max_paths 10 -report_unconstrained \
  -file $timing

set failing_paths [get_timing_paths -quiet -max_paths 1 -slack_lesser_than 0]
if {[llength $failing_paths] == 0} {
  puts "NEPTUNE_TX_DATAPATH_OOC TIMING_MET"
} else {
  puts "NEPTUNE_TX_DATAPATH_OOC TIMING_NOT_MET worst_slack_ns=[get_property SLACK [lindex $failing_paths 0]]"
}
puts "NEPTUNE_TX_DATAPATH_OOC VIVADO_PASS vivado=[version -short] part=$part_name clock_hz=61440000 board_contact=unrouted interpolation=zero_order_hold"
