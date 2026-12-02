// Word-addressed MMIO values use little-endian byte lanes. addr is a BYTE offset.
// The caller samples ready and rdata on the rising edge with valid asserted.
module osfp_bank #(
    parameter integer PORTS = 64,
    parameter integer CACHE_BYTES = 128,
    parameter integer FG_BYTES = 128,
    parameter integer CLK_HZ = 50_000_000,
    parameter integer I2C_HZ = 400_000,
    parameter integer TIMEOUT_CYCLES = CLK_HZ/40,
    parameter integer POLL_TOP = 127
) (
    input wire clk, rst, valid, write,
    input wire [19:0] addr,
    input wire [31:0] wdata,
    input wire [3:0] wstrb,
    output wire ready,
    output logic [31:0] rdata,
    inout wire [PORTS-1:0] scl, sda
);
    localparam [2:0] NONE=0, CACHE=1, BUFFER=2, CSR=3, SEQ_ALIAS=4, META_ALIAS=5;
    logic [2:0] region;
    logic [5:0] port_id;
    logic [7:0] local_addr;
    logic writable;
    // synthesis translate_off
    initial begin
        if (PORTS < 1 || PORTS > 64 || CACHE_BYTES < 1 || CACHE_BYTES > 256 ||
            FG_BYTES < 1 || FG_BYTES > 256 || POLL_TOP < 0 || POLL_TOP > 255)
            $fatal(1,"osfp_bank parameters exceed the implemented address windows");
    end
    // synthesis translate_on
    localparam integer GROUPS = (PORTS+7)/8;
    wire [31:0] group_data [0:GROUPS-1];
    wire [GROUPS-1:0] group_ready;
    wire aligned = addr[1:0] == 0 && port_id < PORTS;
    always_comb begin
        region = NONE;
        port_id = addr[13:8];
        local_addr = addr[7:0];
        writable = 1'b0;
        if (addr[19:14] == 0) begin
            region = CACHE;
        end else if (addr[19:14] == 1) begin
            region = BUFFER;
            writable = 1'b1;
        end else if (addr[19:12] == 8'h08) begin
            region = CSR;
            port_id = addr[11:6];
            local_addr = {2'b0,addr[5:0]};
            writable = 1'b1;
        end else if (addr[19:13] == 7'h08) begin
            region = CACHE; // contiguous 8 KiB low-page image
            port_id = addr[12:7];
            local_addr = {1'b0,addr[6:0]};
        end else if (addr[19:8] == 12'h120 || addr[19:8] == 12'h121) begin
            region = addr[8] ? META_ALIAS : SEQ_ALIAS;
            port_id = addr[7:2];
        end
    end
    assign ready = aligned ? group_ready[port_id[5:3]] : 1'b1;
    always_comb rdata = aligned ? group_data[port_id[5:3]] : 32'b0;
    for (genvar g=0; g<GROUPS; g=g+1) begin : g_group
        localparam integer LANES = (PORTS-8*g)>8 ? 8 : PORTS-8*g;
        localparam [2:0] GROUP_ID = g;
        wire selected = valid && aligned && port_id[5:3] == GROUP_ID;
        osfp_group #(.PORTS(LANES), .CACHE_BYTES(CACHE_BYTES), .FG_BYTES(FG_BYTES),
                     .CLK_HZ(CLK_HZ), .I2C_HZ(I2C_HZ), .POLL_TOP(POLL_TOP),
                     .TIMEOUT_CYCLES(TIMEOUT_CYCLES)) group_core (
            .clk(clk), .rst(rst), .valid(selected), .write(write),
            .writable(writable), .region(region), .addr(local_addr),
            .host_port(port_id[2:0]), .wstrb(wstrb), .wdata(wdata),
            .ready(group_ready[g]), .rdata(group_data[g]),
            .scl(scl[8*g+:LANES]), .sda(sda[8*g+:LANES])
        );
    end
endmodule

// One CMD write launches at most one addressed wire transaction. The time
// slot multiplexes register-file and EBR ports across the independent buses.
// Firmware chooses every descriptor and the moment each snapshot is published.
module osfp_group #(
    parameter integer PORTS=8, CACHE_BYTES=128, FG_BYTES=128, CLK_HZ=50_000_000,
                      I2C_HZ=400_000, TIMEOUT_CYCLES=CLK_HZ/40, POLL_TOP=127
) (
    input wire clk, rst, valid, write, writable,
    input wire [2:0] region, host_port,
    input wire [7:0] addr,
    input wire [3:0] wstrb,
    input wire [31:0] wdata,
    output wire ready,
    output logic [31:0] rdata,
    inout wire [PORTS-1:0] scl, sda
);
    localparam [2:0] CACHE=1, BUFFER=2, CSR=3, SEQ_ALIAS=4, META_ALIAS=5;
    localparam [8:0] DEFAULT_LEN=(CACHE_BYTES>POLL_TOP+1)?POLL_TOP+1:CACHE_BYTES;
    localparam [17:0] DEFAULT_CFG={1'b0,DEFAULT_LEN,8'd0};
    logic [2:0] slot;
    always_ff @(posedge clk)
        if (rst || slot == PORTS-1) slot <= 0;
        else slot <= slot + 1'b1;

    // CPU-visible software settings never start an I2C transfer. The live
    // descriptor is copied on CMD so subsequent MMIO writes cannot alter it.
    logic [17:0] cfg_mem [0:PORTS-1];
    logic [31:0] desc_mem [0:PORTS-1], request_mem [0:PORTS-1];
    logic [PORTS-1:0] cfg_written, desc_written, issued, retired, submitted;
    logic [PORTS-1:0] rejected, bad_cfg, shadow_request, scratch_request;
    wire outstanding = issued[host_port] != retired[host_port];
    wire pending = issued[slot] != retired[slot];
    wire [17:0] host_cfg = cfg_written[host_port] ? cfg_mem[host_port] : DEFAULT_CFG;
    wire [31:0] cfg_word = {host_cfg[17],14'd0,host_cfg[16:0]};
    wire [31:0] desc_word = desc_written[host_port] ? desc_mem[host_port] : 0;
    wire [31:0] desc = request_mem[slot];
    wire [7:0] cursor = desc[31:24], length = desc[23:16], reg_addr = desc[15:8];
    wire to_shadow = desc[2];
    wire use_scratch = desc[3];
    wire [1:0] op = desc[1:0];
    wire [8:0] buffer_end = {1'b0,cursor} + {1'b0,length};
    wire valid_desc = length != 0 && length <= 8 && op != 3 &&
                      (use_scratch ? (!to_shadow && cursor == 0) :
                       to_shadow ? (op == 0 && buffer_end <= CACHE_BYTES) :
                       buffer_end <= FG_BYTES);
    wire [31:0] mask = {{8{wstrb[3]}},{8{wstrb[2]}},{8{wstrb[1]}},{8{wstrb[0]}}};
    wire [31:0] cfg_next = (wdata & mask) | (cfg_word & ~mask);
    wire valid_cfg = cfg_next[16:8] != 0 && cfg_next[16:8] <= CACHE_BYTES &&
                     ({2'b0,cfg_next[7:0]}+{1'b0,cfg_next[16:8]}) <= POLL_TOP+1;
    wire csr_wr = valid && writable && write && region == CSR;
    wire submit = csr_wr && addr == 8'h14 && wstrb[0] && wdata[0];
    wire publish = csr_wr && addr == 8'h04;
    wire wr_cfg = csr_wr && addr == 0;

    // Guard explicit publication against unfilled bytes and stale shadow RAM.
    // A successful indexed read at cursor zero begins a fresh contiguous run.
    typedef struct packed {
        logic active;
        logic [3:0] last_error, poll_error;
        logic [23:0] failures;
        logic shadow_epoch;
        logic [7:0] shadow_start;
        logic [8:0] covered;
    } context_t;
    context_t ctx, next_ctx, host_ctx;
    localparam integer CONTEXT_BITS = 1+4+4+24+1+8+9;
    logic [CONTEXT_BITS-1:0] contexts [0:PORTS-1];
    // synthesis translate_off
    initial if ($bits(ctx) != CONTEXT_BITS) $fatal(1,"command context width");
    // synthesis translate_on
    logic [PORTS-1:0] initialized, published;
    logic [48:0] publications [0:PORTS-1]; // sequence, length, start
    wire [48:0] pub = published[host_port] ? publications[host_port] : 49'b0;
    wire [31:0] generation = pub[48:17];
    wire host_bank = generation[0];
    wire slot_bank = published[slot] && publications[slot][17];
    always_comb begin
        ctx = initialized[slot] ? contexts[slot] : '0;
        host_ctx = initialized[host_port] ? contexts[host_port] : '0;
    end
    wire can_publish = !outstanding && (&wstrb) && wdata[31] &&
                       host_ctx.covered != 0 && host_ctx.shadow_epoch == host_bank &&
                       wdata[16:0] == {host_ctx.covered,host_ctx.shadow_start};
    always_ff @(posedge clk) begin
        if (rst) begin
            cfg_written <= 0;
            desc_written <= 0;
            submitted <= 0;
            issued <= 0;
            shadow_request <= 0;
            scratch_request <= 0;
            rejected <= 0;
            bad_cfg <= 0;
            published <= 0;
        end else begin
            if (wr_cfg) begin
                bad_cfg[host_port] <= !valid_cfg;
                if (valid_cfg) begin
                    cfg_written[host_port] <= 1;
                    cfg_mem[host_port] <= {cfg_next[31],cfg_next[16:0]};
                end
            end
            if (csr_wr && addr == 8'h10) begin
                desc_written[host_port] <= 1;
                desc_mem[host_port] <= (wdata & mask) | (desc_word & ~mask);
            end
            if (csr_wr && addr == 8'h18 && wstrb[0] && wdata[2])
                rejected[host_port] <= 0;
            if (submit) begin
                if (outstanding) rejected[host_port] <= 1;
                else begin
                    submitted[host_port] <= 1;
                    issued[host_port] <= !issued[host_port];
                    shadow_request[host_port] <= desc_word[2];
                    scratch_request[host_port] <= desc_word[3];
                    request_mem[host_port] <= desc_word;
                end
            end
            if (publish) begin
                if (can_publish) begin
                    published[host_port] <= 1;
                    publications[host_port] <= {generation+32'd1,wdata[16:0]};
                end else rejected[host_port] <= 1;
            end
        end
    end

    wire [PORTS-1:0] done, rx_valid, scl_low, sda_low;
    wire [PORTS*3-1:0] errors;
    wire [PORTS*8-1:0] rx_indices, rx_bytes, tx_indices, tx_data, staging_data;
    wire [2:0] error = errors[slot*3+:3];
    wire [7:0] rx_index = rx_indices[slot*8+:8];
    wire [7:0] rx_byte = rx_bytes[slot*8+:8];
    logic [PORTS-1:0] held_rx, held_done;
    wire got_rx = held_rx[slot] || rx_valid[slot];
    wire finished = held_done[slot] || done[slot];
    for (genvar i=0; i<PORTS; i=i+1) begin : g_events
        assign scl[i] = scl_low[i] ? 1'b0 : 1'bz;
        assign sda[i] = sda_low[i] ? 1'b0 : 1'bz;
        always_ff @(posedge clk) begin
            if (rst || slot == i) begin
                held_rx[i] <= 0;
                held_done[i] <= 0;
            end else begin
                held_rx[i] <= held_rx[i] || rx_valid[i];
                held_done[i] <= held_done[i] || done[i];
            end
        end
    end
    wire [7:0] byte_offset = cursor + rx_index;
    wire [7:0] rx_address = reg_addr + rx_index;
    wire launch = !ctx.active && pending && valid_desc;
    wire invalid = !ctx.active && pending && !valid_desc;
    wire retire = invalid || (ctx.active && finished);
    wire [3:0] result = invalid ? 4'd3 : {1'b0,error};
    wire extends_shadow = ctx.covered != 0 && ctx.shadow_epoch == slot_bank &&
                          {1'b0,cursor} == ctx.covered &&
                          ({1'b0,ctx.shadow_start}+ctx.covered) == {1'b0,reg_addr};
    always_comb begin
        next_ctx = ctx;
        if (launch) next_ctx.active = 1;
        if (retire) begin
            next_ctx.active = 0;
            next_ctx.last_error = result;
            if (to_shadow) begin
                // The public monitor ABI groups all NACKs under 1. STAT also
                // exposes raw code 5 for firmware's address-holdoff handling.
                next_ctx.poll_error = result == 5 ? 4'd1 : result;
                if (result != 0) begin
                    next_ctx.covered = 0;
                    if (!(&ctx.failures)) next_ctx.failures = ctx.failures + 1'b1;
                end else if (cursor == 0) begin
                    next_ctx.shadow_epoch = slot_bank;
                    next_ctx.shadow_start = reg_addr;
                    next_ctx.covered = {1'b0,length};
                end else if (extends_shadow) begin
                    next_ctx.covered = buffer_end;
                end else begin
                    next_ctx.covered = 0;
                end
            end
        end
    end
    always_ff @(posedge clk) begin
        if (rst) begin
            initialized <= 0;
            retired <= 0;
        end else begin
            initialized[slot] <= 1;
            contexts[slot] <= next_ctx;
            if (retire) retired[slot] <= issued[slot];
        end
    end

    wire [PORTS-1:0] starts;
    for (genvar m=0;m<PORTS;m=m+1)
        assign starts[m] = launch && slot == m;
    osfp_i2c_array #(.PORTS(PORTS), .CLK_HZ(CLK_HZ), .I2C_HZ(I2C_HZ),
                     .TIMEOUT_CYCLES(TIMEOUT_CYCLES)) masters (
        .clk(clk), .rst_n(!rst), .start(starts), .op({PORTS{op}}),
        .reg_addr({PORTS{reg_addr}}), .length({PORTS{1'b0,length}}),
        .tx_index(tx_indices), .tx_data(tx_data), .rx_valid(rx_valid),
        .rx_index(rx_indices), .rx_data(rx_bytes), .busy(), .done(done),
        .error(errors), .scl_i(scl), .sda_i(sda), .scl_low(scl_low), .sda_low(sda_low)
    );

    wire memory_region = region == CACHE || region == BUFFER;
    wire buffer_ready;
    wire [31:0] buffer_data;
    wire [8:0] cache_len = pub[16:8];
    wire [7:0] tx_byte_addr = cursor + tx_indices[slot*8+:8];
    // UART and DMA must not share payload bytes, including while a DMA
    // command is only queued in its mailbox. Firmware serializes use of
    // these two CPU scratch words across members of the group. Their CSR
    // addresses are aliases; each DMA staging area is still per-port.
    logic [63:0] scratch;
    wire scratch_store = csr_wr && (addr == 8'h28 || addr == 8'h2c);
    for (genvar b=0;b<8;b=b+1) begin : g_scratch_byte
        always_ff @(posedge clk) begin
            if (rst)
                scratch[b*8+:8] <= 0;
            else if (got_rx && use_scratch && rx_index == b)
                scratch[b*8+:8] <= rx_byte;
            else if (scratch_store && addr[2] == b/4 && wstrb[b%4])
                scratch[b*8+:8] <= wdata[(b%4)*8+:8];
        end
    end
    for (genvar p=0;p<PORTS;p=p+1) begin : g_tx_route
        wire [2:0] index = tx_indices[p*8+:3];
        assign tx_data[p*8+:8] = scratch_request[p] ? scratch[index*8+:8] :
                                                      staging_data[p*8+:8];
    end
    wire staging_locked = outstanding && !shadow_request[host_port] && !scratch_request[host_port];
    osfp_buffers #(.PORTS(PORTS), .CACHE_BYTES(CACHE_BYTES), .FG_BYTES(FG_BYTES)) buffers (
        .clk(clk), .rst(rst), .host_valid(valid && memory_region), .host_write(write),
        .host_cache(region == CACHE), .host_port(host_port), .host_byte(addr),
        .host_wstrb(wstrb), .host_wdata(wdata), .host_ready(buffer_ready),
        .host_rdata(buffer_data), .host_bank(host_bank), .host_locked(staging_locked),
        .host_len(cache_len), .slot(slot), .rx_we(got_rx && !use_scratch),
        .rx_cache(to_shadow), .rx_bank(!slot_bank), .rx_offset(byte_offset), .rx_byte(rx_byte),
        .tx_index(tx_byte_addr), .tx_prefetch(staging_data)
    );
    assign ready = !memory_region || buffer_ready;

    // OIF-CMIS-05.3 Table 8-9: accumulate observed bits independently of
    // publishing a complete image. New events win over simultaneous W1C.
    logic [47:0] sticky [0:PORTS-1];
    wire [47:0] clear_mask = addr == 8'h20 ? {16'd0,wdata & mask} :
                              addr == 8'h24 ? {(wdata[15:0] & mask[15:0]),32'd0} : 0;
    wire collect = got_rx && op == 0;
    for (genvar p=0;p<PORTS;p=p+1) begin : g_flags
        for (genvar b=0;b<6;b=b+1) begin : g_byte
            wire set_event = collect && slot == p && rx_address == 8+b;
            wire clear_event = csr_wr && host_port == p;
            always_ff @(posedge clk) begin
                if (rst) sticky[p][8*b+:8] <= 0;
                else if (set_event || clear_event)
                    sticky[p][8*b+:8] <= (sticky[p][8*b+:8] &
                        ~(clear_event ? clear_mask[8*b+:8] : 8'd0)) | (set_event ? rx_byte : 8'd0);
            end
        end
    end
    wire [31:0] meta_word = {published[host_port],14'd0,pub[16:0]};
    always_comb begin
        rdata = 0;
        case (region)
            CACHE,BUFFER: rdata = buffer_data;
            SEQ_ALIAS: rdata = generation;
            META_ALIAS: rdata = meta_word;
            CSR: case (addr)
                8'h00: rdata = cfg_word;
                8'h04: rdata = meta_word;
                8'h08: rdata = generation;
                8'h0c: rdata = {host_ctx.failures,3'b0,bad_cfg[host_port],host_ctx.poll_error};
                8'h10: rdata = desc_word;
                8'h18: rdata = {24'b0,(outstanding ? 4'b0 : host_ctx.last_error),
                                 outstanding && shadow_request[host_port],rejected[host_port],
                                 submitted[host_port] && !outstanding,outstanding};
                8'h1c: rdata = {16'(FG_BYTES),16'(CACHE_BYTES)};
                8'h20: rdata = sticky[host_port][31:0];
                8'h24: rdata = {16'd0,sticky[host_port][47:32]};
                8'h28: rdata = scratch[31:0];
                8'h2c: rdata = scratch[63:32];
                default: rdata = 0;
            endcase
            default: rdata = 0;
        endcase
    end
endmodule
