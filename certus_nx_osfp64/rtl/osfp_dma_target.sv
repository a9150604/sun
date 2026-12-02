// Local AXI4-MM target for the Gen2 x1 m0_dma_axi interface. Each accepted
// address reserves one INCR burst. AW, W and AR can arrive independently.
module osfp_dma_target #(parameter integer ID_BITS=3) (
    input wire clk, rst,
    input wire [ID_BITS-1:0] awid, arid,
    input wire [63:0] awaddr, araddr,
    input wire [7:0] awlen, arlen,
    input wire [2:0] awsize, arsize,
    input wire [1:0] awburst, arburst,
    input wire awvalid, arvalid,
    output wire awready, arready,
    input wire [31:0] wdata,
    input wire [3:0] wstrb,
    input wire wlast, wvalid,
    output wire wready,
    output logic [ID_BITS-1:0] bid,
    output logic [1:0] bresp,
    output logic bvalid,
    input wire bready,
    output wire [ID_BITS-1:0] rid,
    output wire [31:0] rdata,
    output wire [1:0] rresp,
    output wire rlast, rvalid,
    input wire rready,
    output wire host_valid, host_write,
    output wire [20:0] host_addr,
    output wire [31:0] host_wdata,
    output wire [3:0] host_wstrb,
    input wire host_ready,
    input wire [31:0] host_rdata
);
    localparam [1:0] OKAY=0, SLVERR=2, DECERR=3;
    // The compact aliases expose the whole application inside the 64 KiB
    // local aperture used by the v3.0-era host example. Keep full address
    // validation before truncation so high, unmapped addresses cannot alias.
    function automatic [63:0] native_address(input [63:0] address);
        if (address[63:12] == 'h9)
            native_address = {52'h12, address[11:0]};
        else if (address[63:13] == 'h5)
            native_address = {51'h8, address[12:0]};
        else if (address[63:14] == 'h3)
            native_address = {50'h40, address[13:0]};
        else native_address = address;
    endfunction
    wire [63:0] native_aw = native_address(awaddr);
    wire [63:0] native_ar = native_address(araddr);
    function automatic [1:0] check_access(
        input [63:0] addr, input [7:0] len, input [2:0] size,
        input [1:0] burst, input wr
    );
        logic [12:0] last_word;
        logic mapped;
        begin
            last_word = {1'b0,addr[11:0]} + {3'd0,len,2'b00};
            // All regions are page aligned except the metadata aliases.
            mapped = (addr[20:0] >= 21'h004000 && addr[20:0] < 21'h008000) ||
                     (addr[20:0] >= 21'h100000 && addr[20:0] < 21'h104000);
            if (!wr)
                mapped = mapped || addr[20:0] < 21'h009000 ||
                         (addr[20:0] >= 21'h010000 && addr[20:0] < 21'h012000) ||
                         (addr[20:12]==9'h012 && last_word<13'h200);
            if (addr[63:21]!=0 || !mapped)
                check_access=DECERR;
            else if (addr[1:0]!=0 || size!=2 || burst!=1 || last_word[12])
                check_access=SLVERR;
            else
                check_access=OKAY;
        end
    endfunction

    logic wr_active, rd_active, prefer_read, stalled, held_write;
    logic [20:0] wr_addr, rd_addr;
    logic [7:0] wr_left, rd_left;
    logic [1:0] wr_status, rd_status;
    logic [ID_BITS-1:0] wr_id, rd_id;

    // Two slots isolate WREADY and RVALID from combinational AXI inputs.
    logic [36:0] wfifo[0:1];
    logic [ID_BITS+34:0] rfifo[0:1];
    logic whead, wtail, rhead, rtail;
    logic [1:0] wcount, rcount;
    assign awready=!rst && !wr_active && !bvalid;
    assign arready=!rst && !rd_active;
    assign wready=!rst && wcount!=2;
    assign rvalid=!rst && rcount!=0;
    assign {rid,rresp,rlast,rdata}=rfifo[rhead];
    wire buffered_last;
    assign buffered_last=wfifo[whead][36];

    wire wr_waiting=wr_active && wcount!=0;
    wire rd_waiting=rd_active && rcount!=2;
    wire choose_write=stalled ? held_write : wr_waiting && (!rd_waiting || !prefer_read);
    wire operation=wr_waiting || rd_waiting;
    assign host_write=choose_write;
    assign {host_wstrb,host_wdata}=choose_write ? wfifo[whead][35:0] : 36'd0;
    assign host_addr=choose_write ? wr_addr : rd_addr;
    wire [1:0] status=choose_write ? wr_status : rd_status;
    assign host_valid=!rst && operation && status==OKAY;
    wire advance=!rst && operation && (status!=OKAY || host_ready);
    wire pop_w=advance && choose_write;
    wire push_r=advance && !choose_write;
    wire push_w=wvalid && wready;
    wire pop_r=rvalid && rready;

    always_ff @(posedge clk) begin
        if (rst) begin
            wr_active<=0; rd_active<=0; stalled<=0; held_write<=0; prefer_read<=0;
            whead<=0; wtail<=0; rhead<=0; rtail<=0; wcount<=0; rcount<=0;
            bvalid<=0; bid<=0; bresp<=OKAY;
        end else begin
            if (awvalid && awready) begin
                wr_active<=1; wr_addr<=native_aw[20:0]; wr_id<=awid; wr_left<=awlen;
                wr_status<=check_access(native_aw,awlen,awsize,awburst,1'b1);
            end
            if (arvalid && arready) begin
                rd_active<=1; rd_addr<=native_ar[20:0]; rd_id<=arid; rd_left<=arlen;
                rd_status<=check_access(native_ar,arlen,arsize,arburst,1'b0);
            end
            stalled<=host_valid && !host_ready;
            held_write<=choose_write;
            if (advance) prefer_read<=choose_write;
            if (bready) bvalid<=0;
            if (push_w) begin
                wfifo[wtail]<={wlast,wstrb,wdata};
                wtail<=!wtail;
            end
            if (pop_w) begin
                whead<=!whead;
                wr_addr<=wr_addr+4;
                wr_left<=wr_left-1'b1;
                if (buffered_last != (wr_left==0) && wr_status==OKAY)
                    wr_status<=SLVERR;
                if (wr_left==0) begin
                    wr_active<=0; bid<=wr_id; bvalid<=1;
                    bresp<=wr_status==OKAY && !buffered_last ? SLVERR : wr_status;
                end
            end
            if (push_r) begin
                rfifo[rtail]<={rd_id,rd_status,(rd_left==0),rd_status==OKAY ? host_rdata : 32'd0};
                rtail<=!rtail;
                rd_addr<=rd_addr+4;
                rd_left<=rd_left-1'b1;
                if (rd_left==0) rd_active<=0;
            end
            if (pop_r) rhead<=!rhead;
            wcount<=wcount+{1'b0,push_w}-{1'b0,pop_w};
            rcount<=rcount+{1'b0,push_r}-{1'b0,pop_r};
        end
    end
endmodule
