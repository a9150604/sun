`timescale 1ns/1ps
// AXI4 manager BFM plus a stalled local RAM. Only the open RTL adapter is DUT.
module tb_osfp_dma_target;
    bit test_passed = 0;
    reg clk=0,rst=1;
    always #5 clk=!clk;
    reg [2:0] awid=5, arid=3, awsize=2, arsize=2;
    reg [63:0] awaddr=0, araddr=0;
    reg [7:0] awlen=0, arlen=0;
    reg [1:0] awburst=1, arburst=1;
    reg awvalid=0,arvalid=0,wvalid=0,wlast=0,bready=0,rready=0;
    reg [3:0] wstrb=0;
    reg [31:0] wdata=0;
    wire [31:0] rdata,host_rdata,host_wdata;
    wire [3:0] host_wstrb;
    wire [20:0] host_addr;
    wire host_valid,host_write,host_ready,arready,awready,wready,bvalid,rvalid,rlast;
    wire [2:0] bid,rid;
    wire [1:0] bresp,rresp;
    osfp_dma_target dut(.*);

    reg [31:0] mem[0:1023], expected[0:1023];
    integer cycles=0, reads=0, writes=0;
    reg stall=0, force_stall=0;
    assign host_ready=!force_stall && (!stall || cycles%5>=2);
    assign host_rdata=mem[host_addr[11:2]];
    reg wait_host=0,wait_b=0,wait_r=0;
    reg [57:0] previous_host;
    reg [4:0] previous_b;
    reg [37:0] previous_r;
    always @(posedge clk) begin
        cycles<=cycles+1;
        if (rst) begin wait_host<=0; wait_b<=0; wait_r<=0; end
        else begin
            if (wait_host && (!host_valid || previous_host!=={host_write,host_addr,host_wstrb,host_wdata}))
                $fatal(1,"local request changed during stall");
            if (wait_b && (!bvalid || previous_b!=={bid,bresp})) $fatal(1,"stalled B changed");
            if (wait_r && (!rvalid || previous_r!=={rid,rresp,rlast,rdata})) $fatal(1,"stalled R changed");
            previous_host<={host_write,host_addr,host_wstrb,host_wdata};
            previous_b<={bid,bresp};
            previous_r<={rid,rresp,rlast,rdata};
            wait_host<=host_valid && !host_ready;
            wait_b<=bvalid && !bready;
            wait_r<=rvalid && !rready;
            if (host_valid && host_ready) begin
                if(host_write) begin
                    for(integer i=0;i<4;i=i+1)
                        if(host_wstrb[i]) mem[host_addr[11:2]][8*i+:8]<=host_wdata[8*i+:8];
                    writes<=writes+1;
                end else reads<=reads+1;
            end
        end
        if(cycles>9000) $fatal(1,"watchdog");
    end

    task automatic write_addr(input [63:0] a,input [7:0] len,input [2:0] size=2);
        @(negedge clk); awaddr=a; awlen=len; awsize=size; awvalid=1;
        do @(posedge clk); while(!awready);
        @(negedge clk); awvalid=0;
    endtask
    task automatic send_word(input [31:0] data,input [3:0] strobe,input last);
        wdata=data; wstrb=strobe; wlast=last; wvalid=1;
        do @(posedge clk); while(!wready);
        @(negedge clk); wvalid=0;
    endtask
    task automatic check_b(input [1:0] response);
        repeat(5) @(negedge clk);
        bready=1; do @(posedge clk); while(!bvalid);
        if({bid,bresp}!=={awid,response}) $fatal(1,"B id/resp %x %x",bid,bresp);
        @(negedge clk); bready=0;
    endtask
    task automatic read_burst(input [63:0] a,input integer count,input [1:0] response,
                              input slow,input check_rate=0);
        integer last_at;
        @(negedge clk); araddr=a; arlen=count-1; arvalid=1;
        do @(posedge clk); while(!arready);
        @(negedge clk); arvalid=0;
        for(integer i=0;i<count;i=i+1) begin
            if(slow && i%5<2) begin rready=0; repeat(4) @(negedge clk); end
            rready=1;
            do @(posedge clk); while(!rvalid);
            if({rid,rresp,rlast}!=={arid,response,(i==count-1)}) $fatal(1,"R ctrl beat %0d",i);
            if(rdata!==(response==0 ? expected[(a[11:2]+i)%1024] : 32'b0))
                $fatal(1,"R data beat %0d exp=%x got=%x",i,expected[(a[11:2]+i)%1024],rdata);
            if(check_rate && i>0 && last_at+1!=cycles) $fatal(1,"read throughput bubble");
            last_at=cycles;
            @(negedge clk);
        end
        rready=0;
    endtask

    integer before_wr,before_rd;
    initial begin
        for(integer i=0;i<1024;i=i+1) begin
            mem[i]=32'h76332111^i;
            expected[i]=mem[i];
        end
        repeat(4) @(negedge clk); rst=0; stall=1;
        // Concurrent directions, W before AW, different arrival times,
        // alternating byte enables. Read a disjoint range in the RAM.
        fork
            begin
                @(negedge clk);
                for(integer i=0;i<64;i=i+1) begin
                    send_word(32'hbead0000+i,i[0]?4'b0111:4'b1100,i==63);
                    for(integer j=0;j<4;j=j+1)
                        if(i[0] ? j<3 : j>=2) expected[i][8*j+:8]=(32'hbead0000+i)>>(8*j);
                end
            end
            begin repeat(8) @(negedge clk); write_addr('h4000,63); check_b(0); end
            begin read_burst('h10400,96,0,1); end
        join
        stall=0;
        read_burst('h4000,256,0,0,1);
        if (writes!=64 || reads!=352) $fatal(1,"lost or duplicate local beat");

        before_wr=writes; before_rd=reads;
        read_burst(64'h100004000,4,3,1); // high bits must never alias a port
        read_burst('h40fc,3,0,0);         // legal unaligned-to-burst start
        read_burst('h4ffc,2,2,0);         // 4 KiB crossing
        read_burst('h4001,1,2,0);         // misaligned address
        read_burst('h121fc,2,3,0);        // end of compact metadata
        arburst=0; read_burst('h4000,1,2,0); arburst=1;
        arsize=1; read_burst('h4000,1,2,0); arsize=2;
        // Native and compact aliases of the CPU-owned control/cache aperture.
        // Check that every denied write is consumed locally without a bus beat.
        write_addr('h8000,0); send_word(-1,15,1); check_b(3);
        write_addr('h8014,0); send_word(1,15,1); check_b(3);
        write_addr('h8004,0); send_word('h80000800,15,1); check_b(3);
        write_addr('h0000,0); send_word(-1,15,1); check_b(3);
        write_addr('ha000,0); send_word(-1,15,1); check_b(3);
        write_addr('h10000,0); send_word(-1,15,1); check_b(3);
        write_addr('h9000,0); send_word(-1,15,1); check_b(3);
        write_addr('h9100,0); send_word(-1,15,1); check_b(3);
        write_addr('h12100,0); send_word(-1,15,1); check_b(3);
        write_addr('h4000,2,1);
        send_word(0,15,0); send_word(0,15,0); send_word(0,15,1); check_b(2);
        if(writes!=before_wr || reads!=before_rd+3) $fatal(1,"illegal transaction reached RAM");
        // Malformed early WLAST: drain AWLEN, report error, accept next burst.
        write_addr('h4300,2);
        send_word(0,15,1); send_word(0,15,0); send_word(0,15,1); check_b(2);
        write_addr('h4304,0); send_word(-1,15,0); check_b(2);
        // Reset with a native request stalled and a pending AR, then reuse target.
        force_stall=1;
        write_addr('h4200,0); send_word(32'haaaaaaaa,15,1);
        repeat(3) @(negedge clk); rst=1; repeat(3) @(negedge clk);
        rst=0; force_stall=0;
        read_burst('h4200,1,0,0);
        $display("PASS DMA AXI target: overlap, stalls, 256 beats, 1 word/clock, address guards, reset");
        test_passed = 1;
        $finish;
    end
endmodule
