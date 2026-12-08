package require ::quartus::sta
project_open qcm_board
create_timing_netlist
read_sdc
update_timing_netlist
report_timing -setup -npaths 1 -detail full_path -stdout
delete_timing_netlist
project_close
