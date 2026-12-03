`timescale 1ns/1ps
module tb_osfp_bank #(parameter integer N=3, CACHE_BYTES=128, FG_BYTES=128);
    bit test_passed = 0;
    // The runner also builds N=64 for the full concurrent-port aperture test.
    localparam integer CTRL = 'h8000, CFG=0, META=4, SEQ=8, POLL_STAT=12,
                       DESC=16, CMD=20, FG_STAT=24, IDENT=28, SCRATCH_LO='h28, SCRATCH_HI='h2c;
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
    // Observe only target pins/counters and the CPU MMIO interface.
    wire [31:0] starts[0:N-1], rx_bytes[0:N-1];
    wire [N-1:0] active;
    reg all_concurrent=0;
    always @(posedge clk) if (!rst && &active) all_concurrent=1;
    genvar k;
    for (k=0;k<N;k=k+1) begin : modules
        cmis_target #(.PORT_ID(k)) device(.scl(scl[k]),.sda(sda[k]),.present(present[k]));
        assign active[k]=device.active;
        assign starts[k]=device.starts;
        assign rx_bytes[k]=device.read_bytes;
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
    task automatic configure(input integer port,input integer offset,input integer count);
        wr(csr(port,CFG), {1'b1,14'b0,count[8:0],offset[7:0]});
    endtask
    task automatic descriptor(input integer p, mode, reg_num, length, cursor, input bit cache, scratch=0);
        wr(csr(p,DESC),(cursor<<24)|(length<<16)|(reg_num<<8)|(scratch<<3)|(cache<<2)|mode);
    endtask

    task automatic submit(input integer p, mode, reg_num, length, cursor=0, input bit cache=0, scratch=0);
        begin descriptor(p,mode,reg_num,length,cursor,cache,scratch); wr(csr(p,CMD),1); end
    endtask

    task automatic finish_cmd(input integer p, err=0);
        wait_mask(csr(p,FG_STAT),'hfb,(err<<4)|2);
    endtask

    function automatic [31:0] image(input integer off, length);
        image=32'h80000000|(length<<8)|off;
    endfunction

    task automatic publish(input integer p, off, length);
        wr(csr(p,META),image(off,length));
    endtask

    task automatic clear_rejection(input integer p);
        begin wait_mask(csr(p,FG_STAT),4,4); wr(csr(p,FG_STAT),4); wait_mask(csr(p,FG_STAT),4,0); end
    endtask

    task automatic idle_gap(input integer p, clocks);
        integer previous;
        begin
            previous=starts[p];
            repeat(clocks) @(posedge clk);
            if (active[p] || starts[p]!==previous)
                $fatal(1,"unexpected wire traffic without CPU CMD on port %0d",p);
        end
    endtask

    // This task is the software stimulus. Each invocation submits exactly one
    // wire transaction. The peripheral must never infer a follow-on command.
    task automatic capture(input integer p, start_reg, count, cursor);
        begin submit(p,0,start_reg,count,cursor,1); finish_cmd(p); end
    endtask

    task automatic full_page(input integer p);
        integer i;
        begin
            configure(p,0,128);
            for(i=0;i<128;i=i+8) capture(p,i,8,i);
            publish(p,0,128);
        end
    endtask

    task automatic small_buffers;
        begin
            eq(csr(0,IDENT),32'h0005000d);
            configure(0,32,13); idle_gap(0,300);
            capture(0,32,8,0); eq(csr(0,SEQ),0);
            publish(0,32,13); clear_rejection(0); eq(csr(0,META),0);
            capture(0,40,5,8); idle_gap(0,300); eq(csr(0,SEQ),0);
            publish(0,32,13);
            eq(csr(0,META),image(32,13)); eq(csr(0,SEQ),1);
            eq(0,signature(0,32)); eq(12,32'h2c); eq(16,0); eq('h1000c,32'h2c);
            configure(0,32,14); eq(csr(0,CFG),image(32,13));
            wait_mask(csr(0,POLL_STAT),16,16);
            wr(txbuf(0)+4,32'h12345678); eq(txbuf(0)+4,32'h78);
            submit(0,0,40,5,1); finish_cmd(0,3);
            submit(0,0,40,5); finish_cmd(0);
            eq(txbuf(0),signature(0,40)); eq(txbuf(0)+4,32'h2c);
            $display("PASS CPU-built non-word-aligned 13-byte cache and 5-byte foreground buffer");
        end
    endtask

    task automatic initial_scan;
        integer p;
        begin
            for(p=0;p<N;p=p+1) begin
                eq(csr(p,SEQ),0); eq(csr(p,CFG),32'h00008000); eq(csr(p,IDENT),32'h00800080);
                configure(p,16,16);
                descriptor(p,0,16,8,0,1);
            end
            repeat (500) @(negedge clk);
            for(p=0;p<N;p=p+1) begin
                if (starts[p] !== 0) $fatal(1,"CFG/DESC alone started port %0d",p);
                eq(csr(p,META),0);
                wr(csr(p,CMD),1);
            end
            // Staging belongs to the host throughout cache-only wire transfers.
            for(p=0;p<N;p=p+1) begin
                wait_mask(csr(p,FG_STAT),9,9);
                wr(txbuf(p),32'h98761200+p); eq(txbuf(p),32'h98761200+p);
            end
            // A second CMD and a commit during transfer must have no effect.
            wr(csr(0,CMD),1); clear_rejection(0);
            publish(0,16,16); clear_rejection(0);
            for(p=0;p<N;p=p+1) begin
                finish_cmd(p); eq(csr(p,META),0); eq(csr(p,SEQ),0); eq(p*256,0);
                if (starts[p]!==2 || rx_bytes[p]!==8) $fatal(1,"unexpected first chunk port %0d",p);
            end
            idle_gap(0,600);
            publish(0,16,16); clear_rejection(0); eq(csr(0,SEQ),0);
            for(p=0;p<N;p=p+1) submit(p,0,24,8,8,1);
            for(p=0;p<N;p=p+1) begin
                finish_cmd(p); eq(csr(p,META),0); eq(csr(p,SEQ),0); eq(p*256,0);
                if (starts[p]!==4 || rx_bytes[p]!==16) $fatal(1,"unexpected second chunk port %0d",p);
            end
            idle_gap(0,500);
            publish(0,17,16); clear_rejection(0); eq(csr(0,SEQ),0);
            for(p=0;p<N;p=p+1) begin
                publish(p,16,16); eq(csr(p,SEQ),1);
                eq('h12100+4*p,image(16,16)); eq('h12000+4*p,1);
            end
            // Arbitrary bank selection waits for ready. Each of the remaining
            // three contiguous dwords must arrive on the next rising edge.
            @(negedge clk); valid=1; write=0;
            for(p=0;p<N;p=p+1) begin
                addr='h10000+128*p;
                do @(posedge clk); while(ready !== 1'b1);
                if (rdata !== signature(p,16)) $fatal(1,"cache data port %0d",p);
                for(integer j=1;j<4;j=j+1) begin
                    @(negedge clk); addr='h10000+128*p+4*j;
                    @(posedge clk);
                    if (ready !== 1'b1 || rdata !== signature(p,16+4*j))
                        $fatal(1,"stream port %0d word %0d ready=%b data=%h",p,j,ready,rdata);
                end
                @(negedge clk);
            end
            valid=0;
            if (!all_concurrent) $fatal(1,"independent devices did not run concurrently");
            $display("PASS %0d concurrent lanes, explicit CPU CMD per chunk and explicit snapshot publication",N);
        end
    endtask

    task automatic parallel_foreground;
        integer p;
        begin
            for(p=0;p<N;p=p+1) submit(p,1,'ha0,4);
            for(p=0;p<N;p=p+1) begin
                finish_cmd(p); wr(txbuf(p),0);
                submit(p,0,'ha0,4);
            end
            for(p=0;p<N;p=p+1) begin
                finish_cmd(p); eq(txbuf(p),32'h98761200+p);
                eq(csr(p,SEQ),1);
            end
            $display("PASS %0d isolated foreground write/readbacks from host-staged data",N);
        end
    endtask

    task automatic priority_and_errors;
        integer prev_bytes;
        begin
            // CPU inserts foreground work between scan chunks, abandons the
            // partial scan, and restarts it at shadow cursor 0.
            configure(0,32,16);
            capture(0,32,8,0);
            eq(csr(0,META),image(16,16)); eq(0,signature(0,16));
            submit(0,0,'h51,3,2); finish_cmd(0);
            eq(txbuf(0)+4,32'h00000053); // preceding staged DWORD was cleared
            eq(csr(0,SEQ),1);
            // A hole in source addresses must not be accepted merely because
            // the number of captured bytes equals the requested image length.
            capture(0,41,8,8); publish(0,32,16); clear_rejection(0);
            eq(csr(0,SEQ),1);
            capture(0,32,8,0);
            submit(0,0,40,8,8,1);
            wait(modules[0].device.state == 5);
            repeat(14) @(negedge scl[0]);
            hold_scl0=1;
            // Other ports still accept explicit CPU commands during the fault.
            submit(1,0,76,4); finish_cmd(1); eq(txbuf(1),signature(1,76));
            finish_cmd(0,2); wait_mask(csr(0,POLL_STAT),15,2);
            eq(csr(0,SEQ),1); eq(csr(0,META),image(16,16)); eq(0,signature(0,16));
            publish(0,32,16); clear_rejection(0); eq(csr(0,SEQ),1);
            present[0]=0; hold_scl0=0; repeat(30) @(negedge clk); present[0]=1;
            idle_gap(0,500);
            capture(0,32,8,0); capture(0,40,8,8); publish(0,32,16);
            eq(csr(0,SEQ),2); eq(csr(0,META),image(32,16)); eq(0,signature(0,32));
            eq(12,signature(0,44));
            // An unaccepted address is returned to software for a retry decision.
            present[1]=0; prev_bytes=starts[1]; submit(1,0,32,1); finish_cmd(1,5);
            idle_gap(1,700);
            if(starts[1]!=prev_bytes+1) $fatal(1,"unexpected address retry");
            submit(1,0,32,1,0,1); finish_cmd(1,5);
            wait_mask(csr(1,POLL_STAT),15,1); eq(csr(1,SEQ),1);
            present[1]=1; submit(1,0,32,1); finish_cmd(1,0);
            $display("PASS foreground scheduling by CPU, failed scan rollback and explicit retry");
        end
    endtask

    task automatic foreground_forms;
        reg [31:0] v;
        integer acks,nacks,prior;
        begin
            wr(txbuf(0)+4,0);
            acks=modules[0].device.master_acks; nacks=modules[0].device.master_nacks;
            submit(0,0,'h60,1); finish_cmd(0); rd(txbuf(0),v);
            if (v[7:0]!==8'h60) $fatal(1,"single offset read");
            submit(0,2,0,1); finish_cmd(0); rd(txbuf(0),v);
            if(v[7:0]!==8'h61) $fatal(1,"single current read");
            submit(0,2,0,4,4); finish_cmd(0); eq(txbuf(0)+4,32'h65646362);
            if(modules[0].device.master_acks-acks!=3 || modules[0].device.master_nacks-nacks!=3)
                $fatal(1,"invalid read ACK/NACK");
            wr(txbuf(0)+4,32'hb4b3b2b1); wr(txbuf(0)+4,32'h00420048,4'b0101);
            submit(0,1,'ha0,4,4); finish_cmd(0);
            submit(0,0,'ha0,4); finish_cmd(0); eq(txbuf(0),32'hb442b248);
            wr(txbuf(0)+8,32'h71,1); submit(0,1,'ha1,1,8); finish_cmd(0);
            submit(0,0,'ha0,4); finish_cmd(0); eq(txbuf(0),32'hb4427148);
            prior=starts[0];
            submit(0,3,0,4); finish_cmd(0,3);
            submit(0,0,0,0); finish_cmd(0,3);
            submit(0,1,0,9); finish_cmd(0,3);
            submit(0,2,0,2,127); finish_cmd(0,3);
            submit(0,1,32,4,0,1); finish_cmd(0,3);
            if(starts[0]!=prior) $fatal(1,"illegal command started I2C");
            configure(0,127,2); eq(csr(0,CFG),image(32,16));
            $display("PASS physical access forms, staging cursors, range validation and byte strobes");
        end
    endtask

    task automatic uart_scratch;
        integer prior;
        begin
            // CPU produces the byte stream via any port's CSR in this group.
            wr(csr(0,SCRATCH_LO),32'h12c056a4);
            wr(csr(1,SCRATCH_HI),32'h0edcba98);
            wr(csr(2,SCRATCH_HI),32'h11002200,4'b1010);
            eq(csr(1,SCRATCH_LO),32'h12c056a4);
            eq(csr(0,SCRATCH_HI),32'h11dc2298);
            if(N>8) begin
                wr(csr(8,SCRATCH_LO),32'hdeadbeef);
                wr(csr(9,SCRATCH_HI),32'h76543210);
                eq(csr(0,SCRATCH_LO),32'h12c056a4);
                eq(csr(1,SCRATCH_HI),32'h11dc2298);
            end
            wr(txbuf(1),32'hc03e17d9);
            submit(1,1,'hb0,8,0,0,1);
            wait_mask(csr(1,FG_STAT),9,1);
            eq(txbuf(1),32'hc03e17d9);
            wr(txbuf(1),32'h147e2ac3);
            eq(txbuf(1),32'h147e2ac3);
            finish_cmd(1);
            // Clear both words to prove RX fills scratch from the I2C pins.
            wr(csr(0,SCRATCH_LO),0); wr(csr(0,SCRATCH_HI),0);
            submit(1,0,'hb0,8,0,0,1);
            wait_mask(csr(1,FG_STAT),9,1);
            eq(txbuf(1),32'h147e2ac3);
            wr(txbuf(1),32'hef003600,4'b1010);
            finish_cmd(1);
            eq(txbuf(1),32'hef7e36c3);
            eq(csr(2,SCRATCH_LO),32'h12c056a4);
            eq(csr(2,SCRATCH_HI),32'h11dc2298);
            if(N>8) begin
                eq(csr(9,SCRATCH_LO),32'hdeadbeef);
                eq(csr(8,SCRATCH_HI),32'h76543210);
            end
            prior=starts[1];
            submit(1,0,'hb0,1,1,0,1); finish_cmd(1,3);
            submit(1,0,'hb0,1,0,1,1); finish_cmd(1,3);
            submit(1,1,'hb0,9,0,0,1); finish_cmd(1,3);
            if(starts[1]!=prior) $fatal(1,"invalid scratch descriptor started I2C");
            $display("PASS CPU UART scratch TX/RX, group alias/isolation and concurrent host staging");
        end
    endtask

    initial begin
        repeat(6) @(negedge clk); rst=0;
        if(CACHE_BYTES==13 && FG_BYTES==5) small_buffers();
        else begin
            initial_scan(); parallel_foreground();
            if(N==3) begin
                // Give the nonzero-cursor test a known sentinel trailing word.
                wr(txbuf(0)+4,0);
                priority_and_errors(); foreground_forms();
                full_page(1);
                eq(csr(1,META),image(0,128)); eq(csr(1,SEQ),2);
                eq(256+124,{16'h0000,8'd126,8'd127});
                eq(256+8,signature(1,8)); eq(csr(1,'h20),signature(1,8));
                full_page(1);
                eq(csr(1,SEQ),3); eq(256+8,0); eq(csr(1,'h20),signature(1,8));
                wr(csr(1,'h20),32'h00ff00ff,4'b0001);
                eq(csr(1,'h20),signature(1,8) & 32'hffffff00);
                $display("PASS CPU-issued 16-chunk full-page reads, sticky COR and W1C");
            end
        end
        uart_scratch();
        test_passed = 1;
        $finish;
    end
    initial begin #7_000_000; $fatal(1,"bank suite timeout addr=%h data=%h",addr,rdata); end
endmodule
