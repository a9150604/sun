module osfp_uart_top #(parameter integer CLK_HZ=50000000) (
    input wire clk, board_reset_n, uart_rx, output wire uart_tx,
    inout wire [63:0] scl, sda
);
    wire run_n;
    osfp_reset_sync reset_release(.clk(clk),.async_reset_n(board_reset_n),.reset_n(run_n));
    osfp_soc #(.CLK_HZ(CLK_HZ)) fabric(
        .clk(clk),.rst(!run_n),.uart_rx(uart_rx),.uart_tx(uart_tx),.cpu_trap(),
        .scl(scl),.sda(sda),.host_valid(1'b0),.host_write(1'b0),
        .host_addr(21'd0),.host_wdata(32'd0),.host_wstrb(4'd0),.host_ready(),.host_rdata()
    );
endmodule
