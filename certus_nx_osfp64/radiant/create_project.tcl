# Run with Radiant 2025.2.1 from its Tcl console or radiantc.
# OSFP_BUILD=uart (default) or pcie. An existing .rdf is opened for rebuild.
set root [file dirname [file dirname [file normalize [info script]]]]
set mode uart
if {[info exists ::env(OSFP_BUILD)]} {set mode $::env(OSFP_BUILD)}
if {$mode ni {uart pcie}} {error "OSFP_BUILD must be uart or pcie"}
set top osfp_${mode}_top
set dir [file join $root radiant build $mode]
set rdf [file join $dir osfp64_${mode}.rdf]
set speed 9_High-Performance_1.0V
set ipx [file join $dir osfp_pcie_x1 osfp_pcie_x1.ipx]
set board_pdc {}
if {[info exists ::env(OSFP_BOARD_PDC)]} {
    set board_pdc [file normalize $::env(OSFP_BOARD_PDC)]
    if {![file isfile $board_pdc]} {error "Board PDC does not exist: $board_pdc"}
}
file mkdir $dir
if {$mode eq "pcie" && ![file exists $ipx]} {
    if {![info exists ::env(OSFP_PCIE_IP)]} {
        error "Set OSFP_PCIE_IP to the installed pcie_x1 v3.0.1 directory containing metadata.xml."
    }
    set catalog [file normalize $::env(OSFP_PCIE_IP)]
    set fd [open [file join $catalog metadata.xml] r]
    set meta [read $fd]
    close $fd
    if {![regexp {<lsccip:version>3\.0\.1</lsccip:version>} $meta] ||
        ![regexp {<lsccip:name>pcie_x1</lsccip:name>} $meta]} {
        error "Expected Lattice pcie_x1 version 3.0.1"
    }
    set dest [file dirname $ipx]
    file mkdir $dest
    exec ipgen -o $dest -ip $catalog -name osfp_pcie_x1 -cfg_value USR_DAT_IF_MODE:1 \
        -proj_dir $dir -a LFD2NX -p LFD2NX-65 -t CABGA484 -sp $speed -op IND >@stdout 2>@stderr
    if {![file isfile $ipx]} {error "Generated component was not found at $ipx"}
}
if {$mode eq "pcie" && ![file isfile $rdf]} {
    # This v3.0.1-supported workaround is part of the licensed catalog package.
    set relative_src [file join testbench PCIE_DMA LMMI_app.v]
    set candidates [list [file join [file dirname $ipx] $relative_src]]
    if {[info exists ::env(OSFP_PCIE_IP)]} {
        lappend candidates [file join [file normalize $::env(OSFP_PCIE_IP)] $relative_src]
    }
    set initializer {}
    foreach source $candidates {
        if {[file isfile $source]} {set initializer $source; break}
    }
    if {$initializer eq {}} {
        error "Cannot find v3.0.1 testbench/PCIE_DMA/LMMI_app.v. Set OSFP_PCIE_IP to the v3.0.1 catalog folder."
    }
}
cd $dir
if {[file isfile $rdf]} {
    prj_open $rdf
} else {
    prj_create -name osfp64_${mode} -impl impl_1 -dev LFD2NX-65-9BG484I -performance $speed -synthesis synplify
    foreach src {third_party/picorv32.v rtl/osfp_i2c.sv rtl/osfp_buffers.sv rtl/osfp_bank.sv rtl/osfp_uart.sv rtl/osfp_soc.sv radiant/osfp_reset_sync.sv} {
        prj_add_source [file join $root $src]
    }
    if {$mode eq "pcie"} {
        prj_add_source $ipx
        prj_add_source $initializer
        prj_add_source [file join $root rtl osfp_dma_target.sv]
    }
    prj_add_source [file join $root radiant ${top}.sv]
    prj_add_source [file join $root radiant ${mode}_clocks.sdc]
    if {$board_pdc ne {}} {prj_add_source $board_pdc}
    prj_set_impl_opt -impl impl_1 top $top
    prj_save
}
# Cover both Radiant project-relative and implementation-relative RAM paths.
foreach base [list $dir [file join $dir impl_1]] {
    file mkdir [file join $base firmware]
    file copy -force [file join $root firmware firmware.hex] [file join $base firmware firmware.hex]
}
puts "Opened $rdf, top $top. Use prj_run Synthesis -impl impl_1 for synthesis."
