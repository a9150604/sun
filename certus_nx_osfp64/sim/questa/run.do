# From a fresh Questa transcript: source sim/questa/run.do
#     osfp_load soc-uart           ;# open at time zero with signal groups
#     osfp_check                   ;# run and verify the loaded case
#     osfp_run gui bank64          ;# compile, load and check
# Batch: vsim -c -do "onerror {quit -force -code 1}; source {sim/questa/run.do}; osfp_run batch all"

namespace eval ::osfp_sim {
    # 'source' supplies a filename even if the caller is outside the project.
    # 'do' in some Questa versions does not, so also allow the project root.
    variable root {}
    variable candidate
    foreach candidate [list [file join [file dirname [info script]] .. ..] [pwd]] {
        if {[file isfile [file join $candidate sim questa run.do]] &&
            [file isfile [file join $candidate rtl osfp_soc.sv]]} {
            set root [file normalize $candidate]
            break
        }
    }
    if {$root eq {}} {error "Cannot locate the project. Use source with the full path to sim/questa/run.do."}
    variable build [file join $root sim build questa session-[pid]]
    variable ini [file join $build modelsim.ini]
    variable loaded
    if {![info exists loaded]} {set loaded {}}

    # Each row specifies the simulation top, the maximum simulated time in ms,
    # and any top-level parameter overrides. The Tcl budget also covers a clock
    # that stops toggling before an HDL cycle-count watchdog expires.
    variable cases {
        buffers      {tb_buffers         1}
        i2c-wire     {tb_osfp_i2c        6}
        i2c-group    {tb_i2c_groups      6}
        bank64       {tb_osfp_bank       8 -gN=64}
        bank3        {tb_osfp_bank       8 -gN=3}
        bank-small   {tb_osfp_bank       8 -gN=3 -gCACHE_BYTES=13 -gFG_BYTES=5}
        soc-uart     {tb_osfp_soc     3000}
        fw-slots     {tb_fw_slots       12}
        dma-soc      {tb_dma_soc       510}
        host-control {tb_host_control    1}
        fw64         {tb_fw_64         130}
        dma-target   {tb_osfp_dma_target 1}
    }
    variable groups {
        i2c {buffers i2c-wire i2c-group bank64 bank3 bank-small}
        soc {soc-uart fw-slots dma-soc host-control fw64}
        dma {dma-target}
    }
}

proc osfp_cases {} {
    puts "Groups: all, i2c, soc, dma"
    dict for {group names} $::osfp_sim::groups {
        puts [format "  %-4s %s" $group [join $names {, }]]
    }
    return [dict keys $::osfp_sim::cases]
}

proc ::osfp_sim::select {name} {
    variable cases
    variable groups
    if {$name eq "all"} {return [dict keys $cases]}
    if {[dict exists $groups $name]} {return [dict get $groups $name]}
    if {[dict exists $cases $name]} {return [list $name]}
    error "Unknown selection '$name'. Use osfp_cases to list supported cases."
}

proc ::osfp_sim::unload {} {
    variable loaded
    if {$loaded ne {}} {
        # The user may have already closed the previously selected simulation.
        catch {quit -sim}
        set loaded {}
    }
}

proc ::osfp_sim::compile {} {
    variable root
    variable build
    variable ini
    variable cases
    unload
    set library [file join $build osfp_work]
    file mkdir $build
    if {![file isfile $ini]} {
        cd $build
        set failed [catch {vmap -c} result options]
        cd $root
        if {$failed} {return -options $options $result}
    }
    # The boot ROM uses $readmemh("firmware/firmware.hex") at time zero.
    cd $root
    if {![file isdirectory $library]} {vlib $library}
    vmap -modelsimini $ini osfp_work $library
    set flags [list -modelsimini $ini -work osfp_work -timescale 1ns/1ps]
    vlog {*}$flags third_party/picorv32.v
    set sources {
        rtl/osfp_uart.sv rtl/osfp_i2c.sv rtl/osfp_buffers.sv rtl/osfp_bank.sv
        rtl/osfp_soc.sv rtl/osfp_dma_target.sv sim/cmis_target.sv
    }
    dict for {name definition} $cases {
        set tb sim/[lindex $definition 0].sv
        if {$tb ni $sources} {lappend sources $tb}
    }
    vlog {*}$flags -sv {*}$sources
    puts "OSFP64 simulation artifacts: $build"
}

proc ::osfp_sim::load_case {name waves} {
    variable root
    variable build
    variable ini
    variable cases
    variable loaded
    set definition [dict get $cases $name]
    set top [lindex $definition 0]
    unload
    cd $root
    set access "+acc=r+$top"
    if {$waves} {set access +acc}
    if {$name in [dict get $::osfp_sim::groups soc] && ![file readable firmware/firmware.hex]} {
        error "Missing firmware/firmware.hex in $root"
    }
    vsim -modelsimini $ini -L osfp_work -t 1ps -onfinish stop -voptargs=$access \
        -wlf [file join $build ${name}.wlf] {*}[lrange $definition 2 end] osfp_work.$top
    set loaded $name
    if {$waves} {
        uplevel #0 [list source [file join $root sim questa waves.do]]
        ::osfp_waves $top
    }
}

proc osfp_load {name {waves 1}} {
    if {![dict exists $::osfp_sim::cases $name]} {error "osfp_load requires one case. Use osfp_cases."}
    ::osfp_sim::compile
    ::osfp_sim::load_case $name $waves
}

proc ::osfp_sim::passed {marker} {
    set value [string trim [examine -radix binary $marker]]
    return [regexp -nocase {^(1|1'b1|2#1#?)$} $value]
}

proc osfp_check {} {
    set name $::osfp_sim::loaded
    if {$name eq {}} {error "Use osfp_load to select a case first."}
    lassign [dict get $::osfp_sim::cases $name] top limit_ms
    set marker sim:/$top/test_passed
    # Accept a completed design when the GUI user already ran it manually.
    if {![::osfp_sim::passed $marker]} {
        cd $::osfp_sim::root
        run $limit_ms ms
    }
    if {![::osfp_sim::passed $marker]} {
        error "FAIL $name: stopped without reaching the final passing check (budget $limit_ms ms)."
    }
    puts "PASS Questa $name"
}

proc osfp_run {mode selection {waves {}}} {
    if {$mode ni {gui batch}} {error "Mode must be gui or batch."}
    if {$waves eq {}} {set waves [expr {$mode eq "gui"}]}
    set failed [catch {
        set names [::osfp_sim::select $selection]
        if {$mode eq "batch"} {
            if {$waves} {error "Use GUI mode for waveform windows."}
            # If a breakpoint or fatal stops run, continue the macro to check
            # the pass marker. 'resume' resumes Tcl macro execution.
            onbreak {resume}
        }
        ::osfp_sim::compile
        foreach name $names {
            ::osfp_sim::load_case $name $waves
            osfp_check
        }
        puts "PASS Questa [llength $names] case(s): [join $names {, }]"
    } result options]
    if {$failed} {puts stderr "OSFP64 regression failed: $result"}
    if {$mode eq "batch"} {quit -force -code [expr {$failed ? 1 : 0}]}
    if {$failed} {return -options $options $result}
}

puts "OSFP64 Questa ready. Use osfp_cases, osfp_load CASE, or osfp_run gui CASE."
