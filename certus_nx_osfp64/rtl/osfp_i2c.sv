// Single-controller, open-drain CMIS two-wire bus. At the pads, drive zero
// for *_low=1 and high impedance otherwise. Sample the actual pad inputs.
// start is a pulse while !busy. length counts payload bytes (1 through 256).
module osfp_i2c #(
    parameter integer CLK_HZ         = 50_000_000,
    parameter integer I2C_HZ         = 400_000,
    parameter integer TIMEOUT_CYCLES = CLK_HZ / 40
) (
    input  logic       clk, rst_n, start,
    input  logic [1:0] op,                 // 0 indexed read, 1 write, 2 current read
    input  logic [7:0] reg_addr,
    input  logic [8:0] length,
    output wire  [7:0] tx_index,
    input  logic [7:0] tx_data,
    output logic       rx_valid,
    output logic [7:0] rx_index, rx_data,
    output logic       busy, done,
    output logic [2:0] error,
    input  logic       scl_i, sda_i,
    output logic       scl_low, sda_low
);
    osfp_i2c_array #(.PORTS(1), .CLK_HZ(CLK_HZ), .I2C_HZ(I2C_HZ),
                     .TIMEOUT_CYCLES(TIMEOUT_CYCLES)) bus (.*);
endmodule

// Each lane owns its pins, transfer state and timeout. A shared next-state
// circuit visits one lane per fabric cycle. Even a stuck SCL consumes only
// its assigned slot. At 50 MHz each of eight buses is serviced every 160 ns.
module osfp_i2c_array #(
    parameter integer PORTS = 8,
    parameter integer CLK_HZ = 50_000_000,
    parameter integer I2C_HZ = 400_000,
    parameter integer TIMEOUT_CYCLES = CLK_HZ / 40
) (
    input wire clk, rst_n,
    input wire [PORTS-1:0] start,
    input wire [2*PORTS-1:0] op,
    input wire [8*PORTS-1:0] reg_addr,
    input wire [9*PORTS-1:0] length,
    output logic [8*PORTS-1:0] tx_index,
    input wire [8*PORTS-1:0] tx_data,
    output logic [PORTS-1:0] rx_valid,
    output logic [8*PORTS-1:0] rx_index, rx_data,
    output logic [PORTS-1:0] busy, done,
    output logic [3*PORTS-1:0] error,
    input wire [PORTS-1:0] scl_i, sda_i,
    output logic [PORTS-1:0] scl_low, sda_low
);
    localparam integer SLOT_W = PORTS <= 1 ? 1 : $clog2(PORTS);
    logic [SLOT_W-1:0] slot;
    wire [PORTS-1:0] selected;
    wire [SLOT_W-1:0] active_slot = PORTS == 1 ? 0 : slot;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) slot <= 0;
        else if (slot == PORTS-1) slot <= 0;
        else slot <= slot + 1'b1;
    end

    // Divider values are in visits to one lane. Choose separate high and
    // low periods so quantization at 8 lanes still gives ~391 kHz at 50 MHz.
    localparam integer RATE = (CLK_HZ + PORTS-1) / PORTS;
    localparam integer MIN_LOW_NS = I2C_HZ <= 400_000 ? 1300 : 500;
    localparam integer MIN_HIGH_NS = I2C_HZ <= 400_000 ? 600 : 260;
    localparam integer LOW_SPEC = (64'd1 * RATE * MIN_LOW_NS + 999_999_999)/1_000_000_000;
    localparam integer HIGH_SPEC = (64'd1 * RATE * MIN_HIGH_NS + 999_999_999)/1_000_000_000;
    localparam integer PERIOD = (RATE+I2C_HZ-1)/I2C_HZ;
    localparam integer SYNC_TIME = (4+PORTS-1)/PORTS;
    localparam integer LOW_LIMIT = LOW_SPEC > PERIOD/2 ? LOW_SPEC : PERIOD/2;
    localparam integer LOW = LOW_LIMIT > 2*SYNC_TIME ? LOW_LIMIT : 2*SYNC_TIME;
    localparam integer HI_REST = PERIOD > LOW ? PERIOD-LOW : 0;
    localparam integer HI_HOLD = HIGH_SPEC > (HI_REST+1)/2 ? HIGH_SPEC : (HI_REST+1)/2;
    localparam integer HI_FIRST = HI_REST > HI_HOLD+SYNC_TIME ? HI_REST-HI_HOLD : SYNC_TIME;
    localparam integer Q = LOW > HI_FIRST + HI_HOLD ? LOW : HI_FIRST + HI_HOLD;
    localparam integer BUF_CYCLES = (RATE + 49_999) / 50_000; // CMIS tBUF, 20 us
    localparam integer TIMEOUT_VISITS = (TIMEOUT_CYCLES+PORTS-1)/PORTS;
    localparam integer MAX_WAIT = TIMEOUT_VISITS > BUF_CYCLES ? TIMEOUT_VISITS : BUF_CYCLES;
    localparam integer Q_WIDTH = Q <= 1 ? 1 : $clog2(Q);
    localparam integer T_WIDTH = MAX_WAIT <= 1 ? 1 : $clog2(MAX_WAIT);
    localparam logic [1:0] OP_READ = 0, OP_WRITE = 1, OP_CURRENT = 2;
    localparam logic [2:0] OK = 0, NACK = 1, TIMEOUT = 2, INVALID = 3, ARB_LOST = 4;
    localparam logic [4:0] IDLE=0,
                           BUS_FREE=1,
                           START_FALL=2,
                           BIT_SETUP=3,
                           BIT_RISE=4,
                           BIT_SAMPLE=5,
                           BIT_FALL=6,
                           RESTART_SETUP=7,
                           RESTART_RISE=8,
                           RESTART_WAIT=9,
                           RESTART_START=10,
                           STOP_SETUP=11,
                           STOP_RISE=12,
                           STOP_WAIT=13,
                           STOP_RELEASE=14,
                           STOP_FREE=15,
                           INTERVAL=16;
    localparam logic [2:0] ADDRESS_WRITE=0,
                           OFFSET_BYTE=1,
                           ADDRESS_READ=2,
                           WRITE_BYTE=3,
                           READ_BYTE=4;
    typedef struct packed {
        logic [4:0] state;
        logic [2:0] byte_kind;
        logic [1:0] saved_op;
        logic [7:0] saved_addr, shift, byte_index;
        logic [8:0] last_index;
        logic [3:0] symbol;
        logic slave_nack, more_segments;
        logic [11:0] write_retries;
        logic [2:0] segment_index, error;
        logic [Q_WIDTH-1:0] quarter_count;
        logic [T_WIDTH-1:0] wait_count;
    } bus_context_t;

    // No bulk reset on this memory, so it can map to distributed RAM.
    bus_context_t cur, nxt;
    localparam integer CTX_BITS = 67 + Q_WIDTH + T_WIDTH;
    logic [CTX_BITS-1:0] contexts [0:PORTS-1];
    // synthesis translate_off
    initial begin
        if ($bits(nxt) != CTX_BITS) $fatal(1, "I2C context width mismatch");
        if (PORTS < 1 || PORTS > 8 || I2C_HZ <= 0 || TIMEOUT_CYCLES <= 0)
            $fatal(1, "Invalid I2C array parameters");
    end
    // synthesis translate_on
    logic [PORTS-1:0] initialized, pending;
    always_comb cur = initialized[active_slot] ? contexts[active_slot] : '0;
    always_ff @(posedge clk) contexts[active_slot] <= nxt;

    (* async_reg = "true" *) logic [PORTS-1:0] scl_meta, scl_sync, sda_meta, sda_sync;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scl_meta <= 0; scl_sync <= 0;
            sda_meta <= 0; sda_sync <= 0;
        end else begin
            scl_meta <= scl_i; scl_sync <= scl_meta;
            sda_meta <= sda_i; sda_sync <= sda_meta;
        end
    end

    // Capture descriptors submitted between visits. Each can launch only
    // while the lane is idle. Data after the start pulse may change freely.
    wire [19*PORTS-1:0] pending_desc;
    wire [18:0] cmd = start[active_slot] ?
        {op[2*active_slot+:2],reg_addr[8*active_slot+:8],length[9*active_slot+:9]} :
        pending_desc[19*active_slot+:19];
    wire [1:0] cmd_op = cmd[18:17];
    wire [7:0] cmd_addr = cmd[16:9];
    wire [8:0] cmd_len = cmd[8:0];
    wire [7:0] tx_byte = tx_data[8*active_slot+:8];
    wire scl_high = scl_sync[active_slot];
    wire sda_high = sda_sync[active_slot];
    wire [7:0] absolute_addr = cur.saved_addr + cur.byte_index;
    wire last_byte = {1'b0,cur.byte_index} == cur.last_index;
    wire segment_last = last_byte || (&cur.segment_index) ||
                         (cur.saved_op != OP_CURRENT && (&absolute_addr[6:0]));
    wire waiting = (((cur.state == BUS_FREE) || (cur.state == STOP_FREE)) &&
                    !(scl_high && sda_high)) ||
                   (((cur.state == BIT_SAMPLE) || (cur.state == RESTART_WAIT) ||
                     (cur.state == STOP_WAIT)) && !scl_high);

    logic [Q_WIDTH-1:0] phase_limit;
    always_comb begin
        case(cur.state)
            BIT_SETUP, STOP_SETUP, RESTART_SETUP: phase_limit = Q_WIDTH'((LOW+1)/2-1);
            BIT_RISE, STOP_RISE, RESTART_RISE: phase_limit = Q_WIDTH'(LOW/2-1);
            BIT_SAMPLE: phase_limit = Q_WIDTH'(HI_FIRST-1);
            default: phase_limit = Q_WIDTH'(HI_HOLD-1);
        endcase
    end
    logic next_scl_low, next_sda_low, send_done, send_byte, set_prefetch, clear_prefetch;
    always_comb begin
        nxt = cur;
        next_scl_low = scl_low[active_slot];
        next_sda_low = sda_low[active_slot];
        send_done = 0;
        send_byte = 0;
        set_prefetch = 0;
        clear_prefetch = 0;
        if (waiting || cur.state == INTERVAL || cur.state == RESTART_START)
            nxt.wait_count = cur.wait_count + 1'b1;
        else
            nxt.wait_count = 0;

        if (cur.state == IDLE) begin
            nxt.quarter_count = 0;
            if (start[active_slot] || pending[active_slot]) begin
                if (cmd_len == 0 || cmd_len > 9'd256 || cmd_op > OP_CURRENT) begin
                    send_done = 1;
                    nxt.error = INVALID;
                end else begin
                    nxt.error = OK;
                    nxt.saved_addr = cmd_addr;
                    nxt.saved_op = cmd_op;
                    nxt.byte_index = 0;
                    clear_prefetch = 1;
                    nxt.segment_index = 0;
                    nxt.more_segments = 0;
                    nxt.write_retries = 0;
                    nxt.last_index = cmd_len - 1'b1;
                    nxt.symbol = 0;
                    nxt.slave_nack = 0;
                    nxt.byte_kind = cmd_op == OP_CURRENT ? ADDRESS_READ : ADDRESS_WRITE;
                    nxt.shift = cmd_op == OP_CURRENT ? 8'ha1 : 8'ha0;
                    nxt.state = BUS_FREE;
                end
            end
        end else if (waiting && cur.wait_count == T_WIDTH'(TIMEOUT_VISITS-1)) begin
            next_scl_low = 0;
            next_sda_low = 0;
            nxt.error = TIMEOUT;
            send_done = 1;
            nxt.state = IDLE;
        end else if (cur.state == INTERVAL) begin
            // Complete tBUF before accepting another descriptor, including
            // after a NACK. A chained segment starts with a fresh START.
            if (cur.wait_count == T_WIDTH'(BUF_CYCLES-1)) begin
                if (cur.more_segments) begin
                    nxt.more_segments = 0;
                    nxt.byte_kind = cur.saved_op == OP_CURRENT ? ADDRESS_READ : ADDRESS_WRITE;
                    nxt.shift = cur.saved_op == OP_CURRENT ? 8'ha1 : 8'ha0;
                    nxt.symbol = 0;
                    nxt.state = BUS_FREE;
                end else begin
                    send_done = 1;
                    nxt.state = IDLE;
                end
            end
        end else if (cur.state == RESTART_START) begin
            // B-4 also gives 20 us between ACK and the next START.
            // Keep SDA/SCL released after the offset-byte ACK.
            if (cur.wait_count == T_WIDTH'(BUF_CYCLES-1)) begin
                if (!(sda_high && scl_high)) begin
                    send_done = 1;
                    nxt.error = ARB_LOST;
                    nxt.state = IDLE;
                end else begin
                    next_sda_low = 1;
                    nxt.state = START_FALL;
                end
            end
        end else if (cur.quarter_count != phase_limit) begin
            nxt.quarter_count = cur.quarter_count + 1'b1;
        end else begin
            nxt.quarter_count = 0;
            case (cur.state)
                BUS_FREE: if (scl_high && sda_high) begin
                    next_sda_low = 1;
                    nxt.state = START_FALL;
                end
                START_FALL: begin
                    next_scl_low = 1;
                    nxt.state = BIT_SETUP;
                end
                BIT_SETUP: begin
                    if (cur.symbol == 8)
                        next_sda_low = cur.byte_kind == READ_BYTE && !segment_last;
                    else if (cur.byte_kind == READ_BYTE)
                        next_sda_low = 0;
                    else if (cur.byte_kind == WRITE_BYTE && cur.symbol == 0) begin
                        // Fetch the next staging byte after latching this byte,
                        // giving a shared memory ample time to serve every lane.
                        next_sda_low = !tx_byte[7];
                        nxt.shift = tx_byte;
                        set_prefetch = 1;
                    end else
                        next_sda_low = !cur.shift[7];
                    nxt.state = BIT_RISE;
                end
                BIT_RISE: begin
                    next_scl_low = 0;
                    nxt.state = BIT_SAMPLE;
                end
                BIT_SAMPLE: if (scl_high) begin
                    // A released logic one sampled low indicates another
                    // driver. Release both pins without generating STOP.
                    if (cur.symbol != 8 && cur.byte_kind != READ_BYTE &&
                        !sda_low[active_slot] && !sda_high) begin
                        next_sda_low = 0;
                        next_scl_low = 0;
                        send_done = 1;
                        nxt.error = ARB_LOST;
                        nxt.state = IDLE;
                    end else begin
                        if (cur.symbol != 8)
                            nxt.shift = {cur.shift[6:0], sda_high};
                        else
                            nxt.slave_nack = sda_high;
                        nxt.state = BIT_FALL;
                    end
                end
                BIT_FALL: begin
                    next_scl_low = 1;
                    if (cur.symbol != 8) begin
                        nxt.symbol = cur.symbol + 1'b1;
                        nxt.state = BIT_SETUP;
                    end else begin
                        nxt.symbol = 0;
                        nxt.state = BIT_SETUP;
                        if (cur.byte_kind != READ_BYTE && cur.slave_nack) begin
                            // A target may hold off new writes for up to
                            // 80 ms after an EEPROM write. When a logical
                            // write spans segments, retry only an unaccepted
                            // address, never replay accepted data. 4095
                            // retries at >=20 us each cover that interval.
                            if (cur.saved_op == OP_WRITE && cur.byte_kind == ADDRESS_WRITE &&
                                cur.byte_index != 0 && !(&cur.write_retries)) begin
                                nxt.write_retries = cur.write_retries + 1'b1;
                                nxt.more_segments = 1;
                            end else
                                nxt.error = NACK;
                            nxt.state = STOP_SETUP;
                        end else case (cur.byte_kind)
                            ADDRESS_WRITE: begin
                                nxt.byte_kind = OFFSET_BYTE;
                                nxt.shift = absolute_addr;
                                nxt.write_retries = 0;
                            end
                            OFFSET_BYTE: begin
                                if (cur.saved_op == OP_READ) begin
                                    nxt.state = RESTART_SETUP;
                                    nxt.byte_kind = ADDRESS_READ;
                                    nxt.shift = 8'ha1;
                                end else
                                    nxt.byte_kind = WRITE_BYTE;
                            end
                            ADDRESS_READ: nxt.byte_kind = READ_BYTE;
                            READ_BYTE, WRITE_BYTE: begin
                                if (cur.byte_kind == READ_BYTE) send_byte = 1;
                                nxt.segment_index = cur.segment_index + 1'b1;
                                if (segment_last) begin
                                    nxt.segment_index = 0;
                                    nxt.more_segments = !last_byte;
                                    nxt.state = STOP_SETUP;
                                end
                                if (!last_byte)
                                    nxt.byte_index = cur.byte_index + 1'b1;
                            end
                            default: nxt.state = STOP_SETUP;
                        endcase
                    end
                end
                RESTART_SETUP: begin
                    next_sda_low = 0;
                    nxt.state = RESTART_RISE;
                end
                RESTART_RISE: begin
                    next_scl_low = 0;
                    nxt.state = RESTART_WAIT;
                end
                RESTART_WAIT: if (scl_high) nxt.state = RESTART_START;
                STOP_SETUP: begin
                    next_sda_low = 1;
                    nxt.state = STOP_RISE;
                end
                STOP_RISE: begin
                    next_scl_low = 0;
                    nxt.state = STOP_WAIT;
                end
                STOP_WAIT: if (scl_high) nxt.state = STOP_RELEASE;
                STOP_RELEASE: begin
                    next_sda_low = 0;
                    nxt.state = STOP_FREE;
                end
                STOP_FREE: if (scl_high && sda_high) nxt.state = INTERVAL;
                default: begin
                    next_sda_low = 0;
                    next_scl_low = 0;
                    send_done = 1;
                    nxt.error = INVALID;
                    nxt.state = IDLE;
                end
            endcase
        end
    end

    for (genvar i=0; i<PORTS; i=i+1) begin : g_io
        logic [18:0] held;
        assign selected[i] = active_slot == i;
        assign pending_desc[19*i+:19] = held;
        always_ff @(posedge clk) if (start[i] && !selected[i])
            held <= {op[2*i+:2],reg_addr[8*i+:8],length[9*i+:9]};
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                pending[i] <= 0;
                initialized[i] <= 0;
                busy[i] <= 0;
                done[i] <= 0;
                rx_valid[i] <= 0;
                scl_low[i] <= 0;
                sda_low[i] <= 0;
                error[3*i+:3] <= 0;
                tx_index[8*i+:8] <= 0;
                rx_index[8*i+:8] <= 0;
                rx_data[8*i+:8] <= 0;
            end else begin
                done[i] <= 0;
                rx_valid[i] <= 0;
                if (selected[i]) begin
                    pending[i] <= 0;
                    initialized[i] <= 1;
                    busy[i] <= nxt.state != IDLE;
                    done[i] <= send_done;
                    error[3*i+:3] <= nxt.error;
                    rx_valid[i] <= send_byte;
                    scl_low[i] <= next_scl_low;
                    sda_low[i] <= next_sda_low;
                    if (send_byte) begin
                        rx_index[8*i+:8] <= cur.byte_index;
                        rx_data[8*i+:8] <= cur.shift;
                    end
                    if (clear_prefetch) tx_index[8*i+:8] <= 0;
                    else if (set_prefetch) tx_index[8*i+:8] <= cur.byte_index + 1'b1;
                end else if (start[i]) begin
                    pending[i] <= 1;
                    busy[i] <= 1;
                end
            end
        end
    end
endmodule
