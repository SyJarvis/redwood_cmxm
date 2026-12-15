# 仅读入一次网表。每个扫描点重新应用与综合相同的时钟和 I/O 假设。
proc cmxm_worst {kind} {
    set path [get_timing_paths -delay_type $kind -max_paths 1]
    if {[sizeof_collection $path] != 1} { error "Missing $kind timing path" }
    set slack [get_attribute $path slack]
    set start [get_object_name [get_attribute $path startpoint]]
    set end [get_object_name [get_attribute $path endpoint]]
    if {![string is double -strict $slack] || !(abs($slack) < Inf) || $start eq "" || $end eq ""} {
        error "Invalid $kind timing path"
    }
    return [list $slack $start $end]
}

if {[catch {
    set db [file normalize $env(TARGET_DB)]
    set netlist [file normalize $env(NETLIST)]
    puts "CMXM_DB=$db"
    puts "CMXM_NETLIST=$netlist"
    set_app_var link_path [list * $db]
    read_verilog $netlist
    link_design cmxm_top
    source cmxm_constraints.tcl
    if {![llength $env(PERIODS_NS)]} { error "Empty PERIODS_NS" }
    set f [open sweep.csv w]
    puts $f "point,period_ns,frequency_mhz,setup_wns_ns,hold_slack_ns,status,setup_start,setup_end,hold_start,hold_end"
    set n 0
    foreach p $env(PERIODS_NS) {
        set dir [format p%02d [incr n]]
        file mkdir $dir
        cmxm_constraints $p
        update_timing
        set clk [get_clocks clk]
        if {[sizeof_collection [all_clocks]] != 1 || [sizeof_collection $clk] != 1 ||
            abs([get_attribute $clk period] - $p) > 1e-6 * $p} {
            error "Clock mismatch at $p ns"
        }
        if {$n == 1} {
            redirect -file units.rpt             { report_units }
            redirect -file check_timing.rpt      { check_timing -verbose }
            redirect -file disabled.rpt          { report_disable_timing }
            redirect -file analysis_coverage.rpt { report_analysis_coverage }
        }
        # PT 多路径报告默认只列负裕量，显式放宽阈值以保留达标路径。
        redirect -file $dir/timing_max.rpt {
            report_timing -delay_type max -max_paths 10 -slack_lesser_than 1000000 \
                -nets -input_pins -transition_time -capacitance -nosplit -significant_digits 6
        }
        redirect -file $dir/timing_min.rpt {
            report_timing -delay_type min -max_paths 10 -slack_lesser_than 1000000 \
                -nets -input_pins -transition_time -capacitance -nosplit -significant_digits 6
        }
        redirect -file $dir/violations.rpt { report_constraint -all_violators -nosplit }
        lassign [cmxm_worst max] setup s_from s_to
        lassign [cmxm_worst min] hold h_from h_to
        set status [expr {$setup < 0 || $hold < 0 ? "VIOLATED" : "MET"}]
        puts $f [join [list $dir $p [expr {1000.0/$p}] $setup $hold $status $s_from $s_to $h_from $h_to] ,]
    }
    close $f
} reason]} {
    puts stderr "Error: $reason"
    exit 1
}
puts "CMXM_STA_DONE"
exit
