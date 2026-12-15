# DC 与 PT 共用。目标库的时间单位为 1 ns，电容单位为 1 fF。
proc cmxm_constraints {period_ns} {
    if {![string is double -strict $period_ns] || !($period_ns > 0 && $period_ns < Inf)} {
        error "PERIOD_NS must be finite and positive"
    }
    set inputs [remove_from_collection [all_inputs] [get_ports {clk rst_n}]]
    set outputs [all_outputs]
    if {[sizeof_collection $inputs] != 710 || [sizeof_collection $outputs] != 317} {
        error "Unexpected cmxm_top I/O widths"
    }

    # 扫频时覆盖同名时钟和数据端口延迟。异步复位不检查恢复/移除时间。
    set delay [expr {0.15 * $period_ns}]
    puts "CMXM_CONSTRAINTS period_ns=$period_ns io_max_ns=$delay io_min_ns=0 slew_ns=0.05 load_ff=5"
    create_clock -name clk -period $period_ns [get_ports clk]
    set_clock_uncertainty -setup 0.05 [get_clocks clk]
    set_clock_uncertainty -hold 0 [get_clocks clk]
    set_false_path -from [get_ports rst_n]
    set_input_transition 0.05 $inputs
    set_load 5 $outputs
    set_input_delay  -clock clk -max $delay $inputs
    set_input_delay  -clock clk -min 0 $inputs
    set_output_delay -clock clk -max $delay $outputs
    set_output_delay -clock clk -min 0 $outputs
}
