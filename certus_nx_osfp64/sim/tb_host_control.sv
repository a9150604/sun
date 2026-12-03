`timescale 1ns/1ps
// Isolate the application-facing host path, including callers connecting
// directly to it without the AXI target. Only a real CPU write may launch
// an I2C operation or publish a cache image.
module tb_host_control;
    bit test_passed = 0;
    logic clk=0, rst=1;
    always #5 clk=~clk;
    tri1 [1:0] scl,sda;
    logic host_valid=0, host_write=0;
    logic [20:0] host_addr=0;
    logic [31:0] host_wdata=0;
    wire [31:0] host_rdata;
    wire host_ready;
    osfp_soc #(.PORTS(2)) dut (
        .clk(clk), .rst(rst), .uart_rx(1'b1), .uart_tx(), .cpu_trap(),
        .scl(scl), .sda(sda), .host_wstrb(4'hf), .*
    );
    task automatic access(input bit wr,input [20:0] address,input [31:0] data,
                          output logic [31:0] result);
        @(negedge clk);
        host_valid=1; host_write=wr; host_addr=address; host_wdata=data;
        @(posedge clk); while(!host_ready) @(posedge clk);
        result=host_rdata;
        @(negedge clk); host_valid=0;
    endtask
    logic [31:0] r, initial_cfg;
    integer accepted_payloads=0;
    always @(posedge clk) if (!rst && dut.channels.valid && dut.channels.write) begin
        if (dut.channels.addr[19:14]!=1) $fatal(1,"host write escaped data aperture");
        if (dut.channels.ready) accepted_payloads++;
    end
    always @(posedge clk) if (!rst && (scl!==2'b11 || sda!==2'b11))
        $fatal(1,"I2C activity with CPU idle");
    initial begin
        // A quiescent CPU makes every observed bank write attributable to
        // the host. The firmware-backed SoC tests cover the positive path.
        force dut.cv = 1'b0;
        repeat(4) @(negedge clk); rst=0;
        access(0,'h8040,0,initial_cfg);
        access(1,'h8040,'h80001000,r); // port 1 passive poll configuration
        access(1,'h8050,'h00086000,r); // descriptor, read 8 at 0x60
        access(1,'h8054,1,r);          // command submit
        access(1,'h8044,'h80000860,r); // explicit cache publication
        access(1,'h8060,-1,r);         // sticky flag clear
        access(1,'h0100,-1,r);         // native cached payload
        access(1,'h10080,-1,r);        // packed image alias
        access(1,'h12004,-1,r);        // sequence alias
        access(1,'h12104,-1,r);        // publication metadata alias
        // Both aligned CSR scratch words read as zero from the native host.
        // The bank sees neither access, even if the private CPU data is stale.
        access(0,'h8068,0,r); if (r!==0) $fatal(1,"host read UART scratch word 0");
        access(0,'h806c,0,r); if (r!==0) $fatal(1,"host read UART scratch word 1");
        access(0,'h8040,0,r); if (r!==initial_cfg) $fatal(1,"configuration changed");
        access(0,'h12004,0,r); if (r!==0) $fatal(1,"generation changed");
        access(0,'h12104,0,r); if (r[31]!==0) $fatal(1,"spurious publication");
        // Staging and mailbox admit host traffic while the CPU is idle.
        access(1,'h4100,'hca119eed,r);
        access(0,'h4100,0,r); if(r!==32'hca119eed) $fatal(1,"staging readback");
        access(1,'h103f00,'h2c002100,r);
        access(0,'h103f00,0,r); if(r!==32'h2c002100) $fatal(1,"mailbox readback");
        if(accepted_payloads!=1) $fatal(1,"expected one staging write");
        $display("PASS native host writes confined to staging/mailbox, CPU owns I2C control and publication");
        test_passed = 1;
        $finish;
    end
    initial begin repeat(4000) @(posedge clk); $fatal(1,"native guard watchdog"); end
endmodule
