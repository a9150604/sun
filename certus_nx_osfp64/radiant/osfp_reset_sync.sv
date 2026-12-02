// Board reset asserts regardless of clock state. Release on a local edge.
module osfp_reset_sync(input wire clk, async_reset_n, output wire reset_n);
    (* ASYNC_REG="TRUE" *) logic [2:0] sync;
    always_ff @(posedge clk or negedge async_reset_n)
        if (!async_reset_n) sync<=3'b000;
        else sync<={sync[1:0],1'b1};
    assign reset_n=sync[2];
endmodule
