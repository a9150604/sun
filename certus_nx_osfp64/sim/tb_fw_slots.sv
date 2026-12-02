`timescale 1ns/1ps
// Boot the real firmware and drive two independent DMA mailbox slots. Uses
// pin-level I2C targets and the application-side host bus without a PCIe IP.
module tb_fw_slots;
    reg clk=0, rst=1, valid=0, write_op=0;
    reg [20:0] addr=0;
    reg [31:0] wdata=0;
    tri1 [1:0] scl,sda;
    reg [1:0] present=2'b11;
    wire trap, ready;
    wire [31:0] rdata;
    always #5 clk=~clk;
    osfp_soc #(.PORTS(2), .CACHE_BYTES(8), .CLK_HZ(200000), .BAUD(9600),
               .I2C_HZ(10000)) dut (
        .clk(clk), .rst(rst), .uart_rx(1'b1), .uart_tx(), .cpu_trap(trap),
        .scl(scl), .sda(sda), .host_valid(valid), .host_write(write_op),
        .host_addr(addr), .host_wdata(wdata), .host_wstrb(4'hf),
        .host_ready(ready), .host_rdata(rdata)
    );
    cmis_target #(.PORT_ID(0)) t0(.scl(scl[0]),.sda(sda[0]),.present(present[0]));
    cmis_target #(.PORT_ID(1)) t1(.scl(scl[1]),.sda(sda[1]),.present(present[1]));
    reg measure=0, overlap=0;
    always @(posedge clk) begin
        if (!rst && trap) $fatal(1,"firmware trapped");
        if (measure && t0.active && t1.active) overlap <= 1;
    end
    initial begin repeat(900000) @(posedge clk); $fatal(1,"slot test timed out"); end

    task automatic access(input bit wr,input [20:0] offset,
                          input [31:0] data,output reg [31:0] value);
        @(negedge clk); valid=1; write_op=wr; addr=offset; wdata=data;
        @(posedge clk); while (!ready) @(posedge clk);
        value=rdata;
        @(negedge clk); valid=0;
    endtask
    task automatic store(input [20:0] off,input [31:0] value);
        reg [31:0] unused_word;
        access(1,off,value,unused_word);
    endtask
    task automatic waitword(input [20:0] off,input [31:0] expected);
        reg [31:0] value;
        do begin
            repeat(40) @(posedge clk);
            access(0,off,0,value);
        end while (value !== expected);
    endtask
    task automatic check(input [20:0] off,input [31:0] expected);
        reg [31:0] value;
        access(0,off,0,value);
        if (value !== expected) $fatal(1,"addr=%h got=%h expected=%h",off,value,expected);
    endtask
    task automatic setup_job(input integer p,op,offset,length);
        store('h100008+p*32,op);
        store('h10000c+p*32,offset);
        store('h100010+p*32,length);
    endtask
    task automatic submit(input integer p,seq);
        store('h100000+p*32,seq);
    endtask
    task automatic completion(input integer p,seq,status);
        waitword('h100004+p*32,seq);
        check('h100014+p*32,status);
    endtask
    integer starts_before;
    initial begin
        repeat(8) @(negedge clk);
        rst=0;
        waitword('h100ffc,32'h4f534631);
        setup_job(0,4,0,0); setup_job(1,4,0,0);
        submit(0,1); submit(1,1);
        completion(0,1,0); completion(1,1,0);
        if(t0.active || t1.active) $fatal(1,"pause acknowledged before bus idle");

        // 24 bytes on each bus force three physical reads. Observe true overlap.
        setup_job(0,0,'h20,24); setup_job(1,0,'h30,24);
        measure=1;
        submit(0,2); submit(1,2);
        completion(0,2,0); completion(1,2,0);
        measure=0;
        if(!overlap) $fatal(1,"independent slots serialized on I2C");
        check('h4000,32'h23222120); check('h4014,32'h37363534);
        check('h4100,32'h30313233); check('h4114,32'h44454647);
        $display("PASS two PicoRV32 mailbox jobs overlap on separate physical buses");

        // The bank stays paused while current-address reads follow each pointer.
        setup_job(0,2,0,4); setup_job(1,2,0,4);
        submit(0,3); submit(1,3);
        completion(0,3,0); completion(1,3,0);
        check('h4000,32'h3b3a3938); check('h4100,32'h48494a4b);

        // One absent module cannot prevent completion on another bus.
        present[0]=0;
        setup_job(0,0,'h40,1); setup_job(1,3,'h50,4);
        submit(0,4); submit(1,4);
        completion(0,4,'h11); completion(1,4,0);
        waitword('h12104,32'h80000450); check('h10080,32'h50515253);
        present[0]=1;
        setup_job(0,0,127,2); submit(0,5); completion(0,5,1);
        setup_job(0,0,'h40,1); submit(0,6); completion(0,6,0);
        setup_job(1,3,0,9); submit(1,5); completion(1,5,1);
        check('h8040,32'h80000450);
        $display("PASS current-address continuity, asymmetric NACK, range errors and recovery");
        // A physical read collects bytes 8..13 and clears them at the target.
        setup_job(0,0,8,6); submit(0,7); completion(0,7,0);
        starts_before=t0.starts;
        setup_job(0,6,8,6); submit(0,8); completion(0,8,0);
        check('h4000,32'h0b0a0908); check('h4004,32'h00000d0c);
        // Clear masks at unaligned offsets 11/12/13, spanning both CSRs.
        store('h4000,32'h00010802);
        setup_job(0,7,11,3); submit(0,9); completion(0,9,0);
        setup_job(0,6,8,6); submit(0,10); completion(0,10,0);
        check('h4000,32'h090a0908); check('h4004,32'h00000c04);
        setup_job(0,7,13,2); submit(0,11); completion(0,11,1);
        if(t0.starts != starts_before) $fatal(1,"flag operations touched the physical bus");
        $display("PASS sticky flag read, masked clear across CSR boundary, invalid range");
        $finish;
    end
endmodule
