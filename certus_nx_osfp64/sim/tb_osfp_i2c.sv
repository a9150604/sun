`timescale 1ns/1ps
module tb_osfp_i2c;
    bit test_passed = 0;
    reg clk = 0, rst_n = 0, start = 0;
    always #5 clk = ~clk;
    reg [1:0] op = 0;
    reg [7:0] reg_addr = 0;
    reg [8:0] length = 0;
    wire [7:0] tx_index, rx_index, rx_data;
    wire rx_valid, busy, done, scl_low, sda_low;
    wire [2:0] error;
    reg [7:0] payload [0:7], captured [0:7];
    wire [7:0] tx_data = payload[tx_index];
    tri1 scl, sda;
    reg stretch = 0, contend = 0, present = 1;
    assign scl = (scl_low || stretch) ? 1'b0 : 1'bz;
    assign sda = (sda_low || contend) ? 1'b0 : 1'bz;
    cmis_target target(.scl(scl), .sda(sda), .present(present));
    osfp_i2c #(.CLK_HZ(16_000_000), .I2C_HZ(400_000), .TIMEOUT_CYCLES(400))
        dut(.scl_i(scl), .sda_i(sda), .*);
    integer received;
    always @(posedge clk) if (rx_valid) begin
        if (rx_index !== received[7:0]) $fatal(1,"rx_index got %0d expected %0d",rx_index,received);
        captured[rx_index] = rx_data;
        received = received + 1;
    end

    task automatic command(input [1:0] mode, input [7:0] offset,
                           input [8:0] count, input [2:0] expected_error);
        integer prev_start, prev_stop, prev_restart, prev_ack, prev_nack;
        begin
            @(negedge clk);
            if (busy) $fatal(1,"busy on command launch");
            prev_start = target.starts;
            prev_stop = target.stops;
            prev_restart = target.restarts;
            prev_ack = target.master_acks;
            prev_nack = target.master_nacks;
            received = 0;
            start = 1; op = mode; reg_addr = offset; length = count;
            @(negedge clk);
            start = 0;
            while (!done) @(negedge clk);
            if (error !== expected_error)
                $fatal(1,"op %0d offset %h len %0d expected error %0d got %0d",mode,offset,count,expected_error,error);
            if (expected_error == 0) begin
                if (target.starts-prev_start != (mode == 0 ? 2 : 1) ||
                    target.restarts-prev_restart != (mode == 0 ? 1 : 0) ||
                    target.stops-prev_stop != 1) $fatal(1,"START/repeated START/STOP op %0d", mode);
                if (mode != 1 && (target.master_acks - prev_ack != count-1 ||
                                  target.master_nacks - prev_nack != 1 || received != count))
                    $fatal(1,"read byte count or master ACK/NACK op %0d length %0d", mode,count);
            end
            if (expected_error == 3 && target.starts != prev_start)
                $fatal(1,"bus access on illegal descriptor");
            @(negedge clk);
            if (done || busy) $fatal(1,"done/busy did not retire");
        end
    endtask

    task automatic expect_byte(input integer idx, input [7:0] wanted);
        if (captured[idx] !== wanted)
            $fatal(1,"rx[%0d] expected %h got %h", idx,wanted,captured[idx]);
    endtask

    task automatic expect_idle;
        integer starts, stops;
        begin
            starts = target.starts;
            stops = target.stops;
            repeat(1800) begin
                @(negedge clk);
                if (scl_low || sda_low || busy || done || target.starts != starts ||
                    target.stops != stops) $fatal(1,"wire activity without a new descriptor");
            end
        end
    endtask

    integer i, before_writes, before_restarts;
    initial begin
        repeat (6) @(negedge clk);
        rst_n = 1;
        expect_idle();
        command(0, 0, 8, 0);
        for (i=0; i<8; i=i+1) expect_byte(i,i);
        expect_idle();
        $display("PASS one authorized access per descriptor, no idle or post-success starts");
        command(0, 8'h17, 1, 0); expect_byte(0,8'h17);
        command(2, 8'hff, 1, 0); expect_byte(0,8'h18);
        command(2, 8'hff, 5, 0);
        for (i = 0; i < 5; i = i + 1) expect_byte(i,8'h19 + i);
        command(0,125,1,0);
        command(2,0,8,0);
        expect_byte(0,0); expect_byte(1,0);
        for (i=2; i<8; i=i+1) expect_byte(i,i-2);
        // This one-shot engine preserves the target's native page rollover.
        command(0,126,4,0);
        expect_byte(0,0); expect_byte(1,0); expect_byte(2,0); expect_byte(3,1);
        payload[0] = 8'h5d;
        command(1, 8'hd0, 1, 0);
        command(0, 8'hd0, 1, 0); expect_byte(0,8'h5d);
        for (i = 0; i < 7; i = i+1) payload[i] = 8'he8 - i;
        command(1, 8'hd1, 7, 0);
        command(0, 8'hd1, 7, 0);
        for (i = 0; i < 7; i = i+1) expect_byte(i,8'he8-i);
        // Model a CPU composing a 12-byte write. The first 8 bytes must
        // remain committed while a rejected second descriptor returns. Only
        // an explicit new submission can retry the 4 unaccepted bytes.
        for (i=0; i<8; i=i+1) payload[i] = 8'hc0+i;
        before_writes = target.write_bytes;
        command(1,8'ha0,8,0);
        expect_idle();
        for (i=0; i<4; i=i+1) payload[i] = 8'hc8+i;
        target.nack_addresses = 1;
        command(1,8'ha8,4,5);
        expect_idle();
        if (target.write_bytes != before_writes+8) $fatal(1,"unsolicited retry");
        command(1,8'ha8,4,0);
        if (target.write_bytes != before_writes+12) $fatal(1,"write replayed");
        command(0,8'ha0,8,0);
        for (i=0; i<8; i=i+1) expect_byte(i,8'hc0+i);
        command(0,8'ha8,4,0);
        for (i=0; i<4; i=i+1) expect_byte(i,8'hc8+i);
        // Bank 1 / page 10h changes upper memory; lower memory is common.
        payload[0] = 1; payload[1] = 8'h10;
        command(1, 126, 2, 0);
        payload[0] = 8'hbe; command(1, 8'hd0, 1, 0);
        command(0, 8'hd0, 1, 0); expect_byte(0,8'hbe);
        payload[0] = 0; payload[1] = 0; command(1,126,2,0);
        command(0, 8'hd0, 1, 0); expect_byte(0,8'h5d);
        $display("PASS six access forms and CMIS bank/page selection");
        // 20 us bus free at 16 MHz is 320 model clock cycles (3200 ns here).
        if (target.min_bus_free < 3200) $fatal(1,"CMIS bus-free interval %0t",target.min_bus_free);
        command(3,0,1,3); command(0,0,0,3); command(1,0,9,3); command(0,0,256,3);
        present = 0; command(0,0,2,5); command(2,0,1,5); present = 1;
        before_restarts = target.restarts;
        fork
            begin
                wait(target.restarts > before_restarts);
                target.nack_addresses = 1;
            end
            command(0,8'h33,1,1);
        join
        expect_idle();
        target.nack_write_byte = 1;
        payload[0] = 8'h92; payload[1] = 8'hb3;
        command(1, 8'h60, 2, 1);
        target.nack_write_byte = -1;
        command(0,8'h60,2,0); expect_byte(0,8'h92); expect_byte(1,8'h61);
        fork
            begin
                @(negedge scl); stretch = 1;
                repeat (80) @(negedge clk);
                stretch = 0;
            end
            command(0,8'h29,1,0);
        join
        expect_byte(0,8'h29);
        stretch = 1; command(0,8'h22,1,2); stretch = 0;
        repeat(20) @(negedge clk);
        // Competing master asserts SDA while address bit 7 is released high.
        fork
            begin
                @(negedge scl); contend = 1;
                wait(done);
                @(negedge clk); contend = 0;
            end
            command(0,8'h22,1,4);
        join
        repeat(30) @(negedge clk);
        command(0,8'h22,1,0); expect_byte(0,8'h22);
        $display("PASS invalid commands, address/data NACK, stretch, timeout, arbitration and recovery");
        test_passed = 1;
        $finish;
    end
    initial begin #5_000_000; $fatal(1,"I2C suite timeout op=%0d len=%0d",op,length); end
endmodule
