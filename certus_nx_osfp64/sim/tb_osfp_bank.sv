`timescale 1ns/1ps
module tb_osfp_bank #(parameter integer N=3, CACHE_BYTES=128, FG_BYTES=128);
    // The runner also builds N=64 for the full concurrent-port aperture test.
    localparam integer CTRL = 'h8000, CFG=0, META=4, SEQ=8, POLL_STAT=12,
                       DESC=16, CMD=20, FG_STAT=24, IDENT=28;
    reg clk=0, rst=1, valid=0, write=0;
    reg [19:0] addr=0;
    reg [31:0] wdata=0;
    reg [3:0] wstrb=0;
    wire ready;
    wire [31:0] rdata;
    tri1 [N-1:0] scl, sda;
    reg [N-1:0] present={N{1'b1}};
    reg hold_scl0=0;
    assign scl[0]=hold_scl0 ? 1'b0 : 1'bz;
    always #5 clk=~clk;
    osfp_bank #(.PORTS(N),.CACHE_BYTES(CACHE_BYTES),.FG_BYTES(FG_BYTES),.CLK_HZ(16_000_000),.I2C_HZ(400_000),.TIMEOUT_CYCLES(400))
        dut(.*);
    wire [N-1:0] active;
    reg all_concurrent=0;
    always @(posedge clk) if (!rst && &active) all_concurrent=1;
    genvar k;
    for (k=0;k<N;k=k+1) begin : modules
        cmis_target #(.PORT_ID(k)) device(.scl(scl[k]),.sda(sda[k]),.present(present[k]));
        assign active[k]=device.active;
    end

    function automatic integer csr(input integer port, input integer regnum);
        csr=CTRL+64*port+regnum;
    endfunction
    function automatic integer txbuf(input integer port);
        txbuf='h4000+256*port;
    endfunction
    function automatic [31:0] signature(input integer port, input integer offset);
        integer b;
        for (b=0;b<4;b=b+1) signature[8*b+:8]=(offset+b)^(3*port);
    endfunction
    task automatic wr(input [19:0] a,input [31:0] data,input [3:0] be=4'hf);
        begin
            @(negedge clk); valid=1; write=1; addr=a; wdata=data; wstrb=be;
            do @(posedge clk); while (ready !== 1'b1);
            @(negedge clk); valid=0; write=0; wstrb=0;
        end
    endtask
    task automatic rd(input [19:0] a,output reg [31:0] data);
        begin
            @(negedge clk); valid=1; write=0; addr=a; wstrb=0;
            do @(posedge clk); while (ready !== 1'b1);
            data=rdata;
            @(negedge clk); valid=0;
        end
    endtask
    task automatic eq(input [19:0] a,input [31:0] expected);
        reg [31:0] value;
        begin rd(a,value); if (value !== expected)
            $fatal(1,"MMIO @%05h got=%08h expected=%08h",a,value,expected);
        end
    endtask
    task automatic wait_mask(input [19:0] a,input [31:0] maskv,input [31:0] expected);
        reg [31:0] value;
        integer i;
        begin
            rd(a,value);
            for(i=0;i<80_000 && (value & maskv) !== expected;i=i+1) rd(a,value);
            if ((value & maskv) !== expected)
                $fatal(1,"MMIO wait @%h mask=%h expected=%h got=%h",a,maskv,expected,value);
        end
    endtask
    task automatic poll(input integer port,input integer offset,input integer count,input bit enable);
        wr(csr(port,CFG), {enable,14'b0,count[8:0],offset[7:0]});
    endtask
    task automatic pause_port(input integer port);
        begin
            poll(port,0,4,0); wait_mask(csr(port,FG_STAT),8,0);
        end
    endtask
    task automatic submit(input integer port,input integer mode,input integer offset,input integer count);
        begin wr(csr(port,DESC),(count<<16)|(offset<<8)|mode); wr(csr(port,CMD),1); end
    endtask
    task automatic complete_fg(input integer port,input integer err);
        wait_mask(csr(port,FG_STAT),'hf3,(err<<4)|2);
    endtask
    reg [31:0] v, seq0, seq1, peer0, peer1;
    integer p, ack_count, nack_count;
    initial begin
        repeat(6) @(negedge clk); rst=0;
        if (CACHE_BYTES == 13 && FG_BYTES == 5) begin
            eq(csr(0,IDENT),32'h0005_000d);
            eq(csr(0,CFG),32'h0000_0d00);
            poll(0,32,13,1);
            wait_mask(csr(0,META),32'hffff_ffff,32'h8000_0d20);
            eq(0,signature(0,32));
            eq(12,32'h0000_002c); eq(16,0); eq('h1000c,32'h0000_002c);
            poll(0,32,14,1); eq(csr(0,CFG),32'h8000_0d20);
            wait_mask(csr(0,POLL_STAT),16,16);
            wr(txbuf(0)+4,32'h12345678); eq(txbuf(0)+4,32'h78);
            submit(0,0,40,6); complete_fg(0,3);
            submit(0,0,40,5); complete_fg(0,0);
            eq(txbuf(0),signature(0,40)); eq(txbuf(0)+4,32'h2c);
            $display("PASS resized 13-byte cache and 5-byte staging with padded tail");
            $finish;
        end
        eq(csr(0,IDENT),32'h0080_0080);
        for (p=0;p<N;p=p+1) begin
            eq(csr(p,SEQ),0);
            eq(csr(p,CFG),32'h00008000);
            poll(p,16,8,1);
        end
        wait_mask(csr(N-1,META),'h8001ffff,32'h80000810);
        // Random port selection may incur a synchronous RAM access. The second
        // contiguous dword on that port must complete on the next rising edge.
        @(negedge clk); valid=1; write=0;
        for (p=0;p<N;p=p+1) begin
            addr='h10000+128*p;
            do @(posedge clk); while (ready !== 1'b1);
            if (rdata !== signature(p,16)) $fatal(1,"cache read port %0d got %h",p,rdata);
            @(negedge clk); addr='h10004+128*p;
            @(posedge clk);
            if (ready !== 1'b1 || rdata !== signature(p,20))
                $fatal(1,"sequential DMA word port %0d ready=%b got %h",p,ready,rdata);
            @(negedge clk);
        end
        valid=0;
        for(p=0;p<N;p=p+1) begin
            eq(p*256,signature(p,16));
            eq('h12100+4*p,32'h80000810);
            rd(csr(p,SEQ),v); if (v === 0 || ^v === 1'bx) $fatal(1,"invalid generation");
        end
        $display("PASS %0d independent lanes, packed aliases, contiguous DMA-side reads",N);
        if (N == 64) begin
            if (!all_concurrent) $fatal(1,"all devices were never active concurrently");
            for (p=0;p<N;p=p+1) begin
                wr(txbuf(p),32'h98761200+p);
                submit(p,1,'ha0,4);
            end
            for (p=0;p<N;p=p+1) begin
                complete_fg(p,0);
                wr(txbuf(p),0);
                submit(p,0,'ha0,4);
            end
            for (p=0;p<N;p=p+1) begin
                complete_fg(p,0); eq(txbuf(p),32'h98761200+p);
            end
            $display("PASS 64 distinct posted payloads and foreground I2C readback");
            $finish;
        end
        // The request enters during an active poll. A duplicate must not replace it.
        wait_mask(csr(0,FG_STAT),8,8);
        rd(csr(N-1,SEQ),peer0);
        submit(0,0,'h30,8);
        wr(csr(0,CMD),1);
        wait_mask(csr(0,FG_STAT),5,5);
        complete_fg(0,0);
        eq(txbuf(0),signature(0,'h30));
        eq(txbuf(0)+4,signature(0,'h34));
        wait_mask(csr(0,FG_STAT),4,4); wr(csr(0,FG_STAT),4);
        wait_mask(csr(0,FG_STAT),4,0);
        wait_mask(csr(0,FG_STAT),8,8);
        rd(csr(N-1,SEQ),peer1);
        if(peer0 == peer1) $fatal(1,"peer polling stalled");
        pause_port(0);
        rd(csr(0,SEQ),seq0); eq('h12000,seq0);
        // Submit halfway through the first chunk of a 32-byte scan.
        // After command completion, no partial snapshot may have been published.
        ack_count=modules[0].device.read_bytes;
        poll(0,24,32,1);
        wait(modules[0].device.read_bytes == ack_count+2);
        submit(0,0,'h50,1); complete_fg(0,0);
        eq(csr(0,SEQ),seq0); eq(csr(0,META),32'h80000810);
        if(modules[0].device.read_bytes != ack_count+9)
            $fatal(1,"foreground did not run immediately after current 8-byte chunk");
        pause_port(0);
        // Change the polling range. The old data must survive a partially received scan.
        poll(0,32,8,1);
        wait(modules[0].device.state == 5);  // target is sending the first read byte
        repeat (14) @(negedge scl[0]);
        hold_scl0=1;
        wait_mask(csr(0,POLL_STAT),15,2);
        eq(csr(0,SEQ),seq0);
        eq(csr(0,META),32'h80000810); eq(0,signature(0,16));
        poll(0,32,8,0); present[0]=0; hold_scl0=0;
        repeat(100) @(negedge clk);
        // Model release/reinsertion of the faulted module.
        present[0]=1;
        poll(0,32,8,1);
        wait_mask(csr(0,META),'h8001ffff,32'h80000820);
        pause_port(0);
        eq(0,signature(0,32)); eq(4,signature(0,36));
        rd(csr(0,SEQ),seq1); if(seq1==seq0) $fatal(1,"missing publication");
        $display("PASS foreground priority, duplicate rejection, recovery and atomic cache publication");
        // A current-address sequence must run with polling drained to keep its pointer.
        ack_count=modules[0].device.master_acks;
        nack_count=modules[0].device.master_nacks;
        submit(0,0,'h60,1); complete_fg(0,0); rd(txbuf(0),v);
        if(v[7:0] !== 8'h60) $fatal(1,"single indexed read");
        submit(0,2,'hee,1); complete_fg(0,0); rd(txbuf(0),v);
        if(v[7:0] !== 8'h61) $fatal(1,"single current read");
        submit(0,2,'hee,4); complete_fg(0,0); eq(txbuf(0),32'h65646362);
        if(modules[0].device.master_acks-ack_count != 3 ||
           modules[0].device.master_nacks-nack_count != 3) $fatal(1,"terminal NACK");
        wr(txbuf(0),32'hb4b3b2b1); wr(txbuf(0),32'h00420048,4'b0101);
        submit(0,1,'ha0,4); complete_fg(0,0);
        submit(0,0,'ha0,4); complete_fg(0,0); eq(txbuf(0),32'hb442b248);
        wr(txbuf(0),32'h71,1); submit(0,1,'ha1,1); complete_fg(0,0);
        submit(0,0,'ha0,4); complete_fg(0,0); eq(txbuf(0),32'hb4427148);
        submit(0,3,0,4); complete_fg(0,3);
        submit(0,0,0,0); complete_fg(0,3);
        submit(0,1,0,129); complete_fg(0,3);
        poll(0,127,2,1); eq(csr(0,CFG),32'h00000400);
        pause_port(1); rd(csr(1,SEQ),seq1);
        present[1]=0; poll(1,16,4,1); wait_mask(csr(1,POLL_STAT),15,1);
        eq(csr(1,SEQ),seq1); eq(256,signature(1,16));
        submit(1,0,'h20,1); complete_fg(1,1);
        present[1]=1; wait_mask(csr(1,POLL_STAT),15,0);
        poll(1,0,128,1); wait_mask(csr(1,META),'h8001ffff,32'h80008000);
        // Selector bytes are 00h in this model before software selects bank/page.
        eq(256+124,{16'h0000,8'd126,8'd127});
        // On the next scan the module's COR flags clear, the RTL keeps observed bits.
        rd(csr(1,SEQ),seq1);
        wait_mask(csr(1,SEQ),32'hffffffff,seq1+1);
        eq(256+8,0); eq(csr(1,'h20),signature(1,8));
        wr(csr(1,'h20),32'h00ff00ff,4'b0001);
        eq(csr(1,'h20),signature(1,8) & 32'hffffff00);
        $display("PASS six command forms, byte strobes, invalid ranges, NACKs, 128-byte polling and sticky COR flags");
        $finish;
    end
    initial begin #7_000_000; $fatal(1,"bank suite timeout addr=%h data=%h",addr,rdata); end
endmodule
