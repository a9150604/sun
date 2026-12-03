// Eight simultaneously active buses, tested at the real 50 MHz service rate.
`timescale 1ns/1ps
module tb_i2c_groups;
    bit test_passed = 0;
    localparam P = 8;
    logic clk = 0, rst_n = 0;
    always #10 clk = ~clk;
    logic [P-1:0] start = 0;
    logic [2*P-1:0] op;
    logic [8*P-1:0] reg_addr;
    logic [9*P-1:0] length;
    wire [8*P-1:0] tx_index, rx_index, rx_data;
    logic [8*P-1:0] tx_data;
    wire [P-1:0] rx_valid, busy, done, scl_low, sda_low;
    wire [3*P-1:0] error;
    logic [P-1:0] hold_clock = 0;
    tri1 [P-1:0] scl, sda;

    osfp_i2c_array #(.PORTS(P), .CLK_HZ(50_000_000), .I2C_HZ(400_000),
                     .TIMEOUT_CYCLES(40_000)) dut(.scl_i(scl), .sda_i(sda), .*);
    logic [7:0] payload_xor = 0;
    integer cycle = 0;
    always @(posedge clk) cycle <= cycle + 1;
    logic [P-1:0] completed = 0;
    logic [P-1:0] expected_timeout = 0;
    logic [7:0] captures [0:P-1][0:15];
    integer received [0:P-1];
    function automatic [7:0] pattern(input integer port, input integer index);
        pattern = 8'hac ^ port ^ (index*5);
    endfunction
    for (genvar g=0; g<P; g=g+1) begin : port
        assign scl[g] = (scl_low[g] || hold_clock[g]) ? 1'b0 : 1'bz;
        assign sda[g] = sda_low[g] ? 1'b0 : 1'bz;
        cmis_target #(.PORT_ID(g)) target(.scl(scl[g]),.sda(sda[g]),.present(1'b1));
        // One update per eight clocks plus registered response, as for a
        // shared staging RAM. Every payload byte tests this prefetch latency.
        reg [7:0] prefetched;
        always @(posedge clk) begin
            if (cycle%P == g) prefetched <= pattern(g,tx_index[8*g+:8]) ^ payload_xor;
            tx_data[8*g+:8] <= prefetched;
            if (rx_valid[g]) begin
                if (rx_index[8*g+:8] !== received[g][7:0])
                    $fatal(1,"lane %0d unexpected rx_index",g);
                captures[g][received[g]] = rx_data[8*g+:8];
                received[g] = received[g]+1;
            end
            if (done[g]) begin
                if (error[3*g+:3] !== (expected_timeout[g] ? 3'd2 : 3'd0))
                    $fatal(1,"lane %0d unexpected error %0d", g,error[3*g+:3]);
                completed[g] = 1;
            end
        end
        time fell, rose;
        always @(negedge scl[g]) if (rst_n && !hold_clock[g]) begin
            if (rose != 0 && $time-rose < 600)
                $fatal(1,"lane %0d: SCL high shorter than 600 ns",g);
            fell = $time;
        end
        always @(posedge scl[g]) if (rst_n) begin
            if (fell != 0 && $time-fell < 1300)
                $fatal(1,"lane %0d: SCL low shorter than 1.3 us",g);
            rose = $time;
        end
    end
    task automatic launch(input [1:0] mode, input integer count);
        integer i;
        begin
            @(negedge clk);
            completed = 0;
            for (i=0; i<P; i=i+1) begin
                op[2*i+:2] = mode;
                reg_addr[8*i+:8] = 8'h20+i;
                length[9*i+:9] = count;
                received[i] = 0;
            end
            start = '1;
            @(negedge clk);
            start = 0;
            op = '1; reg_addr = '1; length = 0;
        end
    endtask
    initial begin
        repeat(6) @(negedge clk);
        rst_n = 1;
        expected_timeout[7] = 1;
        hold_clock[7] = 1;
        launch(0, 3);
        wait (&completed[6:0]);
        if (completed[7] || !busy[7]) $fatal(1,"clock hold did not isolate lane 7");
        for (integer i=0; i<7; i=i+1)
            for (integer j=0; j<3; j=j+1)
                if (captures[i][j] !== (8'h20+i+j ^ (i*3))) $fatal(1,"descriptor mix-up");
        wait (&completed);
        if (received[7] != 0) $fatal(1,"unexpected bytes on held port");
        hold_clock[7] = 0;
        expected_timeout = 0;
        launch(1, 8);
        wait (&completed);
        launch(0, 8);
        wait (&completed);
        for (integer i=0; i<P; i=i+1) begin
            if (received[i] != 8) $fatal(1,"lane %0d missing bytes",i);
            for (integer j=0; j<8; j=j+1)
                if (captures[i][j] !== pattern(i,j))
                    $fatal(1,"lane %0d index %0d data mismatch",i,j);
        end
        // Submit a different length to each lane. Even lanes read the first
        // payload as odd lanes overwrite a prefix with the second payload.
        @(negedge clk);
        payload_xor = 8'h73;
        completed = 0;
        for (integer i=0; i<P; i=i+1) begin
            op[2*i+:2] = i%2;
            reg_addr[8*i+:8] = 8'h20+i;
            length[9*i+:9] = i+1;
            received[i] = 0;
        end
        start = '1;
        @(negedge clk);
        start = 0;
        op = '1; reg_addr = '1; length = 0;
        wait (&completed);
        for (integer i=0; i<P; i=i+2) begin
            if (received[i] != i+1) $fatal(1,"mixed lane %0d length",i);
            for (integer j=0; j<i+1; j=j+1)
                if (captures[i][j] !== pattern(i,j)) $fatal(1,"mixed lane payload");
        end
        launch(0, 8);
        wait (&completed);
        for (integer i=0; i<P; i=i+1)
            for (integer j=0; j<8; j=j+1)
                if (captures[i][j] !== (pattern(i,j) ^
                        (i%2 == 1 && j<i+1 ? 8'h73 : 8'h00)))
                    $fatal(1,"mixed write lane %0d offset %0d",i,j);
        $display("PASS eight concurrent contexts, queued descriptors, 400 kHz timing limits, independent timeout, staging prefetch");
        test_passed = 1;
        $finish;
    end
    initial begin #5_000_000; $fatal(1,"8-lane timeout"); end
endmodule
