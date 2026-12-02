// RX can buffer a full request while firmware is servicing the other transport.
module osfp_uart #(parameter integer CLK_HZ=50000000, BAUD=115200) (
    input wire clk, rst, uart_rx, pop, push,
    input wire [7:0] tx_data,
    output wire uart_tx, tx_ready, rx_valid,
    output wire [7:0] rx_data,
    output reg overflow
);
    wire byte_valid;
    wire [7:0] received;
    uart_rx_byte #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) receiver (
        .clk(clk), .resetn(!rst), .serial_rx(uart_rx), .pop(byte_valid),
        .valid(byte_valid), .data(received), .overrun()
    );
    uart_tx_mmio #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) transmitter (
        .clk(clk), .resetn(!rst), .tx_fire(push), .tx_data(tx_data),
        .tx_ready(tx_ready), .uart_tx(uart_tx)
    );
    reg [7:0] fifo [0:255];
    reg [8:0] head, tail;
    assign rx_valid = head != tail;
    assign rx_data = rx_valid ? fifo[tail[7:0]] : 8'h00;
    wire full = (head[7:0] == tail[7:0]) && (head[8] != tail[8]);
    always @(posedge clk) begin
        if (rst) begin
            head <= 0;
            tail <= 0;
            overflow <= 0;
        end else begin
            if (pop && rx_valid)
                tail <= tail + 1'b1;
            if (byte_valid) begin
                if (!full || pop) begin
                    fifo[head[7:0]] <= received;
                    head <= head + 1'b1;
                end else overflow <= 1;
            end
        end
    end
endmodule
`timescale 1ns/1ps
// Small UART RX, 8N1, 1-byte holding register, no FIFO. Read pop clears valid.
// Async input synchronizer; samples at middle of bit periods. Same sysclk domain.
module uart_rx_byte #(
 parameter integer CLK_HZ=125000000,
 parameter integer BAUD=115200
)(
 input wire clk, input wire resetn, input wire serial_rx,
 input wire pop, output reg [7:0] data,
 output reg valid, output reg overrun
);
 localparam integer D0=(CLK_HZ+BAUD/2)/BAUD;
 localparam integer DIV=(D0<4)?4:D0;
 reg rx_meta,rx_sync;
 reg [15:0] count;
 reg [3:0] bit_pos;
 reg [7:0] shift;
 reg [1:0] state;
 localparam IDLE=0,START=1,DATA=2,STOP=3;
 always @(posedge clk or negedge resetn) begin
  if(!resetn) begin
    rx_meta<=1;rx_sync<=1;count<=0;bit_pos<=0;shift<=0;
    state<=IDLE;data<=0;valid<=0;overrun<=0;
  end else begin
    rx_meta<=serial_rx;rx_sync<=rx_meta;
    if(pop) begin valid<=0;overrun<=0;end
    case(state)
      IDLE: if(!rx_sync) begin count<=DIV/2;state<=START;end
      START: if(count!=0) count<=count-1;
             else if(!rx_sync) begin count<=DIV-1;bit_pos<=0;state<=DATA;end
             else state<=IDLE;
      DATA: if(count!=0) count<=count-1;
            else begin
              shift[bit_pos]<=rx_sync;count<=DIV-1;
              if(bit_pos==7)state<=STOP;
              else bit_pos<=bit_pos+1;
            end
      STOP: if(count!=0) count<=count-1;
            else begin
              if(rx_sync) begin
                if(valid && !pop) overrun<=1;
                else begin data<=shift;valid<=1;end
              end
              state<=IDLE;
            end
      default:state<=IDLE;
    endcase
  end
 end
endmodule
`timescale 1ns/1ps
// 8N1 UART TX. CPU memory bus stalls until tx_ready, so no characters are lost.
module uart_tx_mmio #(
  parameter integer CLK_HZ=50000000,
  parameter integer BAUD=115200
)(
  input wire clk, input wire resetn,
  input wire tx_fire, input wire [7:0] tx_data,
  output wire tx_ready, output reg uart_tx
);
  localparam integer INIT_DIV=(CLK_HZ+BAUD/2)/BAUD;
  localparam integer DIV=(INIT_DIV<2)?2:INIT_DIV;
  reg [31:0] divider;
  reg [31:0] tick_count;
  reg [9:0] shift_q;
  reg [3:0] bits_left;
  assign tx_ready=(bits_left==0);
  always @(posedge clk or negedge resetn) begin
    if (!resetn) begin
      uart_tx<=1'b1; divider<=DIV; tick_count<=0;
      shift_q<=10'h3ff; bits_left<=0;
    end else if (tx_fire && tx_ready) begin
      // bit0 START=0, then 8 data bits LSB-first, then STOP=1.
      shift_q<={1'b1,tx_data,1'b0};
      uart_tx<=1'b0; bits_left<=10; tick_count<=DIV-1;
    end else if (bits_left!=0) begin
      if (tick_count!=0) tick_count<=tick_count-1;
      else begin
        tick_count<=divider-1;
        shift_q<={1'b1,shift_q[9:1]};
        bits_left<=bits_left-1;
        uart_tx<=shift_q[1];
      end
    end else uart_tx<=1'b1;
  end
endmodule
