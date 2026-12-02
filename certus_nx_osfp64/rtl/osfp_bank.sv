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

// The command/publication controller visits each wire engine once per round.
// Receive-byte and completion pulses are held until its slot; the minimum
// wire byte time is much longer than eight fabric clocks.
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
    localparam [1:0] IDLE=0, POLLING=1, FOREGROUND=2;
    localparam [8:0] DEFAULT_LEN=(CACHE_BYTES>POLL_TOP+1)?POLL_TOP+1:CACHE_BYTES;
    localparam [17:0] DEFAULT_CFG={1'b0,DEFAULT_LEN,8'd0};
    logic [2:0] slot;
    always_ff @(posedge clk)
        if (rst || slot == PORTS-1) slot <= 0;
        else slot <= slot + 1'b1;

    // Software writes descriptor/config storage through one addressed port.
    // Empty-valid bits implement reset without clearing the memories.
    logic [17:0] cfg_mem [0:PORTS-1];
    logic [18:0] desc_mem [0:PORTS-1], request_mem [0:PORTS-1];
    logic [PORTS-1:0] cfg_written, desc_written, issued, retired, submitted;
    logic [PORTS-1:0] rejected, bad_cfg;
    wire outstanding = issued[host_port] != retired[host_port];
    wire pending = issued[slot] != retired[slot];
    wire [17:0] host_cfg = cfg_written[host_port] ? cfg_mem[host_port] : DEFAULT_CFG;
    wire [17:0] poll_cfg = cfg_written[slot] ? cfg_mem[slot] : DEFAULT_CFG;
    wire [18:0] host_desc = desc_written[host_port] ? desc_mem[host_port] : 0;
    wire [18:0] req = request_mem[slot]; // length, offset, op
    wire [31:0] cfg_word = {host_cfg[17],14'd0,host_cfg[16:0]};
    wire [31:0] desc_word = {7'd0,host_desc[18:10],host_desc[9:2],6'd0,host_desc[1:0]};
    wire [31:0] mask = {{8{wstrb[3]}},{8{wstrb[2]}},{8{wstrb[1]}},{8{wstrb[0]}}};
    wire [31:0] cfg_next = (wdata & mask) | (cfg_word & ~mask);
    wire [31:0] desc_next = (wdata & mask) | (desc_word & ~mask);
    wire valid_cfg = cfg_next[16:8] != 0 && cfg_next[16:8] <= CACHE_BYTES &&
                     ({2'b0,cfg_next[7:0]}+{1'b0,cfg_next[16:8]}) <= POLL_TOP+1;
    wire csr_wr = valid && writable && write && region == CSR;
    wire submit = csr_wr && addr == 8'h14 && wstrb[0] && wdata[0];
    wire wr_cfg = csr_wr && addr == 0;
    always_ff @(posedge clk) begin
        if (rst) begin
            cfg_written <= 0;
            desc_written <= 0;
            submitted <= 0;
            issued <= 0;
            rejected <= 0;
            bad_cfg <= 0;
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
                desc_mem[host_port] <= {desc_next[24:16],desc_next[15:8],desc_next[1:0]};
            end
            if (csr_wr && addr == 8'h18 && wstrb[0] && wdata[2])
                rejected[host_port] <= 0;
            if (submit) begin
                if (outstanding) rejected[host_port] <= 1;
                else begin
                    submitted[host_port] <= 1;
                    issued[host_port] <= !issued[host_port];
                    request_mem[host_port] <= host_desc;
                end
            end
        end
    end

    // Slot context is written by one scheduler, irrespective of port count.
    typedef struct packed {
        logic [1:0] state;
        logic [7:0] start_addr;
        logic [8:0] scan_len;
        logic [7:0] chunk_base;
        logic [3:0] chunk_len;
        logic [3:0] fg_error, poll_error;
        logic [23:0] failures;
        logic [31:0] generation;
        logic bank, published;
        logic [8:0] published_len;
        logic [7:0] published_start;
    } context_t;
    context_t ctx, next_ctx, host_ctx;
    // The explicit layout width supports both Radiant and the Verilog
    // front ends used for open-source simulation and resource estimates.
    localparam integer CONTEXT_BITS = 2+8+9+8+4+4+4+24+32+1+1+9+8;
    logic [CONTEXT_BITS-1:0] contexts [0:PORTS-1];
    // synthesis translate_off
    initial if ($bits(ctx) != CONTEXT_BITS) $fatal(1,"scheduler context width");
    // synthesis translate_on
    logic [PORTS-1:0] initialized;
    always_comb begin
        ctx = initialized[slot] ? contexts[slot] : '0;
        host_ctx = initialized[host_port] ? contexts[host_port] : '0;
    end
    wire [PORTS-1:0] done, rx_valid, scl_low, sda_low;
    wire [PORTS*3-1:0] errors;
    wire [PORTS*8-1:0] rx_indices, rx_bytes, tx_indices, tx_data;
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
    wire polling = ctx.state == POLLING;
    wire [7:0] byte_offset = polling ? ctx.chunk_base + rx_index : rx_index;
    wire [7:0] rx_address = ctx.start_addr + byte_offset;
    wire [8:0] chunk_end = {1'b0,ctx.chunk_base}+ctx.chunk_len;
    wire urgent = (submit || wr_cfg) && host_port == slot;
    logic launch, retire;
    logic [1:0] op;
    logic [8:0] length;
    logic [7:0] reg_addr;
    function automatic [3:0] chunk_size(input [7:0] first, input [8:0] count);
        logic [7:0] to_boundary;
        logic [3:0] capped;
        begin
            // A read may not cross the Lower/Upper Memory boundary.
            to_boundary = 8'd128 - {1'b0,first[6:0]};
            capped = count > 8 ? 4'd8 : count[3:0];
            chunk_size = to_boundary < capped ? to_boundary[3:0] : capped;
        end
    endfunction
    always_comb begin
        launch = 0;
        retire = 0;
        op = 0;
        length = 0;
        reg_addr = 0;
        next_ctx = ctx;
        case (ctx.state)
            IDLE: if (pending) begin
                if (req[1:0] == 3 || req[18:10] == 0 || req[18:10] > FG_BYTES) begin
                    next_ctx.fg_error = 3;
                    retire = 1;
                end else begin
                    launch = 1;
                    op = req[1:0];
                    reg_addr = req[9:2];
                    length = req[18:10];
                    next_ctx.state = FOREGROUND;
                    next_ctx.start_addr = reg_addr;
                    next_ctx.fg_error = 0;
                end
            end else if (poll_cfg[17] && !urgent) begin
                launch = 1;
                reg_addr = poll_cfg[7:0];
                length = chunk_size(reg_addr,poll_cfg[16:8]);
                next_ctx.state = POLLING;
                next_ctx.start_addr = reg_addr;
                next_ctx.scan_len = poll_cfg[16:8];
                next_ctx.chunk_base = 0;
                next_ctx.chunk_len = length[3:0];
            end
            POLLING: if (finished) begin
                next_ctx.state = IDLE;
                next_ctx.poll_error = {1'b0,error};
                if (error != 0) begin
                    if (!(&ctx.failures)) next_ctx.failures = ctx.failures+1'b1;
                end else if (chunk_end == ctx.scan_len) begin
                    next_ctx.generation = ctx.generation + 1'b1;
                    next_ctx.bank = !ctx.bank;
                    next_ctx.published = 1;
                    next_ctx.published_start = ctx.start_addr;
                    next_ctx.published_len = ctx.scan_len;
                end else if (poll_cfg == {1'b1,ctx.scan_len,ctx.start_addr} && !pending && !urgent) begin
                    launch = 1;
                    reg_addr = ctx.start_addr + chunk_end[7:0];
                    length = chunk_size(reg_addr,ctx.scan_len-chunk_end);
                    next_ctx.state = POLLING;
                    next_ctx.chunk_base = chunk_end[7:0];
                    next_ctx.chunk_len = length[3:0];
                end
            end
            FOREGROUND: if (finished) begin
                retire = 1;
                next_ctx.fg_error = {1'b0,error};
                next_ctx.state = IDLE;
            end
            default: next_ctx.state = IDLE;
        endcase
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
        .reg_addr({PORTS{reg_addr}}), .length({PORTS{length}}),
        .tx_index(tx_indices), .tx_data(tx_data), .rx_valid(rx_valid),
        .rx_index(rx_indices), .rx_data(rx_bytes), .busy(), .done(done),
        .error(errors), .scl_i(scl), .sda_i(sda), .scl_low(scl_low), .sda_low(sda_low)
    );

    wire memory_region = region == CACHE || region == BUFFER;
    wire buffer_ready;
    wire [31:0] buffer_data;
    wire [8:0] cache_len = host_ctx.published ? host_ctx.published_len : 0;
    osfp_buffers #(.PORTS(PORTS), .CACHE_BYTES(CACHE_BYTES), .FG_BYTES(FG_BYTES)) buffers (
        .clk(clk), .rst(rst), .host_valid(valid && memory_region), .host_write(write),
        .host_cache(region == CACHE), .host_port(host_port), .host_byte(addr),
        .host_wstrb(wstrb), .host_wdata(wdata), .host_ready(buffer_ready),
        .host_rdata(buffer_data), .host_bank(host_ctx.bank), .host_locked(outstanding),
        .host_len(cache_len), .slot(slot), .rx_we(got_rx),
        .rx_cache(polling), .rx_bank(!ctx.bank), .rx_offset(byte_offset), .rx_byte(rx_byte),
        .tx_index(tx_indices[slot*8+:8]), .tx_prefetch(tx_data)
    );
    assign ready = !memory_region || buffer_ready;

    // OIF-CMIS-05.3 Table 8-9: accumulate observed bits independently of
    // publishing a complete image. New events win over simultaneous W1C.
    logic [47:0] sticky [0:PORTS-1];
    wire [47:0] clear_mask = addr == 8'h20 ? {16'd0,wdata & mask} :
                              addr == 8'h24 ? {(wdata[15:0] & mask[15:0]),32'd0} : 0;
    wire collect = got_rx && (polling || req[1:0] == 0);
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
    wire [31:0] meta_word = {host_ctx.published,14'd0,host_ctx.published_len,host_ctx.published_start};
    always_comb begin
        rdata = 0;
        case (region)
            CACHE,BUFFER: rdata = buffer_data;
            SEQ_ALIAS: rdata = host_ctx.generation;
            META_ALIAS: rdata = meta_word;
            CSR: case (addr)
                8'h00: rdata = cfg_word;
                8'h04: rdata = meta_word;
                8'h08: rdata = host_ctx.generation;
                8'h0c: rdata = {host_ctx.failures,3'b0,bad_cfg[host_port],host_ctx.poll_error};
                8'h10: rdata = desc_word;
                8'h18: rdata = {24'b0,host_ctx.fg_error,(host_ctx.state==POLLING),rejected[host_port],
                                 submitted[host_port] && !outstanding,outstanding};
                8'h1c: rdata = {16'(FG_BYTES),16'(CACHE_BYTES)};
                8'h20: rdata = sticky[host_port][31:0];
                8'h24: rdata = {16'd0,sticky[host_port][47:32]};
                default: rdata = 0;
            endcase
            default: rdata = 0;
        endcase
    end
endmodule
