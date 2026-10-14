// bus_log.v - I/O bus logger on the dock's USB-UART (external-bus build)
//
// In EXTERNAL_BUS mode the BL616 serial port is otherwise unused, so this
// reports what the core sees on the Spectrum's I/O bus, 115200 8N1:
//
//   AYDBG                     once after configuration (bitstream check)
//   W pppp dd                 every I/O write: port, data
//   R pppp dd a               I/O read from an odd port (the ULA's even
//                             ports - keyboard scan - are skipped); data the
//                             core received; 'a' = the AY answered, '-' not
//   S ff cccc nn              about once a second: flags, I/O cycles since
//                             the last status line, events dropped
//
// Status flags ff: bit 0 AY enabled (key[1] toggle), 1 AY out of reset,
// 2 key[1] pin level, 3 CPU out of reset, 4 Z80 CLK edges seen.
//
// Events queue in a small FIFO; when the UART can't keep up (e.g. beeper
// loops hammering port 0xFE) they are dropped and counted.

module bus_log #(
    parameter CLK_HZ = 30_000_000,
    parameter BAUD   = 115_200
) (
    input  wire        clk,
    input  wire        reset_n,             // configuration reset only

    input  wire [15:0] addr,
    input  wire [7:0]  data_out,            // core -> bus (writes)
    input  wire [7:0]  data_in,             // bus -> core (reads)
    input  wire        m1_n,
    input  wire        iorq_n,
    input  wire        rd_n,
    input  wire        wr_n,
    input  wire        ay_answered,         // zx_ay rd_active

    input  wire        ay_on,
    input  wire        ay_reset_n,
    input  wire        key1,
    input  wire        cpu_reset_n,
    input  wire        clk_edge,

    output wire        tx
);
    // ---- capture: one event per I/O cycle, taken when IORQ releases ----
    wire io_cycle = !iorq_n && m1_n;
    reg         in_io = 1'b0;
    reg         cap_wr = 1'b0, cap_ay = 1'b0;
    reg  [15:0] cap_addr = 16'h0;
    reg  [7:0]  cap_data = 8'h0;
    reg  [15:0] io_count = 16'h0;

    localparam FIFO_W = 1 + 1 + 16 + 8;     // wr, ay, addr, data
    reg  [FIFO_W-1:0] fifo [0:15];
    reg  [3:0]  f_wr = 0, f_rd = 0;
    reg  [4:0]  f_cnt = 0;
    reg  [7:0]  drops = 8'h0;
    wire        f_pop;
    wire        status_take;                // status line being formatted
    wire        tx_start;                   // UART takes the next character

    wire event_done = in_io && !io_cycle;
    wire keep = cap_wr || cap_addr[0];      // skip ULA (even port) reads
    wire f_push = event_done && keep && (f_cnt != 5'd16);

    always @(posedge clk) begin
        if (io_cycle) begin
            if (!in_io) cap_ay <= 1'b0;
            cap_wr   <= !wr_n;
            cap_addr <= addr;
            cap_data <= !wr_n ? data_out : data_in;
            if (ay_answered) cap_ay <= 1'b1;
        end
        in_io <= io_cycle;
        if (event_done) io_count <= io_count + 1'b1;
        if (event_done && keep && f_cnt == 5'd16 && drops != 8'hFF)
            drops <= drops + 1'b1;
        if (f_push) begin
            fifo[f_wr] <= {cap_wr, cap_ay, cap_addr, cap_data};
            f_wr <= f_wr + 1'b1;
        end
        if (f_pop) f_rd <= f_rd + 1'b1;
        case ({f_push, f_pop})
            2'b10: f_cnt <= f_cnt + 1'b1;
            2'b01: f_cnt <= f_cnt - 1'b1;
            default: ;
        endcase
        if (status_take) begin
            io_count <= 16'h0;
            drops    <= 8'h0;
        end
    end

    // ---- status flags, sticky over each ~1 s window ----
    reg [24:0] sec_cnt = 25'd0;
    reg        clk_seen = 1'b0;
    reg        status_due = 1'b0;
    always @(posedge clk) begin
        sec_cnt <= sec_cnt + 1'b1;
        if (sec_cnt == CLK_HZ - 1) begin
            sec_cnt    <= 25'd0;
            status_due <= 1'b1;
        end
        if (clk_edge) clk_seen <= 1'b1;
        if (status_take) begin
            status_due <= 1'b0;
            clk_seen   <= 1'b0;
        end
    end

    // ---- line formatter ----
    function [7:0] hex(input [3:0] n);
        hex = (n < 10) ? 8'h30 + n : 8'h37 + n;
    endfunction

    // line buffer, 16 chars max, sent from index 0 up to len-1
    reg [8*16-1:0] line = 0;
    reg [4:0]      len = 0, idx = 0;
    reg            banner_done = 1'b0;
    wire           line_idle = (idx == len);

    wire [FIFO_W-1:0] ev = fifo[f_rd];
    assign f_pop       = line_idle && banner_done && !status_due && (f_cnt != 0);
    assign status_take = line_idle && banner_done && status_due;

    wire [7:0] flags = {3'b000, clk_seen, cpu_reset_n, key1, ay_reset_n, ay_on};

    // byte i of the line lives at line[8*i +: 8]
    always @(posedge clk) begin
        if (!reset_n) begin
            len <= 0; idx <= 0; banner_done <= 1'b0;
        end else if (line_idle) begin
            if (!banner_done) begin
                line <= {8'h0, 8'h0, 8'h0, 8'h0, 8'h0, 8'h0, 8'h0, 8'h0, 8'h0,
                         8'h0A, 8'h0D, "G", "B", "D", "Y", "A"};
                len <= 5'd7; idx <= 0; banner_done <= 1'b1;
            end else if (status_due) begin
                // "S ff cccc nn\r\n"
                line <= {8'h0, 8'h0, 8'h0A, 8'h0D,
                         hex(drops[3:0]), hex(drops[7:4]), " ",
                         hex(io_count[3:0]), hex(io_count[7:4]),
                         hex(io_count[11:8]), hex(io_count[15:12]), " ",
                         hex(flags[3:0]), hex(flags[7:4]), " ", "S"};
                len <= 5'd14; idx <= 0;
            end else if (f_cnt != 0) begin
                // "W pppp dd\r\n" / "R pppp dd a\r\n"
                if (ev[25])
                    line <= {8'h0, 8'h0, 8'h0, 8'h0, 8'h0,
                             8'h0A, 8'h0D,
                             hex(ev[3:0]), hex(ev[7:4]), " ",
                             hex(ev[11:8]), hex(ev[15:12]),
                             hex(ev[19:16]), hex(ev[23:20]), " ", "W"};
                else
                    line <= {8'h0, 8'h0, 8'h0,
                             8'h0A, 8'h0D, ev[24] ? "a" : "-", " ",
                             hex(ev[3:0]), hex(ev[7:4]), " ",
                             hex(ev[11:8]), hex(ev[15:12]),
                             hex(ev[19:16]), hex(ev[23:20]), " ", "R"};
                len <= ev[25] ? 5'd11 : 5'd13; idx <= 0;
            end
        end else if (tx_start) begin
            idx <= idx + 1'b1;
        end
    end

    wire tx_busy;
    reg  tx_strobe_q = 1'b0;                // busy rises one clock after strobe
    assign tx_start = !line_idle && !tx_busy && !tx_strobe_q;
    always @(posedge clk) tx_strobe_q <= tx_start;

    uart_tx #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) utx (
        .clk(clk), .reset_n(reset_n), .strobe(tx_start),
        .data(line[8*idx +: 8]), .tx(tx), .busy(tx_busy)
    );
endmodule
