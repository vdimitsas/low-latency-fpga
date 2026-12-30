# =============================================================================
# fix_tracker STA
#
#   vivado -mode batch -source run.tcl
#
# Synthesises fix_tracker_sta_harness, which flops every port of fix_tracker so
# both ends of the block become real register to register paths. The flops
# belong to the measurement, not the design.
# =============================================================================

set part      xc7k160tffg676-3
set period_ns 3.077
set top       fix_tracker_sta_harness

file mkdir reports

read_verilog -sv ../rtl/prio_enc_leaf.sv
read_verilog -sv ../rtl/prio_enc_merge.sv
read_verilog -sv ../rtl/priority_encoder.sv
read_verilog -sv ../rtl/fix_tracker.sv
read_verilog -sv fix_tracker_sta_harness.sv

synth_design -top $top -part $part

create_clock -name clk -period $period_ns [get_ports clk]
set_false_path -from [get_ports rst_n]

report_timing_summary -file reports/timing_summary.rpt
report_timing -delay_type max -max_paths 10 -nworst 10 -sort_by group \
              -input_pins -file reports/timing_worst.rpt
report_utilization -file reports/utilization.rpt

set wns [get_property SLACK [get_timing_paths -delay_type max]]
puts "=========================================="
puts "WNS = $wns ns   (target [expr {1000.0/$period_ns}] MHz)"
puts "=========================================="
