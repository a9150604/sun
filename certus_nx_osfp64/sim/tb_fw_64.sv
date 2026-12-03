`timescale 1ns/1ps
// Observe the real firmware's native MMIO transactions and all 64 I2C buses.
// A four-byte polling range keeps a complete 64-port boot regression practical.
module tb_fw_64;
    bit test_passed = 0;
    reg clk=0, rst=1;
    always #125 clk=~clk;
    tri1 [63:0] scl,sda;
    reg host_valid=0;
    reg [20:0] host_addr=0;
    wire host_ready,trap;
    wire [31:0] host_rdata;
    osfp_soc #(.CLK_HZ(4000000), .I2C_HZ(100000), .CACHE_BYTES(4)) dut (
        .clk(clk),.rst(rst),.uart_rx(1'b1),.uart_tx(),.cpu_trap(trap),
        .scl(scl),.sda(sda),.host_valid(host_valid),.host_write(1'b0),
        .host_addr(host_addr),.host_wdata(32'd0),.host_wstrb(4'd0),
        .host_ready(host_ready),.host_rdata(host_rdata));
    integer launched [0:63];
    wire [31:0] stops [0:63];
    reg [63:0] published=0;
    for (genvar p=0;p<64;p=p+1) begin : ports
        cmis_target #(.PORT_ID(p)) target(.scl(scl[p]),.sda(sda[p]),.present(1'b1));
        assign stops[p]=target.stops;
    end
    wire cpu_store = dut.cv && dut.cr && dut.cs==4'hf && dut.ca[31:12]==20'h02008;
    wire [5:0] cpu_port = dut.ca[11:6];
    always @(posedge clk) begin
        if (!rst && trap) $fatal(1,"PicoRV32 trap");
        if (!rst && cpu_store) begin
            if (dut.ca[5:0]==6'h14 && dut.cw==1)
                launched[cpu_port] <= launched[cpu_port]+1;
            if (dut.ca[5:0]==6'h04 && dut.cw==32'h80000400)
                published[cpu_port] <= 1;
        end
    end
    task automatic read_word(input [20:0] address, output reg [31:0] result);
        @(negedge clk); host_valid=1; host_addr=address;
        @(posedge clk); while (!host_ready) @(posedge clk);
        result=host_rdata;
        @(negedge clk); host_valid=0;
    endtask
    reg [31:0] value,expected;
    initial begin
        for(integer p=0;p<64;p=p+1) launched[p]=0;
        repeat(8) @(negedge clk); rst=0;
        wait (&published);
        // Stall a ROM instruction fetch. All masters, memories, and the fabric
        // keep clocking; the CPU cannot retire an instruction or issue MMIO.
        @(negedge clk);
        while (!(dut.cv && dut.cpu.mem_instr && dut.ca<32'h4000)) @(negedge clk);
        force dut.cr=1'b0;
        repeat(16000) @(posedge clk);
        for(integer p=0;p<64;p=p+1) begin
            read_word('h12100+4*p,value);
            if(value!==32'h80000400) $fatal(1,"port %0d missing published range",p);
            read_word('h10000+128*p,value);
            for(integer k=0;k<4;k=k+1) expected[k*8+:8]=k^(3*p);
            if(value!==expected) $fatal(1,"port %0d data %h expected %h",p,value,expected);
            if(stops[p]!==launched[p] || launched[p]<1)
                $fatal(1,"port %0d: CPU issued %0d commands but saw %0d STOPs",p,launched[p],stops[p]);
        end
        release dut.cr;
        $display("PASS real PicoRV32 explicitly polls and publishes every one of 64 physical ports; CPU stall drains to idle");
        test_passed = 1;
        $finish;
    end
    initial begin repeat(500000) @(posedge clk); $fatal(1,"firmware 64-port test timeout"); end
endmodule
