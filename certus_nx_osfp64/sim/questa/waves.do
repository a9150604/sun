# Source after GUI elaboration with +acc, then call osfp_waves tb_osfp_soc.
# For a 64-port bank or SoC, osfp_waves tb_fw_64 7 selects ports 56..63.
# This file only defines commands. The caller controls simulation time.
namespace eval ::osfp_wave {
    proc signals {scope group radix names} {
        set paths {}
        foreach name $names { lappend paths "$scope/$name" }
        add wave -group $group -radix $radix {*}$paths
    }

    proc axi {scope} {
        signals $scope {AXI write address} binary {awvalid awready}
        signals $scope {AXI write address} hexadecimal {awaddr awlen}
        signals $scope {AXI write data} binary {wvalid wready wlast}
        signals $scope {AXI write data} hexadecimal {wstrb wdata}
        signals $scope {AXI write response} binary {bvalid bready bresp}
        signals $scope {AXI read address} binary {arvalid arready}
        signals $scope {AXI read address} hexadecimal {araddr arlen}
        signals $scope {AXI read data} binary {rvalid rready rlast rresp}
        signals $scope {AXI read data} hexadecimal {rdata}
    }

    proc host {scope} {
        signals $scope {Native host} binary {host_valid host_ready host_write}
        signals $scope {Native host} hexadecimal {host_addr host_wstrb host_wdata host_rdata}
    }

    proc bank {scope index} {
        # format keeps the literal brackets of a Verilog generate name out of
        # Tcl command substitution. Examine one port to catch an absent group.
        set core [format {%s/g_group[%d]/group_core} $scope $index]
        if {[catch {examine "$core/submit"}]} {
            error "Cannot inspect $core. Select an elaborated group and load the design with +acc."
        }
        signals $scope {Bank MMIO} binary {valid ready write}
        signals $scope {Bank MMIO} hexadecimal {port_id local_addr wdata rdata}
        set issue "Group $index command"
        signals $core $issue binary {submit outstanding launch retire}
        signals $core $issue hexadecimal {host_port desc_word slot desc result}
        # desc_word belongs to host_port at submit; desc belongs to slot at
        # launch/retire. DESC[3:2] selects UART scratch / shadow / staging.
        set publish "Group $index polling"
        signals $core $publish binary {to_shadow got_rx publish can_publish}
        signals $core $publish hexadecimal {byte_offset rx_byte generation}
        # publish && can_publish advances generation for host_port on this edge.
        signals $core "Group $index I2C pins" binary {scl sda}
    }

    proc target {scope} {
        signals $scope {CMIS target} binary {scl sda active}
        signals $scope {CMIS target} hexadecimal {ptr}
        signals $scope {CMIS target} unsigned {starts restarts stops}
    }
}

proc osfp_waves {top {group 0}} {
    set base "sim:/$top"
    if {![string is integer -strict $group] || $group < 0 || $group > 7} {
        error "The group index must be an integer from 0 through 7."
    }
    set soc ""
    set bank ""
    set target ""
    switch -exact -- $top {
        tb_osfp_dma_target {
            ::osfp_wave::axi $base
            ::osfp_wave::host $base
            ::osfp_wave::signals $base {Testbench stalls} binary {stall force_stall}
        }
        tb_dma_soc {
            set soc "$base/soc"
            ::osfp_wave::axi $base
            set target [format {%s/g_target[1]/target} $base]
        }
        tb_osfp_soc {
            set soc "$base/dut"
            set target "$base/target"
            set console "$soc/console"
            ::osfp_wave::signals $console {UART serial} binary {uart_rx uart_tx}
            ::osfp_wave::signals $console {UART RX bytes} binary {byte_valid pop rx_valid overflow}
            ::osfp_wave::signals $console {UART RX bytes} hexadecimal {received rx_data}
            ::osfp_wave::signals $console {UART TX bytes} binary {push tx_ready}
            ::osfp_wave::signals $console {UART TX bytes} hexadecimal {tx_data}
        }
        tb_fw_64 {
            set soc "$base/dut"
            set target [format {%s/ports[%d]/target} $base [expr {8*$group}]]
            ::osfp_wave::signals $base {64-port progress} binary {cpu_store}
            ::osfp_wave::signals $base {64-port progress} hexadecimal {cpu_port published}
        }
        tb_fw_slots {
            set soc "$base/dut"
            set target "$base/t0"
            ::osfp_wave::signals $base {Slot overlap} binary {present measure overlap}
        }
        tb_host_control {
            set soc "$base/dut"
            ::osfp_wave::signals $base {Host permissions} unsigned {accepted_payloads}
        }
        tb_osfp_bank {
            set bank "$base/dut"
            set target [format {%s/modules[%d]/device} $base [expr {8*$group}]]
            ::osfp_wave::signals $base {Bank test} binary {all_concurrent hold_scl0}
        }
        tb_osfp_i2c - tb_i2c_groups {
            ::osfp_wave::signals $base {I2C commands} binary {start busy done}
            ::osfp_wave::signals $base {I2C commands} hexadecimal {op reg_addr length error}
            ::osfp_wave::signals $base {I2C bytes} binary {rx_valid}
            ::osfp_wave::signals $base {I2C bytes} hexadecimal {tx_index tx_data rx_index rx_data}
            if {$top eq "tb_osfp_i2c"} {
                set target "$base/target"
                ::osfp_wave::signals $base {Fault injection} binary {stretch contend present}
            } else {
                set target [format {%s/port[0]/target} $base]
                ::osfp_wave::signals $base {Eight I2C lanes} binary {scl sda hold_clock completed}
            }
        }
        tb_buffers {
            ::osfp_wave::signals $base {Host buffer access} binary {host_valid host_ready host_write host_cache host_bank host_locked}
            ::osfp_wave::signals $base {Host buffer access} hexadecimal {host_port host_byte host_wstrb host_wdata host_rdata}
            ::osfp_wave::signals $base {Engine buffer access} binary {rx_we rx_cache rx_bank}
            ::osfp_wave::signals $base {Engine buffer access} hexadecimal {slot rx_offset rx_byte tx_index tx_prefetch}
        }
        default {
            error "No OSFP wave configuration for $top."
        }
    }
    if {$soc ne ""} {
        set bank "$soc/channels"
        ::osfp_wave::host $soc
        ::osfp_wave::signals $soc {CPU access} binary {cpu_trap cv cr cpu_bank cpu_mail cpu_write grant_bank_host}
        ::osfp_wave::signals $soc {CPU access} hexadecimal {ca cw cs}
    }
    if {$bank ne ""} { ::osfp_wave::bank $bank $group }
    if {$target ne ""} { ::osfp_wave::target $target }
    set reset [expr {$top in {tb_osfp_i2c tb_i2c_groups} ? "rst_n" : "rst"}]
    ::osfp_wave::signals $base {Clock and reset} binary [list clk $reset]
}
