# 在 make synth 创建的独立目录中执行。目标库的时间和电容单位须为 1 ns 和 1 fF。
if {[catch {
    set db [file normalize $env(TARGET_DB)]
    puts "CMXM_DB=$db"
    set_app_var target_library [list $db]
    set_app_var link_library [list * $db]
    file mkdir WORK
    define_design_lib WORK -path ./WORK
    set f [open rtl.f r]
    set rtl [split [string trim [read $f]] "\n"]
    close $f
    if {![analyze -format sverilog $rtl]} { error "RTL analysis failed" }
    elaborate cmxm_top
    current_design cmxm_top
    if {![link]} { error "Design link failed" }
    redirect -file check_design.rpt { check_design }

    # 保留默认线负载和设计层级，不插入门控时钟。
    source cmxm_constraints.tcl
    cmxm_constraints $env(PERIOD_NS)
    compile -map_effort high
    change_names -rules verilog -hierarchy
    set clocks [sizeof_collection [all_clocks]]
    set unmapped [get_cells -hierarchical -quiet -filter {is_unmapped == true} *]
    set boxes [get_cells -hierarchical -quiet -filter {is_black_box == true} *]
    set latches [all_registers -level_sensitive]
    # DC 将两种内建常量也列作黑盒。仅按引用名逐字匹配，星号是名称的一部分。
    set logic_0 0
    set logic_1 0
    set unknown {}
    foreach_in_collection cell $boxes {
        set ref [get_attribute $cell ref_name]
        if {$ref eq "**logic_0**"} {
            incr logic_0
        } elseif {$ref eq "**logic_1**"} {
            incr logic_1
        } else {
            lappend unknown [list blackbox [get_object_name $cell] ref_name $ref]
        }
    }
    set f [open mapping.rpt w]
    puts $f "clocks=$clocks unmapped=[sizeof_collection $unmapped] blackboxes=[llength $unknown] latches=[sizeof_collection $latches]"
    puts $f "excluded_constants logic_0=$logic_0 logic_1=$logic_1"
    foreach entry $unknown { puts $f $entry }
    foreach group {unmapped latches} {
        foreach_in_collection cell [set $group] { puts $f "$group [get_object_name $cell]" }
    }
    close $f
    if {$clocks != 1 || [sizeof_collection $unmapped] || [llength $unknown]} {
        error "Clock or mapping check failed"
    }

    redirect -file area.rpt         { report_area -hierarchy -nosplit }
    redirect -file qor.rpt          { report_qor }
    redirect -file timing_max.rpt   { report_timing -delay_type max -max_paths 10 -nosplit }
    redirect -file timing_min.rpt   { report_timing -delay_type min -max_paths 10 -nosplit }
    redirect -file check_timing.rpt { check_timing }
    redirect -file violations.rpt   { report_constraint -all_violators -nosplit }
    # 未读入活动文件，使用 DC 默认活动模型估算功耗。
    redirect -file power.rpt        { report_power }
    write -hierarchy -format verilog -output cmxm_top.v
    write_sdc cmxm_top.sdc
} reason]} {
    puts stderr "Error: $reason"
    exit 1
}
puts "CMXM_SYNTH_DONE"
exit
