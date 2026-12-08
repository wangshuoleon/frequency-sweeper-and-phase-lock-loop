# report_timing.tcl —— 在 quartus_sta 里出时序报告
# 用法：quartus_sta -t report_timing.tcl
package require ::quartus::sta

project_open qcm_board
create_timing_netlist
read_sdc
update_timing_netlist

puts "\n================ 1. Clock Fmax Summary ================"
report_clock_fmax_summary -stdout

puts "\n================ 2. Worst setup paths (top 10) ========"
report_timing -setup -npaths 10 -detail summary -stdout

puts "\n================ 3. Worst hold paths (top 5) =========="
report_timing -hold -npaths 5 -detail summary -stdout

puts "\n================ 4. Unconstrained paths ==============="
report_ucp -stdout

delete_timing_netlist
project_close
