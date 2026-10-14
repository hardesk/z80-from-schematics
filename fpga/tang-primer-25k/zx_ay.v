// zx_ay.v - ZX Spectrum 128-style AY-3-8912 on the rz80 core's own bus
//
// The FPGA *is* the Z80, so the AY snoops the core's registered bus pins
// directly instead of the J3 header, and answers IN 0xFFFD through the
// core's data_in mux (port 0xFFFD is odd, so the 48K ULA never drives it).
//
// Port decode is the 128K one, using partial address decoding:
//   OUT (0xFFFD) A15=1 A14=1 A1=0  BDIR=1 BC1=1  latch register number
//   OUT (0xBFFD) A15=1 A14=0 A1=0  BDIR=1 BC1=0  write register
//   IN  (0xFFFD) A15=1 A14=1 A1=0  BDIR=0 BC1=1  read register
// M1 excludes interrupt acknowledge. Like the 128K glue logic, BDIR/BC1
// are levels for the whole IORQ cycle, not pulses: every core bus output
// is a register in the same clock domain, so the decode cannot glitch.
//
// Clock (AY_CLK_FROM_CPU):
//   0 (default) a fixed AY_CLK_HZ (1.77345 MHz, the 128K's) from a 32-bit
//     phase accumulator on the sampler clock -- crystal-stable whatever the
//     host's Z80 CLK is (e.g. the RP2350 driver's 5 MHz). Error < 0.01 Hz;
//     ticks land on sampler edges (+-33 ns jitter on a 4.5 us tick).
//   1 Z80 CLK / 2, as wired in a real 128K (1.7734 MHz at 3.5469 MHz; 48K
//     timing gives 1.75 MHz like most 48K add-ons). The core's /8 prescaler
//     tick is then every 32 Z80 CLK edges.
//
// Output: ABC stereo (L = A + B/2, R = C + B/2, both scaled x2 to stay
// integer) and their mono sum, each as a first-order sigma-delta bitstream
// at the sampler clock (30 MHz). An RC low-pass on the pin is the DAC.

module zx_ay #(
    parameter CLK_HZ          = 30_000_000, // clk (sampler) frequency
    parameter AY_CLK_HZ       = 1_773_450,  // fixed AY input clock
    parameter AY_CLK_FROM_CPU = 1'b0,       // 1: AY clock = Z80 CLK / 2 instead
    parameter EDGES_PER_TICK  = 32          // Z80 CLK edges per prescaler tick
) (
    input  wire        clk,                 // core host clock (clk_sampler)
    input  wire        reset_n,             // Spectrum /RESET also resets the AY
    input  wire        clk_edge,            // one-cycle pulse per Z80 CLK edge
    input  wire        enable,              // 0: AY absent (decode off, silent)

    // core bus pins
    input  wire [15:0] addr,
    input  wire [7:0]  data_out,
    input  wire        m1_n,
    input  wire        iorq_n,
    input  wire        rd_n,
    input  wire        wr_n,

    output wire        rd_active,           // put rd_data on the core's data_in
    output wire [7:0]  rd_data,

    output wire        audio_l,
    output wire        audio_r,
    output wire        audio_mono
);
    // ---- port decode ----
    wire sel  = enable && !iorq_n && m1_n && addr[15] && !addr[1];
    wire bdir = sel && !wr_n;
    wire bc1  = sel && addr[14] && (!wr_n || !rd_n);

    // ---- AY prescaler tick (AY clock / 8) ----
    // Fixed: the accumulator overflows AY_CLK_HZ/8 times a second.
    localparam [63:0] PHASE_INC =
        (((64'd1 << 32) * AY_CLK_HZ) + 4 * CLK_HZ) / (8 * CLK_HZ);
    reg [32:0] phase = 33'd0;
    // From the CPU: one tick per EDGES_PER_TICK Z80 CLK edges.
    reg [$clog2(EDGES_PER_TICK)-1:0] edge_cnt = 0;
    reg ay_ce = 1'b0;
    always @(posedge clk) begin
        ay_ce <= 1'b0;
        if (!reset_n) begin
            edge_cnt <= 0;
            phase    <= 33'd0;
        end else if (!AY_CLK_FROM_CPU) begin
            phase <= {1'b0, phase[31:0]} + PHASE_INC[32:0];
            ay_ce <= phase[32];
        end else if (clk_edge) begin
            edge_cnt <= edge_cnt + 1'b1;
            if (edge_cnt == EDGES_PER_TICK - 1) begin
                edge_cnt <= 0;
                ay_ce <= 1'b1;
            end
        end
    end

    // ---- the chip ----
    wire [7:0] vol_a, vol_b, vol_c;
    wire [7:0] dout;
    wire       dout_en;
    ay8913_core #(.CHANNEL_OUTPUT_BITS(8)) ay (
        .clk      (clk),
        .rst_n    (reset_n),
        .ce       (ay_ce),
        .bdir     (bdir),
        .bc1      (bc1),
        .din      (data_out),
        .dout     (dout),
        .dout_en  (dout_en),
        .ioa_in   (8'hFF),                  // 128K keypad/RS232 port: nothing attached
        .iob_in   (8'hFF),
        .volume_A (vol_a),
        .volume_B (vol_b),
        .volume_C (vol_c)
    );

    // Registered readback. Combinationally, the core's data_in would depend
    // on its own bus outputs, and synthesis then folds the decode into the
    // core's data path (~1300 extra LUTs). One sampler clock of latency is
    // free: the core samples the bus several sampler clocks after IORQ.
    reg       rd_q = 1'b0;
    reg [7:0] rd_data_q = 8'hFF;
    always @(posedge clk) begin
        rd_q      <= dout_en;
        rd_data_q <= dout;
    end
    assign rd_active = rd_q;
    assign rd_data   = rd_data_q;

    // ---- ABC stereo mix and sigma-delta DACs ----
    // 2A+B and 2C+B peak at 765 of 1023 (10 bits); A+B+C peaks at 765 too.
    wire [9:0] mix_l    = {1'b0, vol_a, 1'b0} + {2'b00, vol_b};
    wire [9:0] mix_r    = {1'b0, vol_c, 1'b0} + {2'b00, vol_b};
    wire [9:0] mix_mono = {2'b00, vol_a} + {2'b00, vol_b} + {2'b00, vol_c};
    wire       dac_reset = !reset_n || !enable;

    pwm #(.VALUE_BITS(10)) dac_l (
        .clk(clk), .reset(dac_reset), .value(mix_l), .out(audio_l));
    pwm #(.VALUE_BITS(10)) dac_r (
        .clk(clk), .reset(dac_reset), .value(mix_r), .out(audio_r));
    pwm #(.VALUE_BITS(10)) dac_mono (
        .clk(clk), .reset(dac_reset), .value(mix_mono), .out(audio_mono));
endmodule
