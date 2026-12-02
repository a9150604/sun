// One group shares two synchronous word memories across independent I2C ports.
// Engine byte service is time-slotted. The bus side and engine side are distinct
// RAM ports, so a DMA stream does not stall collection of I2C bytes.
module osfp_buffers #(
    parameter integer PORTS = 8, CACHE_BYTES = 128, FG_BYTES = 128
) (
    input wire clk, rst,
    input wire host_valid, host_write, host_cache,
    input wire [2:0] host_port,
    input wire [7:0] host_byte,
    input wire [3:0] host_wstrb,
    input wire [31:0] host_wdata,
    output wire host_ready,
    output logic [31:0] host_rdata,
    input wire host_bank, host_locked,
    input wire [8:0] host_len,
    input wire [2:0] slot,
    input wire rx_we, rx_cache, rx_bank,
    input wire [7:0] rx_offset, rx_byte, tx_index,
    output wire [PORTS*8-1:0] tx_prefetch
);
    // Padding each per-port segment to a power of two makes row addressing
    // wiring-only even when the requested capacity is not a power of two.
    localparam integer PORT_BITS = PORTS <= 1 ? 0 : $clog2(PORTS);
    localparam integer C_BITS = CACHE_BYTES <= 4 ? 0 : $clog2((CACHE_BYTES+3)/4);
    localparam integer F_BITS = FG_BYTES <= 4 ? 0 : $clog2((FG_BYTES+3)/4);
    localparam integer C_ADDR = PORT_BITS + 1 + C_BITS;
    localparam integer F_ADDR = PORT_BITS + F_BITS;
    localparam integer F_WIDTH = F_ADDR == 0 ? 1 : F_ADDR;
    (* ram_style = "block" *) logic [31:0] cache [0:(1<<C_ADDR)-1];
    (* ram_style = "block", no_rw_check *) logic [31:0] staging [0:(1<<F_ADDR)-1];

    logic tag_valid, tag_cache, tag_bank;
    logic [2:0] tag_port;
    logic [7:0] tag_byte;
    wire masked = !host_cache && host_locked;
    wire hit = tag_valid && tag_cache == host_cache && tag_port == host_port &&
               tag_byte == host_byte && (!host_cache || tag_bank == host_bank);
    assign host_ready = host_valid && (host_write || masked || hit);
    wire host_read = host_valid && !host_write && !masked;
    // After the first miss the next word can be fetched on the acceptance
    // edge. If the bus master changes address arbitrarily, just refill the tag.
    wire [7:0] fetch_byte = host_read && hit ? host_byte + 8'd4 : host_byte;
    wire [C_ADDR-1:0] cache_haddr =
        ({host_port, host_bank} << C_BITS) | ((fetch_byte >> 2) & ((1<<C_BITS)-1));
    wire [C_ADDR-1:0] cache_eaddr =
        ({slot, rx_bank} << C_BITS) | ((rx_offset >> 2) & ((1<<C_BITS)-1));
    wire [F_WIDTH-1:0] fg_haddr =
        (host_port << F_BITS) | ((fetch_byte >> 2) & ((1<<F_BITS)-1));
    wire store_rx = rx_we && !rx_cache;
    wire [7:0] fg_engine_byte = store_rx ? rx_offset : tx_index;
    wire [F_WIDTH-1:0] fg_eaddr =
        (slot << F_BITS) | ((fg_engine_byte >> 2) & ((1<<F_BITS)-1));
    wire [6:0] host_word = {1'b0, host_byte[7:2]};
    wire [8:0] visible_len = host_cache ? host_len : 9'(FG_BYTES);
    wire full_word = host_word < visible_len[8:2];
    wire partial_word = host_word == visible_len[8:2];
    wire fg_host_write = host_valid && host_write && !host_cache && !masked;
    logic [31:0] cache_q, staging_q, engine_q;

    always_ff @(posedge clk) begin
        if (rst) tag_valid <= 1'b0;
        else begin
            tag_valid <= host_read;
            tag_port <= host_port;
            tag_cache <= host_cache;
            tag_byte <= fetch_byte;
            tag_bank <= host_bank;
        end
    end

    // Four byte enables preserve untouched staging bytes and allow the
    // engine to fill the inactive image one I2C byte at a time.
    always @(posedge clk) begin
        if (host_read && host_cache) cache_q <= cache[cache_haddr];
        for (integer lane=0; lane<4; lane=lane+1)
            if (rx_we && rx_cache && rx_offset[1:0] == lane)
                cache[cache_eaddr][lane*8+:8] <= rx_byte;
    end
    always @(posedge clk) begin
        if (host_read && !host_cache) staging_q <= staging[fg_haddr];
        for (integer lane=0; lane<4; lane=lane+1)
            if (fg_host_write && host_wstrb[lane] && (host_word < FG_BYTES/4 || (host_word == FG_BYTES/4 && lane < FG_BYTES%4)))
                staging[fg_haddr][lane*8+:8] <= host_wdata[lane*8+:8];
    end
    always @(posedge clk) begin
        if (!store_rx) engine_q <= staging[fg_eaddr];
        for (integer lane=0; lane<4; lane=lane+1)
            if (store_rx && rx_offset[1:0] == lane)
                staging[fg_eaddr][lane*8+:8] <= rx_byte;
    end

    logic [2:0] read_slot;
    logic [1:0] read_lane;
    logic fetched;
    always_ff @(posedge clk) begin
        fetched <= !rst && !store_rx;
        read_slot <= slot;
        read_lane <= tx_index[1:0];
    end
    for (genvar i=0; i<PORTS; i=i+1) begin : g_prefetch
        logic [7:0] tx;
        always_ff @(posedge clk)
            if (fetched && read_slot == i) tx <= engine_q[read_lane*8+:8];
        assign tx_prefetch[i*8+:8] = tx;
    end

    always_comb begin
        host_rdata = 0;
        for (integer lane=0; lane<4; lane=lane+1) begin
            if (!masked && (full_word || (partial_word && lane < visible_len[1:0])))
                host_rdata[lane*8+:8] = host_cache ? cache_q[lane*8+:8] : staging_q[lane*8+:8];
        end
    end
endmodule
