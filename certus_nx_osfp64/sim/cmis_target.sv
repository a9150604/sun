// Pin-level CMIS memory-access model. No device-side backdoor drives the DUT.
// For verification only. Implements lower memory and bank 0/1 pages 00h and 10h.
// Writable modeled bytes are scratch storage, not a claim about module permissions.
`timescale 1ns/1ps
module cmis_target #(parameter integer PORT_ID = 0)(
    input wire scl,
    inout wire sda,
    input wire present
);
    localparam IDLE = 0, ADDR = 1, OFFSET = 2, WR_DATA = 3,
               TARGET_ACK = 4, RD_DATA = 5, MASTER_ACK = 6, WAIT_STOP = 7;
    integer state = IDLE;
    integer after_ack = IDLE;
    integer bits = 0;
    integer starts = 0, restarts = 0, stops = 0, read_bytes = 0, write_bytes = 0;
    integer master_acks = 0, master_nacks = 0;
    time last_stop = 0, min_bus_free = 64'hffffffffffffffff;
    integer wr_index = 0;
    // Zero-based data byte at which to NACK, negative disables injection.
    integer nack_write_byte = -1, nack_addresses = 0;
    reg [7:0] ptr = 0, shift_reg = 0, send_byte = 0;
    reg [7:0] bank = 0, page = 0;
    reg [7:0] mem [0:639];
    reg active = 0, driving_low = 0, ack_pending = 0, take_ack = 0;
    reg master_ack = 0;
    assign sda = driving_low && present ? 1'b0 : 1'bz;

    function automatic integer physical_address(input [7:0] offset);
        if (offset < 128) physical_address = offset;
        else physical_address = 128 + (bank[0] * 256) +
                                ((page == 8'h10) ? 128 : 0) + offset[6:0];
    endfunction

    function automatic [7:0] read_at(input [7:0] offset);
        if (offset == 126) read_at = bank;
        else if (offset == 127) read_at = page;
        else read_at = mem[physical_address(offset)];
    endfunction

    initial begin : init_memory
        integer i;
        for (i = 0; i < 640; i = i + 1)
            mem[i] = (i ^ (PORT_ID * 3)) & 8'hff;
    end

    // The repeated START restarts address decoding while preserving the pointer.
    always @(negedge sda) begin
        if (scl === 1'b1) begin
            if (active) restarts = restarts + 1;
            else if (last_stop && $time-last_stop < min_bus_free)
                min_bus_free = $time-last_stop;
            starts = starts + 1;
            active = 1;
            state = ADDR;
            bits = 0;
            shift_reg = 0;
            driving_low = 0;
        end
    end

    always @(posedge sda) begin
        if (scl === 1'b1 && active) begin
            last_stop = $time;
            stops = stops + 1;
            active = 0;
            state = IDLE;
            driving_low = 0;
        end
    end

    always @(posedge scl) begin
        case (state)
            ADDR, OFFSET, WR_DATA: begin
                shift_reg = {shift_reg[6:0], sda};
                bits = bits + 1;
                if (bits == 8) begin
                    bits = 0;
                    take_ack = present;
                    case (state)
                        ADDR: begin
                            take_ack = present && shift_reg[7:1] == 7'h50 && nack_addresses == 0;
                            if (nack_addresses > 0) nack_addresses = nack_addresses - 1;
                            after_ack = shift_reg[0] ? RD_DATA : OFFSET;
                            wr_index = 0;
                        end
                        OFFSET: begin
                            if (take_ack) ptr = shift_reg;
                            after_ack = WR_DATA;
                        end
                        WR_DATA: begin
                            take_ack = present && (wr_index != nack_write_byte);
                            if (take_ack) begin
                                if (ptr == 126) bank = shift_reg;
                                else if (ptr == 127) page = shift_reg;
                                else mem[physical_address(ptr)] = shift_reg;
                                ptr = {ptr[7], ptr[6:0] + 7'd1};
                                write_bytes = write_bytes + 1;
                            end
                            wr_index = wr_index + 1;
                            after_ack = WR_DATA;
                        end
                    endcase
                    if (!take_ack) after_ack = WAIT_STOP;
                    state = TARGET_ACK;
                    ack_pending = 1;
                end
            end
            RD_DATA: begin
                bits = bits + 1;
                if (bits == 8) begin
                    bits = 0;
                    read_bytes = read_bytes + 1;
                    if (ptr >= 8 && ptr <= 13) mem[ptr] = 0; // module-level COR flags
                    ptr = {ptr[7], ptr[6:0] + 7'd1};
                    state = MASTER_ACK;
                    ack_pending = 1;
                end
            end
            MASTER_ACK: begin
                master_ack = !sda;
                if (master_ack) master_acks = master_acks + 1;
                else master_nacks = master_nacks + 1;
            end
        endcase
    end

    always @(negedge scl) begin
        case (state)
            TARGET_ACK: begin
                if (ack_pending) begin
                    driving_low = take_ack;
                    ack_pending = 0;
                end else begin
                    state = after_ack;
                    driving_low = 0;
                    if (state == RD_DATA) begin
                        send_byte = read_at(ptr);
                        driving_low = !send_byte[7];
                    end
                end
            end
            RD_DATA: driving_low = !send_byte[7-bits];
            MASTER_ACK: begin
                if (ack_pending) begin
                    driving_low = 0;
                    ack_pending = 0;
                end else if (master_ack) begin
                    state = RD_DATA;
                    send_byte = read_at(ptr);
                    driving_low = !send_byte[7];
                end else begin
                    state = WAIT_STOP;
                    driving_low = 0;
                end
            end
        endcase
    end
endmodule
