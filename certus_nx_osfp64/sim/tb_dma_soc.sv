`timescale 1ns/1ps
// AXI master BFM -> DMA target -> SoC -> synchronous RAM or polled OSFP pins.
// Execute simultaneous reads and writes while the real CPU services the bank.
module tb_dma_soc;
    bit test_passed = 0;
    reg clk=0,rst=1;
    always #250 clk=~clk;
    wire [2:0] awid=3,arid=5,awsize=2,arsize=2;
    wire [1:0] awburst=1,arburst=1;
    reg [63:0] awaddr=0,araddr=0;
    reg [7:0] awlen=0,arlen=0;
    reg awvalid=0,arvalid=0,wvalid=0,wlast=0;
    reg rready=0,bready=0;
    wire awready,arready,wready,bvalid,rvalid,rlast;
    reg [31:0] wdata=0;
    wire [3:0] wstrb=4'hf;
    wire [1:0] bresp,rresp;
    wire [2:0] bid,rid;
    wire [31:0] rdata,host_wdata,host_rdata;
    wire [3:0] host_wstrb;
    wire [20:0] host_addr;
    wire host_valid,host_ready,host_write;
    tri1 [1:0] scl,sda;
    wire trap;
    osfp_dma_target dma(.*);
    osfp_soc #(.PORTS(2),.CLK_HZ(2000000),.I2C_HZ(100000)) soc(
        .clk(clk),.rst(rst),.uart_rx(1'b1),.uart_tx(),.cpu_trap(trap),
        .scl(scl),.sda(sda),.host_valid(host_valid),.host_write(host_write),
        .host_addr(host_addr),.host_wdata(host_wdata),.host_wstrb(host_wstrb),
        .host_ready(host_ready),.host_rdata(host_rdata));
    for(genvar p=0;p<2;p=p+1) begin: g_target
        cmis_target #(.PORT_ID(p)) target(.scl(scl[p]),.sda(sda[p]),.present(1'b1));
    end
    always @(posedge clk) if (!rst && trap) $fatal(1,"PicoRV32 trapped");
    initial begin repeat(1000000) @(posedge clk); $fatal(1,"DMA/SoC timeout"); end

    // kind=0: single register; kind=1: indexed CMIS bytes; kind=2: mailbox pattern.
    task automatic read_burst(input [20:0] base,input integer words,
                              input integer kind,output reg [31:0] last);
        reg [31:0] expected;
        @(negedge clk); araddr=base; arlen=words-1; arvalid=1;
        @(posedge clk); while(!arready) @(posedge clk);
        @(negedge clk); arvalid=0;
        for(integer n=0;n<words;n=n+1) begin
            if(n%3==0) repeat(2) @(negedge clk);
            rready=1;
            @(posedge clk); while(!rvalid) @(posedge clk);
            last=rdata;
            if(rid!==arid || rresp!==0 || rlast!==(n==words-1))
                $fatal(1,"AXI read response word %0d",n);
            if(kind==1)
                for(integer k=0;k<4;k=k+1)
                    expected[k*8+:8] = (32+n*4+k)^3;
            if(kind==2) expected=32'h56780000+n;
            if(kind!=0 && last!==expected)
                $fatal(1,"AXI read addr %h word %0d got %h expected %h",base,n,last,expected);
            @(negedge clk); rready=0;
        end
    endtask
    task automatic write_burst(input [20:0] base,input integer words,
                               input bit use_fields=0,input [159:0] fields=0);
        @(negedge clk); awaddr=base; awlen=words-1; awvalid=1;
        @(posedge clk); while(!awready) @(posedge clk);
        @(negedge clk); awvalid=0;
        for(integer n=0;n<words;n=n+1) begin
            wdata=use_fields ? fields[32*n+:32] : 32'h56780000+n; wvalid=1; wlast=(n==words-1);
            @(posedge clk); while(!wready) @(posedge clk);
            @(negedge clk);
        end
        wvalid=0; wlast=0; bready=1;
        @(posedge clk); while(!bvalid) @(posedge clk);
        if(bresp!==0 || bid!==awid) $fatal(1,"AXI write response");
        @(negedge clk); bready=0;
    endtask
    // Same descriptor alignment and write ordering as host/dma_demo.py.
    // The first write keeps req==ack until op, offset and length are visible.
    task automatic command(input [31:0] req,op,offset,length);
        reg [31:0] result, previous;
        previous=req-1'b1;
        write_burst('hc020,5,1,{length,offset,op,previous,previous});
        write_burst('hc020,1,1,req);
        do begin
            repeat(64) @(posedge clk);
            read_burst('hc020,2,0,result);
        end while(result!==req);
        read_burst('hc020,6,0,result);
        if(result!==0) $fatal(1,"host command %h returned %h",op,result);
    endtask
    reg [31:0] v;
    initial begin
        repeat(6) @(negedge clk); rst=0;
        do begin repeat(50) @(posedge clk); read_burst('h09104,1,0,v); end
        while(v!==32'h80008000);
        read_burst('h9004,1,0,v);
        if ((^v === 1'bx) || v == 0) $fatal(1,"compact generation address");
        fork
            read_burst('h0a0a0,16,1,v);
            write_burst('h0ff00,16);
        join
        read_burst('h103f00,16,2,v);
        $display("PASS AXI concurrent mailbox write + polling-cache burst, backpressure, mailbox readback");

        write_burst('h4100,3);
        command(1,1,'h50,12);
        command(2,0,'h50,12);
        read_burst('h4100,3,2,v);
        if(g_target[1].target.write_bytes!=12) $fatal(1,"physical DMA write length");
        command(3,3,'h50,12);
        do begin repeat(64) @(posedge clk); read_burst('h9100,2,0,v); end
        while(v!==32'h80000c50);
        read_burst('ha080,3,2,v);
        command(4,4,0,0);
        $display("PASS Host DMA commands drive PicoRV32 writes, reads and polling through OSFP 1 pins");
        test_passed = 1;
        $finish;
    end
endmodule
