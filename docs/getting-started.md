# Getting started from nothing

A checklist for rebuilding this project on a fresh Linux machine and a Basys 3.
Each step points at the page that explains it.

## What you need

- A **Digilent Basys 3** (the project was developed on a Rev D, whose flash is a
  Macronix MX25L3233F, JEDEC ID `0xC22016`) and a micro-USB cable.
- A Linux PC.
- Optional Pmod hardware for some examples: an ST7789 display on JA, an SD card
  and an MCP4725 DAC on JB (see [Peripherals](peripherals.md)).

## Board setup

- Jumper **JP1 in the QSPI position**, so the FPGA configures itself from the
  flash at power-on. (JTAG position makes the board wait for a programmer.)
- The micro-USB port labelled PROG/UART is the only cable needed. It enumerates
  as one FT2232 with two serial-port-like channels: JTAG (used by
  `openFPGALoader`) and the UART at `/dev/ttyUSB1` (used by `tools/isp.py`; pass
  `PORT=...` to `make` if yours differs).
- **btnC** is the reset button. A reset restarts the boot ROM and reopens the
  bootloader's 2 s window for `make isp`.

## Host software

| For | Needs | Used by |
|---|---|---|
| firmware | an rv32im/ilp32 bare-metal GCC; CMake >= 3.20; make; Python 3 | `make firmware` ([Software](software.md#toolchain)) |
| firmware with `printf`/`malloc` | newlib-nano built for the same target | `heap`, `slideshow`, `audio_dac` |
| simulation | iverilog (12.0 tested), Verilator >= 5 (`--timing`; 5.046 tested) | `make sim*` |
| bitstream | yosys, the openXC7 nextpnr, prjxray, a Python venv | `make ossbit` ([Open-source flow](open-source-flow.md#setting-it-up)) |
| programming | openFPGALoader | `make ossprogram`, `make ossflash` |
| app upload | Python 3 with `pyserial` | `make isp` ([In-system programming](in-system-programming.md)) |

Vivado is **optional**: `make bit mcs program` is an alternative flow that needs
it (see [Build and program](build.md)); the default `make` does not.

## Order of steps

1. **Check the host tools without a board.** `make simcache simarb simgpio
   simbusfault simseg7 simspi simgpioout simi2c simipc simarb3 simdma simsd simisp simdual` should print `RESULT: PASS` for each
   (`simisp` simulates the whole SoC running the real bootloader, about 8 s;
   `simdual` runs both cores of the SoC on seven real firmware images, a few
   seconds more), and
   `python3 tools/isp.py --selftest` should print `PASS`. See
   [Verification status](verification.md).
2. **Build.** `make` builds every firmware image under `build/fw/` and the
   bitstream `build/top_oss.bit` (about 1.5 minutes for the bitstream).
3. **First run, nothing persistent.** Plug in the board, switch it on, then
   `make ossprogram`. This loads the bitstream into volatile configuration memory
   and leaves the flash alone. With no app in the flash the bootloader stays a
   programmer and **LD14 blinks**.
4. **Upload an app.** `make isp APP=blink`, then press **btnC** when asked. A
   good run ends in `CRC OK` and the LEDs start walking (the output also
   shows the flash's JEDEC ID, `0x1620c2` on the Rev D).
5. **Make it persistent.** `make ossflash` writes the bitstream to the flash and
   reads it back to verify. Power-cycle the board: it configures itself, runs the
   bootloader for 2 s, then starts the app from the flash.

If a step fails, [Bring-up notes](bring-up.md) lists the board-level gotchas
found so far, and [Boot and flash layout](boot-and-flash.md) explains the boot
sequence and why LD14 blinks.

## Where to go next

| To... | Read |
|---|---|
| understand the whole design | [Architecture](architecture.md) |
| find a register or an address | [Memory map](memory-map.md), [Peripherals](peripherals.md) |
| write a program | [Software](software.md) |
| change the RTL | [Architecture](architecture.md), then [Verification status](verification.md) for the tests to re-run |
| know what the design does not do | [Limitations](limitations.md) |
