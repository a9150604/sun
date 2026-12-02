`timescale 1ns/1ps
// CPU native memory bus and one synchronous host request port. The host holds
// all request signals stable through the rising edge with valid && ready.
module osfp_soc #(
    parameter integer CLK_HZ=50000000, BAUD=115200, I2C_HZ=400000,
    parameter integer PORTS=64, CACHE_BYTES=128, FG_BYTES=128,
    parameter FIRMWARE_HEX="firmware/firmware.hex"
) (
    input wire clk, rst, uart_rx,
    output wire uart_tx, cpu_trap,
    inout wire [PORTS-1:0] scl, sda,
    input wire host_valid, host_write,
    input wire [20:0] host_addr,
    input wire [31:0] host_wdata,
    input wire [3:0] host_wstrb,
    output wire host_ready,
    output wire [31:0] host_rdata
);
    wire cv;
    wire [31:0] ca, cw;
    wire [3:0] cs;
    wire cr;
    wire [31:0] cd;
    picorv32 #(.PROGADDR_RESET(0), .STACKADDR(32'h4000),
               .ENABLE_COUNTERS(1), .ENABLE_IRQ(0), .COMPRESSED_ISA(0))
    cpu (.clk(clk), .resetn(!rst), .trap(cpu_trap), .mem_valid(cv),
         .mem_addr(ca), .mem_wdata(cw), .mem_wstrb(cs), .mem_ready(cr),
         .mem_rdata(cd), .pcpi_wr(1'b0), .pcpi_rd(32'b0),
         .pcpi_wait(1'b0), .pcpi_ready(1'b0), .irq(32'b0));

    wire ram_sel = ca[31:14] == 0;
    wire uart_sel = ca[31:4] == 28'h0100000;
    wire bank_sel = ca[31:20] == 12'h020;
    wire mail_sel = ca[31:14] == (32'h03000000 >> 14);
    wire cpu_write = |cs;
    reg [31:0] ram [0:4095];
    initial $readmemh(FIRMWARE_HEX,ram);
    reg ram_ack;
    reg [31:0] ram_data;
    always @(posedge clk) begin
        ram_ack <= !rst && cv && ram_sel && !ram_ack;
        if (!rst && cv && ram_sel && !ram_ack) begin
            ram_data <= ram[ca[13:2]];
            for (integer lane=0; lane<4; lane=lane+1)
                if (cs[lane]) ram[ca[13:2]][8*lane+:8] <= cw[8*lane+:8];
        end
    end

    wire tx_ready, rx_valid, rx_overflow;
    wire [7:0] rx_data;
    wire uart_access = cv && uart_sel && ca[3:2]==1;
    osfp_uart #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) console (
        .clk(clk), .rst(rst), .uart_rx(uart_rx), .uart_tx(uart_tx),
        .tx_data(cw[7:0]), .push(uart_access && cs[0] && tx_ready),
        .pop(uart_access && !cpu_write), .rx_data(rx_data),
        .rx_valid(rx_valid), .tx_ready(tx_ready), .overflow(rx_overflow)
    );
    wire [31:0] uart_data = ca[3:2]==0 ? {29'd0,rx_overflow,tx_ready,rx_valid}
                           : ca[3:2]==1 ? {24'd0,rx_data}
                           : ca[3:2]==2 ? CLK_HZ : 32'd0;

    // Round-robin only on contention. Back-to-back host bank words can
    // complete on successive clocks while the CPU executes from local RAM.
    // The native DMA port can read the bank and fill foreground payloads.
    // Commands and cache publication are CPU writes only. Keep this check at
    // the arbiter as well as the AXI decoder so other bus masters using the
    // native interface cannot bypass firmware by issuing CSR writes.
    wire host_staging = host_addr[19:14] == 6'd1;
    wire host_uart_scratch = host_addr[19:12] == 8'h08 && host_addr[5:3] == 3'b101;
    wire host_bank = host_valid && !host_addr[20] && !host_uart_scratch &&
                     (!host_write || host_staging);
    wire cpu_bank = cv && bank_sel;
    reg last_bank_host, bank_stalled, held_bank_host;
    // A synchronous cache miss can require an extra cycle. Do not switch
    // owners during that wait. PERST can cancel a host request mid-stall.
    wire hold_bank = bank_stalled && (held_bank_host ? host_bank : cpu_bank);
    wire grant_bank_host = hold_bank ? held_bank_host :
                           host_bank && (!cpu_bank || !last_bank_host);
    wire bank_ready;
    wire [31:0] bank_data;
    osfp_bank #(.PORTS(PORTS), .CLK_HZ(CLK_HZ), .I2C_HZ(I2C_HZ),
                .CACHE_BYTES(CACHE_BYTES), .FG_BYTES(FG_BYTES)) channels (
        .clk(clk), .rst(rst), .valid(!rst && (host_bank || cpu_bank)),
        .write(grant_bank_host ? host_write : cpu_write),
        .addr(grant_bank_host ? host_addr[19:0] : ca[19:0]),
        .wdata(grant_bank_host ? host_wdata : cw),
        .wstrb(grant_bank_host ? host_wstrb : cs),
        .ready(bank_ready), .rdata(bank_data), .scl(scl), .sda(sda)
    );
    always @(posedge clk) begin
        if (rst) begin
            last_bank_host <= 0;
            bank_stalled <= 0;
            held_bank_host <= 0;
        end else begin
            bank_stalled <= (host_bank || cpu_bank) && !bank_ready;
            held_bank_host <= grant_bank_host;
            if ((host_bank || cpu_bank) && bank_ready)
                last_bank_host <= grant_bank_host;
        end
    end

    // A single synchronous RAM port provides well-defined cross-master
    // ordering. Independent byte enables retain packed descriptor fields.
    wire host_mail = host_valid && host_addr[20:14]==7'h40;
    wire cpu_mail = cv && mail_sel;
    reg mail_pending, mail_owner_host, last_mail_host, magic_valid;
    wire grant_mail_host = host_mail && (!cpu_mail || !last_mail_host);
    wire [11:0] mail_idx = grant_mail_host ? host_addr[13:2] : ca[13:2];
    wire [31:0] mail_wdata = grant_mail_host ? host_wdata : cw;
    wire [3:0] mail_we = grant_mail_host ? (host_write ? host_wstrb : 4'b0) : cs;
    reg [31:0] mailbox [0:4095];
    reg [31:0] mail_q;
    reg hide_magic;
    always @(posedge clk) begin
        if (rst) begin
            mail_pending <= 0;
            last_mail_host <= 0;
            magic_valid <= 0;
            mail_owner_host <= 0;
            hide_magic <= 0;
        end else if (mail_pending) mail_pending <= 0;
        else if (host_mail || cpu_mail) begin
            mail_owner_host <= grant_mail_host;
            last_mail_host <= grant_mail_host;
            mail_pending <= 1;
            mail_q <= mailbox[mail_idx];
            hide_magic <= (mail_idx == 12'h3ff && !magic_valid);
            if (!grant_mail_host && mail_idx==12'h3ff && &mail_we)
                magic_valid <= 1;
            for (integer lane=0; lane<4; lane=lane+1)
                if (mail_we[lane]) mailbox[mail_idx][8*lane+:8] <= mail_wdata[8*lane+:8];
        end
    end
    wire [31:0] mail_data = hide_magic ? 32'd0 : mail_q;
    assign host_ready = !rst && (host_bank ? grant_bank_host && bank_ready :
                         host_mail ? mail_pending && mail_owner_host : host_valid);
    assign host_rdata = host_bank ? bank_data : host_mail ? mail_data : 32'd0;
    assign cr = cv && !rst && (ram_sel ? ram_ack :
                bank_sel ? (!grant_bank_host && bank_ready) :
                mail_sel ? (mail_pending && !mail_owner_host) :
                uart_access && cs[0] ? tx_ready : 1'b1);
    assign cd = ram_sel ? ram_data : bank_sel ? bank_data :
                mail_sel ? mail_data : uart_sel ? uart_data : 32'd0;
endmodule
