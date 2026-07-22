# SPDX-License-Identifier: MIT
# Generate the pinned Xilinx FFT IP and synthesize the Neptune product wrapper
# out of context. This never writes a board bitstream.

if {$argc != 2} {
  error "usage: neptune-fft-ip-smoke.tcl REPO_ROOT OUTPUT_DIR"
}

set repo_root [file normalize [lindex $argv 0]]
set output_dir [file normalize [lindex $argv 1]]
set project_dir [file join $output_dir project]
set part_name xc7z020clg400-1
set top_name neptune_fft_product_engine
set ip_name neptune_xfft_4096
set ip_vlnv xilinx.com:ip:xfft:9.1
set required_vivado_version 2023.2

set running_vivado_version [version -short]
if {![string match "${required_vivado_version}*" $running_vivado_version]} {
  error "Vivado $required_vivado_version is required; running $running_vivado_version"
}
file mkdir $output_dir
# The 4096-point streaming FFT can otherwise spawn enough concurrent synthesis
# helpers to exceed the deliberately small reproducible worker VM. Serial
# synthesis is slower but deterministic and stays within the worker contract.
set_param general.maxThreads 1
create_project neptune_fft_ip_smoke $project_dir -part $part_name -force
set_property target_language Verilog [current_project]
set_property simulator_language Mixed [current_project]
if {[llength [get_ipdefs -all $ip_vlnv]] != 1} {
  error "required IP definition is unavailable or ambiguous: $ip_vlnv"
}
set ip_dir [file join $output_dir ip]
file mkdir $ip_dir
create_ip -vlnv $ip_vlnv -module_name $ip_name -dir $ip_dir

set fft_config [list \
  CONFIG.channels {1} \
  CONFIG.transform_length {4096} \
  CONFIG.target_clock_frequency {100} \
  CONFIG.implementation_options {pipelined_streaming_io} \
  CONFIG.run_time_configurable_transform_length {true} \
  CONFIG.data_format {fixed_point} \
  CONFIG.input_width {16} \
  CONFIG.phase_factor_width {16} \
  CONFIG.scaling_options {block_floating_point} \
  CONFIG.rounding_modes {convergent_rounding} \
  CONFIG.aclken {false} \
  CONFIG.aresetn {true} \
  CONFIG.ovflo {false} \
  CONFIG.xk_index {false} \
  CONFIG.throttle_scheme {nonrealtime} \
  CONFIG.output_ordering {natural_order} \
  CONFIG.cyclic_prefix_insertion {false} \
  CONFIG.memory_options_data {block_ram} \
  CONFIG.memory_options_phase_factors {block_ram} \
  CONFIG.memory_options_reorder {block_ram} \
  CONFIG.memory_options_hybrid {false} \
  CONFIG.complex_mult_type {use_mults_resources} \
  CONFIG.butterfly_type {use_luts}]
set_property -dict $fft_config [get_ips $ip_name]

generate_target all [get_ips $ip_name]
export_ip_user_files -of_objects [get_ips $ip_name] -no_script -sync -force -quiet
create_ip_run [get_ips $ip_name]
set ip_synthesis_run ${ip_name}_synth_1
launch_runs $ip_synthesis_run -jobs 1
wait_on_run $ip_synthesis_run
if {[get_property PROGRESS [get_runs $ip_synthesis_run]] ne "100%"} {
  error "FFT IP synthesis did not complete: [get_property STATUS [get_runs $ip_synthesis_run]]"
}

set rtl_dependencies [list \
  hdl/rtl/core/neptune_fft_product_engine.sv]
set constraint_file tools/vivado/neptune-fft-ip-smoke.xdc
foreach relative_path [concat $rtl_dependencies [list $constraint_file]] {
  set absolute_path [file join $repo_root $relative_path]
  if {![file isfile $absolute_path]} {
    error "required FFT synthesis input is missing: $absolute_path"
  }
}
foreach relative_path $rtl_dependencies {
  read_verilog -sv [file join $repo_root $relative_path]
}

synth_design \
  -mode out_of_context \
  -top $top_name \
  -part $part_name \
  -flatten_hierarchy rebuilt

# The imported xfft OOC checkpoint creates the aclk object during synthesis.
# Apply the HD.CLK_SRC constraint afterwards so Vivado resolves that clock.
read_xdc -mode out_of_context [file join $repo_root $constraint_file]

if {[get_property PART [current_design]] ne $part_name} {
  error "synthesized design part does not match $part_name"
}
if {[llength [get_clocks -quiet aclk]] != 1} {
  error "100 MHz fft_aclk constraint was not applied"
}

set checkpoint [file join $output_dir neptune_fft_product_engine_synth.dcp]
set utilization_report [file join $output_dir neptune_fft_product_engine_utilization.rpt]
set timing_report [file join $output_dir neptune_fft_product_engine_timing_summary.rpt]
set timing_checks [file join $output_dir neptune_fft_product_engine_timing_checks.rpt]
set ip_status_report [file join $output_dir neptune_xfft_4096_ip_status.rpt]
set property_report [file join $output_dir neptune_xfft_4096_properties.txt]

write_checkpoint -force $checkpoint
report_utilization -hierarchical -file $utilization_report
report_timing_summary -delay_type max -max_paths 10 -report_unconstrained -file $timing_report
check_timing -verbose -file $timing_checks
report_ip_status -file $ip_status_report

set properties_handle [open $property_report w]
puts $properties_handle "vivado=$running_vivado_version"
puts $properties_handle "part=$part_name"
puts $properties_handle "ip_vlnv=$ip_vlnv"
foreach {property expected} $fft_config {
  puts $properties_handle "$property=[get_property $property [get_ips $ip_name]]"
}
close $properties_handle

foreach artifact [list $checkpoint $utilization_report $timing_report $timing_checks $ip_status_report $property_report] {
  if {![file isfile $artifact] || [file size $artifact] == 0} {
    error "Vivado did not emit required FFT artifact: $artifact"
  }
}

set failing_timing_paths [get_timing_paths -quiet -max_paths 1 -slack_lesser_than 0]
if {[llength $failing_timing_paths] == 0} {
  puts "NEPTUNE_VIVADO_FFT_IP_SMOKE TIMING_MET"
} else {
  set worst_slack [get_property SLACK [lindex $failing_timing_paths 0]]
  puts "NEPTUNE_VIVADO_FFT_IP_SMOKE TIMING_NOT_MET worst_slack_ns=$worst_slack"
}
puts "NEPTUNE_VIVADO_FFT_IP_SMOKE VIVADO_PASS vivado=$running_vivado_version part=$part_name ip=$ip_vlnv top=$top_name scope=out-of-context-synthesis-only"
