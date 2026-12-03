`timescale 1ns/1ps
// Shared EBR integration: transfer timing, lane isolation, bank changes,
// concurrent engine writes, foreground byte enables and partial final words.
module tb_buffers;
    bit test_passed = 0;
    logic clk=0, rst=1, host_valid=0, host_write=0, host_cache=0;
    logic [2:0] host_port=0, slot=0;
    logic [7:0] host_byte=0, rx_offset=0, rx_byte=0, tx_index=0;
    logic [3:0] host_wstrb=0;
    logic [31:0] host_wdata=0;
    logic host_bank=0, host_locked=0;
    logic [8:0] host_len=9;
    logic rx_we=0, rx_cache=0, rx_bank=0;
    wire host_ready;
    wire [31:0] host_rdata;
    wire [63:0] tx_prefetch;
    always #5 clk=~clk;
    osfp_buffers #(.CACHE_BYTES(13), .FG_BYTES(11)) dut (.*);

    task automatic read_check(input [7:0] offset, input [31:0] expected, input bit hit);
        host_byte=offset;
        #1;
        if (host_ready !== hit) $fatal(1,"offset %0d hit %b expected %b",offset,host_ready,hit);
        if (!hit) @(negedge clk);
        if (host_ready !== 1 || host_rdata !== expected)
            $fatal(1,"offset %0d got %h expected %h",offset,host_rdata,expected);
        @(negedge clk);
    endtask

    initial begin
        repeat(2) @(negedge clk);
        rst=0;
        // CPU writes port 7 staging while I2C updates the cache on port 3.
        host_port=7; host_write=1; host_valid=1; host_wstrb=4'hf; host_wdata=32'h44332211;
        slot=3; rx_we=1; rx_cache=1;
        for (integer i=0;i<9;i=i+1) begin
            rx_offset=i; rx_byte=8'h10+i;
            @(negedge clk);
            host_valid=0;
        end
        rx_we=0;
        host_cache=1; host_write=0; host_port=3; host_valid=1;
        read_check(0,32'h13121110,0);
        read_check(4,32'h17161514,1);
        read_check(8,32'h00000018,1);
        // Refetch a previous word; change published bank holding same address.
        read_check(0,32'h13121110,0);
        host_valid=0;
        rx_we=1; rx_bank=1;
        for (integer j=0;j<4;j=j+1) begin
            rx_offset=j; rx_byte=8'h80+j;
            @(negedge clk);
        end
        rx_we=0; host_valid=1;
        host_bank=1; read_check(0,32'h83828180,0);
        host_bank=0; read_check(0,32'h13121110,0);
        // Enable selected byte writes holding others; engine fetch from port 7.
        host_cache=0; host_port=7;
        read_check(0,32'h44332211,0);
        host_write=1; host_byte=0; host_wdata=32'hffafbbcc; host_wstrb=4'b0101;
        @(negedge clk);
        host_write=0; slot=7; tx_index=2;
        read_check(0,32'h44af22cc,0);
        @(negedge clk);
        if (tx_prefetch[63:56] !== 8'haf) $fatal(1,"engine TX prefetch");
        // Engine reads port 7 while host locked; host may not overwrite payload.
        host_locked=1; host_write=1; host_wstrb=4'hf; host_wdata=0;
        @(negedge clk);
        host_write=0; read_check(0,0,1);
        host_locked=0; read_check(0,32'h44af22cc,0);
        // RX writes port 2's last three bytes; padding never leaks into host data.
        host_valid=0; rx_cache=0; slot=2; rx_we=1;
        for (integer k=8;k<11;k=k+1) begin
            rx_offset=k; rx_byte=k;
            @(negedge clk);
        end
        rx_we=0; host_valid=1; host_port=2;
        read_check(8,32'h000a0908,0);
        $display("PASS grouped synchronous EBR access");
        test_passed = 1;
        $finish;
    end
endmodule
