# 每个场景独立启动 PrimeTime PX，使用同一网表和约束。
if {[catch {
    set db [file normalize $env(TARGET_DB)]
    set netlist [file normalize $env(NETLIST)]
    set period [expr {$env(PERIOD_PS) / 1000.0}]
    puts "CMXM_DB=$db"
    puts "CMXM_NETLIST=$netlist"
    set_app_var power_enable_analysis true
    set_app_var power_analysis_mode averaged
    set_app_var link_path [list * $db]
    read_verilog $netlist
    link_design cmxm_top
    source ../cmxm_constraints.tcl
    cmxm_constraints $period
    update_timing
    set clk [get_clocks clk]
    if {[sizeof_collection [all_clocks]] != 1 || [sizeof_collection $clk] != 1 ||
        abs([get_attribute $clk period] - $period) > 1e-6 * $period} {
        error "Clock mismatch at $period ns"
    }

    redirect -file units.rpt { report_units }
    redirect -file clock.rpt { report_clock }
    if {![read_vcd -strip_path cmxm_power_tb/dut activity.vcd]} { error "VCD annotation failed" }
    redirect -file annotation.rpt { report_switching_activity }
    if {![update_power]} { error "Power update failed" }
    redirect -file power.rpt { report_power -verbose -significant_digits 6 }
    redirect -file power_hier.rpt { report_power -hierarchy -levels 3 -significant_digits 6 }
} reason]} {
    puts stderr "Error: $reason"
    exit 1
}
puts "CMXM_POWER_DONE"
exit
