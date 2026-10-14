# RZ80 on the Tang Primer 25K — BASIC over UART

Deploys the rz80 core to a [Sipeed Tang Primer 25K](https://wiki.sipeed.com/hardware/en/tang/tang-primer-25k/primer-25k.html)
(Gowin **GW5A-LV25MG121NES**, Arora-V, 50 MHz crystal) running
**NASCOM BASIC 4.7** (RC2014 build) with the console on the dock's BL616
USB-UART at **115200 8N1**.

> Naming: Sipeed's 25K-LUT Tang board is the *Primer* 25K — the Nano
> line tops out at 20K. openFPGALoader knows it as `tangprimer25k`.

    make venv     # once: python venv + pip toolchain (see below)
    make          # bitstream -> build/top.fs
    make prog     # load to FPGA SRAM   (openFPGALoader, volatile)
    make flash    # write to SPI flash  (persistent)

Then connect a terminal to the dock's USB serial port:

    screen /dev/cu.usbserial-* 115200      # macOS; Ctrl-A K to quit

Press Enter at the `Memory top?` cold-start prompt and you're at
`Z80 BASIC Ver 4.7c` / `Ok`. The **H10 push-button** (key[0]) resets the
Z80 — RAM survives, so you get the ROM's warm-start `C|W` prompt.

## Differences from the IcePi Zero port

Same SoC (it shares `uart.v` and `hex2mem.py` with
[`../icepi-zero`](../icepi-zero/README.md); see that README for the
memory map, ACIA shim, and 68B50 RIE/TIE interrupt semantics). Board
deltas only:

| | IcePi Zero | Tang Primer 25K |
|---|---|---|
| FPGA | Lattice ECP5 LFE5U-25F | Gowin GW5A-LV25MG121NES |
| Clock | 50 MHz on M1 | 50 MHz on E2 (same /4 → Z80 at 6.25 MHz) |
| UART pins | K15/K16 (FT231X) | C3 (TX) / B3 (RX) to the BL616 |
| Buttons | active **low** (pull-ups) | active **high** (pull-downs), H10 = reset |
| LEDs | 5 user LEDs | none on the dock (no led port) |
| P&R | nextpnr-ecp5 + ecppack | nextpnr-himbaechel + apycula `gowin_pack` |
| Bitstream | `top.bit`, `-b icepi-zero` | `top.fs`, `-b tangprimer25k` |

## Toolchain — venv, no system packages

`make venv` pip-installs the whole open Gowin flow into `.venv/`:
`yowasp-yosys` (`synth_gowin -family gw5a`),
`yowasp-nextpnr-himbaechel-gowin` (WASM place & route), and
[`apycula`](https://github.com/YosysHQ/apicula) (Project Apicula's
`gowin_pack` bitstream writer — GW5A/Arora-V support incl. BSRAM landed
in 2024-2025). Flashing is the one native tool: `openFPGALoader`
(`brew install openfpgaloader`).

Like the ECP5 port, synthesis runs `proc; async2sync` first (FF
init-value vs async-reset conflict) and sources are staged into
`build/` for the YoWASP sandbox.

## AY-3-8912 sound (external-bus build)

`zx_ay.v` adds a ZX Spectrum 128-compatible AY to the `EXTERNAL_BUS=1`
build, so a 48K Spectrum with this board in its CPU socket plays 128K
AY music. The chip is rejunity's AY-3-8913 core
(`../third_party/ay-3-8913`, a git submodule — clone with
`--recursive` or run `git submodule update --init`).

| | |
|---|---|
| Ports | `OUT (0xFFFD)` select register, `OUT (0xBFFD)` write, `IN (0xFFFD)` read (128K partial decode: A15, A14, A1) |
| Clock | fixed 1.77345 MHz (the 128K's AY clock) from the crystal, whatever the host's Z80 CLK — e.g. the RP2350 driver's 5 MHz. `make AY_CLK_FROM_CPU=1` uses Z80 CLK / 2 instead, as wired in a real 128K |
| Readback | answered inside the FPGA; J3's data bus is never driven on reads. Unused register bits read as 0, like a real AY |
| key[1] (H11) | toggles the AY on/off (starts on; no visible feedback — the bus log's status shows it) — use *off* on a 128K/+2 or with an AY add-on, which already answer these ports |
| Build switches | `AY_ENABLE` (`top.v`); `make AY_STEREO=1` for ABC stereo |

Audio leaves as two 30 MHz sigma-delta bitstreams (0/3.3 V) on one dock
PMOD:

| PMOD pin | Ball | `AY_STEREO=0` (default) | `AY_STEREO=1` |
|---|---|---|---|
| 1 (IO0) | D11 | `audio_l` = A + B + C | `audio_l` = A + B/2 |
| 2 (IO1) | G11 | `audio_r` = A + B + C | `audio_r` = C + B/2 |
| 5, 11 | — | GND | GND |

**MuseLab PMOD-AUDIO v1.2** (iCESugar, "MUSE" silk) plugs straight in. Its
speaker amp (PAM8403) is fed from pin 1 only, through the volume pot and
1 µF + 22 kΩ; the right channel's input parts are not fitted. That's why
the default puts the full mono mix on both pins. Its 3.5 mm jack is wired
directly to pins 1/2 with no filter, so treat it as a raw bitstream, not
a headphone or line output.

**Stereo amplifier** (`make AY_STEREO=1`): no active circuit is needed,
only a passive RC low-pass and a DC-blocking capacitor per channel into
the amp's line input (RCA / 3.5 mm, or the L/R/GND input pads of a
PAM8403/TPA31xx board):

    pin 1/2 ──[1 kΩ]──┬──[1 µF]──> amp L / R in    fc ≈ 16 kHz
                      │                            (2 × 1 kΩ/10 nF stages
                    [10 nF]                         for less hiss)
                      │
    PMOD GND ─────────┴──────────> amp input GND

Peak level is about 2.5 Vpp, which is hot for a line input; start with
the amp's volume low. Never drive a speaker from a PMOD pin directly, and
never ground the speaker minus of a class-D (bridged) amp.

### Bus log on the USB serial port

Built with `make BUS_LOG=1` (off by default), the external-bus build sends
a log of the Spectrum's I/O bus (`bus_log.v`) on the dock's USB-UART
(115200 8N1). Keep it for debugging: software that polls I/O in a tight
loop (the 128K editor) keeps it at full rate, and that has stalled the
dock's BL616 USB bridge until the dock was replugged.

    AYDBG              once after configuration — the bitstream is running
    W pppp dd          every I/O write (port, data)
    R pppp dd a|-      reads from odd ports; a = the AY answered
    S ff cccc nn       ~1/s: flags, I/O cycles/s, dropped events

Flags `ff`: bit 0 AY on (key[1]), 1 AY out of reset, 2 key[1] level,
3 CPU out of reset, 4 Z80 CLK seen. Idle at the BASIC prompt it reads
`S 1B 0190 00` — 400 I/O cycles/s is the ROM's keyboard scan (the
ULA's even ports aren't logged). The AY's registers clear on every
Spectrum reset, like the real chip.

    screen /dev/cu.usbserial-*1 115200

Quick check from BASIC (≈554 Hz tone on A, then read R8 back → 15;
silence with `OUT 65533,8: OUT 49149,0`):

    OUT 65533,7: OUT 49149,62
    OUT 65533,8: OUT 49149,15
    OUT 65533,0: OUT 49149,200
    OUT 65533,1: OUT 49149,0
    OUT 65533,8: PRINT IN 65533

## Simulation

    make sim        # Verilator, fast serial (~seconds)
    make sim_real   # true 115200 pacing — exercises the ROM's
                    # interrupt-driven TX (TIE) path
    make sim_ay     # Icarus: EXTERNAL_BUS=1 top against a Spectrum bus
                    # model — AY ports, readback, pitch, mono and stereo
                    # mix; and again with the AY built out (AY_ENABLE=0)

Script: answer `Memory top?`, `PRINT 123+456` → `579`, press key[0]
with a bouncy release, expect the warm-start `C|W` prompt, answer `W`,
expect `Ok`.

## Known issue: stock BL616 debugger firmware vs openFPGALoader

On this dock the JTAG probe is a BL616 MCU *emulating* an FT2232, and
Sipeed's stock emulation firmware corrupts long JTAG shifts: IDCODE
reads fine, but every SRAM configuration ends `FAIL` with status
`CRC Error + ID Verify Failed` — even loading Sipeed's own prebuilt
bitstreams ([openFPGALoader #539](https://github.com/trabucayre/openFPGALoader/issues/539)
is the same signature). JTAG frequency, openFPGALoader master, and the
GW5A footer-checksum PR make no difference; the corruption is
deterministic.

Fix (verified on this board): update the dock's debugger firmware per
[Sipeed's procedure](https://wiki.sipeed.com/hardware/en/tang/common-doc/update_debugger.html) —
short the `3V3` & `TDO` test points (underside, "Debugger" pad group by
the corner mounting hole) while plugging USB so the BL616 enumerates as
`/dev/cu.usbmodem*`, then flash Sipeed's
`bl616_fpga_partner_25kDock.bin` (release 2025030317). No DevCube GUI
needed — the pip-installable CLI works from macOS:

    .venv/bin/pip install bflb-iot-tool
    .venv/bin/bflb-iot-tool --chipname bl616 --interface uart \
        --port /dev/cu.usbmodem* --baudrate 2000000 \
        --addr 0x0 --firmware bl616_fpga_partner_25kDock.bin --single

Replug normally afterwards; the debugger's USB serial number becomes
the firmware release id, so the tty paths change (e.g.
`/dev/cu.usbserial-20250303171` for the UART console). With the
updated firmware, `make prog` reports `DONE` and BASIC comes up —
verified: 10 MHz Z80, banner, arithmetic, RUN loop at ~770 lines/s,
Ctrl-C BREAK. (Alternative: the open-source
[bl616_dirtyjtag](https://github.com/pepijndevos/bl616_dirtyjtag)
firmware, which openFPGALoader supports natively.)

## Variants

    make ROM_HEX=../../tests/basic/tinybasic_1k.hex   # 1K Tiny BASIC
