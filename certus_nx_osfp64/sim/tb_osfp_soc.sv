`timescale 1ns/1ps
// Run the shipped firmware on PicoRV32. Drive only the host bus, UART and I2C pins.
module tb_osfp_soc;
    bit test_passed = 0;
    reg clk=0, rst=1, rx=1;
    always #1250 clk=~clk;
    tri1 [1:0] scl,sda;
    wire tx,trap,ready;
    reg valid=0,wr=0;
    reg [20:0] addr=0;
    reg [31:0] wd=0;
    wire [31:0] rd;
    osfp_soc #(.PORTS(2), .CLK_HZ(400000), .BAUD(25000), .I2C_HZ(25000))
        dut(.clk(clk),.rst(rst),.uart_rx(rx),.uart_tx(tx),.cpu_trap(trap),
            .scl(scl),.sda(sda),.host_valid(valid),.host_write(wr),.host_addr(addr),
            .host_wstrb(4'hf),.host_wdata(wd),.host_ready(ready),.host_rdata(rd));
    cmis_target target(.scl(scl[0]),.sda(sda[0]),.present(1'b1));
    cmis_target #(.PORT_ID(1)) target1(.scl(scl[1]),.sda(sda[1]),.present(1'b1));
    always @(posedge clk) if (!rst && trap) $fatal(1,"CPU trapped pc=%h",dut.cpu.reg_pc);
    initial begin repeat(1100000) @(posedge clk); $fatal(1,"SoC watchdog pc=%h",dut.cpu.reg_pc); end

    task automatic access(input bit write_op,input [20:0] offset,
                          input [31:0] data,output reg [31:0] value);
        @(negedge clk);
        addr=offset; wr=write_op; wd=data; valid=1;
        @(posedge clk); while (!ready) @(posedge clk);
        value=rd;
        @(negedge clk); valid=0;
    endtask
    task automatic store(input [20:0] off,input [31:0] value);
        reg [31:0] ignored;
        access(1,off,value,ignored);
    endtask
    task automatic await_word(input [20:0] off,input [31:0] expect_word);
        reg [31:0] v;
        do begin repeat (60) @(posedge clk); access(0,off,0,v); end
        while(v!==expect_word);
    endtask
    task automatic send_byte(input [7:0] value);
        @(negedge clk); rx=0; repeat(16) @(negedge clk);
        for(integer j=0;j<8;j=j+1) begin rx=value[j]; repeat(16) @(negedge clk); end
        rx=1; repeat(16) @(negedge clk);
    endtask
    task automatic get_byte(output reg [7:0] value);
        @(negedge tx); repeat(24) @(posedge clk);
        for(integer j=0;j<8;j=j+1) begin value[j]=tx; repeat(16) @(posedge clk); end
        if(tx!==1) $fatal(1,"bad UART stop bit");
    endtask
    function automatic [7:0] crc(input [7:0] prev,input [7:0] value);
        reg [7:0] c;
        c=prev^value;
        for(integer j=0;j<8;j=j+1) c=(c<<1)^(c[7]?8'h07:8'h00);
        crc=c;
    endfunction
    // All frames target port zero. Return bytes occupy ascending byte lanes.
    task automatic uart_command(input [7:0] op, offset, length,
                                input bit has_payload, input [127:0] payload, input bit corrupt,
                                input [7:0] expected_status, expected_size,
                                input [127:0] expected_data);
        reg [7:0] c,b,status,n;
        c=crc(crc(crc(crc(0,op),0),offset),length);
        if (has_payload)
            for(integer j=0;j<length;j=j+1) c=crc(c,payload[8*j+:8]);
        fork
            begin
                send_byte('ha5); send_byte(op); send_byte(0); send_byte(offset);
                send_byte(length);
                if (has_payload)
                    for(integer j=0;j<length;j=j+1) send_byte(payload[8*j+:8]);
                send_byte(c ^ corrupt);
            end
            begin
                get_byte(b); if(b!==8'h5a) $fatal(1,"UART response sync");
                get_byte(status); get_byte(n);
                if(status!==expected_status || n!==expected_size)
                    $fatal(1,"UART op=%h status=%h len=%h",op,status,n);
                begin : check_crc
                    reg [7:0] recv_crc;
                    recv_crc=crc(crc(0,status),n);
                    for(integer j=0;j<n;j=j+1) begin
                        get_byte(b);
                        if(b!==expected_data[j*8+:8]) $fatal(1,"UART data %h at %0d",b,j);
                        recv_crc=crc(recv_crc,b);
                    end
                    get_byte(b); if (b!==recv_crc) $fatal(1,"UART CRC");
                end
            end
        join
    endtask
    reg [31:0] v;
    initial begin
        repeat(10) @(negedge clk); rst=0;
        access(0,21'h100ffc,0,v);
        if(v!==0) $fatal(1,"ready exposed before boot");
        await_word('h100ffc,32'h4f534631);
        $display("PASS firmware boot and mailbox initialization");
        // Submit a DMA payload + write descriptor then read it back over I2C.
        store('h4000,32'h00ccbbaa);
        // Hold an unpublished DMA payload on port 0. Interpose UART transfers
        // before the doorbell, including >8-byte reads and writes across two
        // separate physical transactions and sticky-flag access.
        await_word('h12100,32'h80008000);
        uart_command(1,'h30,13,1,104'hca117e2f1e0dffeeddccbbaa99,0,0,0,0);
        uart_command(0,'h30,13,0,0,0,0,13,104'hca117e2f1e0dffeeddccbbaa99);
        // The final UART chunk left nonzero bytes in both scratch words.
        // Host reads, including a peer lane's shared-group alias, are zero.
        access(0,'h8028,0,v); if (v!==0) $fatal(1,"private UART word visible via host");
        access(0,'h806c,0,v); if (v!==0) $fatal(1,"private UART word visible via peer");
        uart_command(6,11,2,0,0,0,0,2,'h0c0b);
        uart_command(7,11,1,1,0,0,0,0,0);
        access(0,'h4000,0,v);
        if(v!==32'h00ccbbaa) $fatal(1,"UART overwrote prepared DMA payload %h",v);
        store('h100008,1); store('h10000c,'h60); store('h100010,3); store('h100000,1);
        await_word('h100004,1); await_word('h100014,0);
        store('h100008,0); store('h100000,2);
        await_word('h100004,2); await_word('h100014,0);
        // Delay host result retrieval across successful UART reads on the
        // same OSFP, exercising independent RX storage as well as TX.
        uart_command(0,'h41,9,0,0,0,0,9,72'h494847464544434241);
        uart_command(6,11,2,0,0,0,0,2,'h0c0b);
        access(0,'h4000,0,v);
        if(v[23:0]!==24'hccbbaa || target.write_bytes!=16) $fatal(1,"DMA write/read %h",v);
        $display("PASS same-port UART burst/flags preserve staged DMA TX and completed DMA RX");
        // An entire indexed read on port 1 stays in flight while a UART
        // read runs on port 0. The same-group scratch multiplexing is live.
        store('h100028,4); store('h10002c,0); store('h100030,0); store('h100020,1);
        await_word('h100024,1); await_word('h100034,0);
        store('h100028,0); store('h10002c,0); store('h100030,128); store('h100020,2);
        await_word('h8058,1);
        uart_command(0,'h41,9,0,0,0,0,9,72'h494847464544434241);
        access(0,'h100024,0,v);
        if(v!==1) $fatal(1,"long port 1 job did not overlap port 0 UART completion");
        await_word('h100024,2); await_word('h100034,0);
        access(0,'h4100,0,v); if(v!==32'h00010203) $fatal(1,"concurrent port1 RX first");
        access(0,'h417c,0,v); if(v!==32'h00007e7f) $fatal(1,"concurrent port1 RX last");
        $display("PASS different-port UART and DMA jobs overlap and preserve their return data");
        uart_command(0,'h42,3,0,0,1,4,0,0);
        uart_command(0,'h42,3,0,0,0,0,3,'h444342);
        $display("PASS UART CRC rejection, recovery and indexed burst read");
        await_word('h12100,32'h80008000);
        uart_command(6,11,2,0,0,0,0,2,'h0c0b);
        uart_command(7,11,1,1,'h03,0,0,0,0);
        uart_command(6,11,2,0,0,0,0,2,'h0c08);
        $display("PASS UART sticky flag read and W1C payload");
        access(0,'h10040,0,v);
        if(v!==32'h43424140) $fatal(1,"cached image mismatch %h",v);
        // Wait for the once-per-second CPU monitoring task to publish its copy.
        await_word('h100804,32'h80008000);
        access(0,'h101040,0,v);
        if(v!==32'h43424140) $fatal(1,"monitor data %h",v);
        $display("PASS periodic CPU monitoring and packed DMA cache");

        // Submit every type of management operation through the UART pins.
        uart_command(4,0,0,0,0,0,0,0,0);
        begin : paused_port
            integer prev_starts;
            prev_starts=target.starts;
            repeat(10000) @(posedge clk);
            if(target.starts!=prev_starts) $fatal(1,"paused port generated START");
        end
        uart_command(1,'h50,4,1,32'hdeadbeef,0,0,0,0);
        uart_command(0,'h50,2,0,0,0,0,2,'hbeef);
        uart_command(2,0,2,0,0,0,0,2,'hdead);
        uart_command(3,'h50,4,0,0,0,0,0,0);
        await_word('h12100,32'h80000450);
        uart_command(5,'h50,4,0,0,0,0,4,32'hdeadbeef);
        $display("PASS UART write/read/current, pause, firmware poll reconfiguration and cache read");
        @(negedge clk); rst=1; repeat(4) @(negedge clk); rst=0;
        access(0,'h100ffc,0,v); if(v!==0) $fatal(1,"stale READY after warm reset");
        $display("PASS SoC warm reset");
        test_passed = 1;
        $finish;
    end
endmodule
