# Open-source flow

`make ossbit` turns the Verilog into a Basys 3 bitstream with no Vivado.
Everything on this page was run and **verified on a real Basys 3**; what was not
verified is listed under [Limits](#limits).

```
Verilog ──yosys (synth_xilinx)──> top.json
        ──nextpnr-himbaechel (xilinx)──> top.fasm
        ──prjxray fasm2frames──> top.frames ──xc7frames2bit──> top_raw.bit
        ──flow/oss/xc7compress.py──> build/top_oss.bit        (about 1.41 MB)
        ──openFPGALoader──> JTAG load, or flash
```

The make targets are in `flow/oss/oss.mk`: `ossbit`, `ossprogram` (JTAG load into
volatile configuration memory, flash untouched), `ossflash` (write to flash and
read back to verify). The default `make` builds the firmware plus `ossbit`.

## Why the openXC7 fork

The original `gatecat/nextpnr-xilinx` has **no `STARTUPE2`** anywhere in its
source (checked), and `STARTUPE2` is the only way to drive the flash's CCLK pin
on 7-series, so no design that executes from the Basys 3 flash can be built
with it. Its fork `openXC7/nextpnr-xilinx` was archived with development moving
to **`openXC7/nextpnr`**. That one, used here (the `himbaechel` microarchitecture,
`xilinx` uarch), supports `STARTUPE2` (packing and FASM output), `MMCME2` (with
its table generator), `PLLE2`, `RAM64M`/`RAM128X1D`/`RAM32M`, `DSP48E1`, BRAM,
`CARRY4`, `IOBUF` and `BUFG`: everything this design instantiates.

The Basys 3's `xc7a35t` has no chipdb of its own: nextpnr aliases it to the
`xc7a50t` die (same silicon). The chipdb is therefore built for `xc7a50t`, while
`--device xc7a35tcpg236-1` still selects the package pinout from `prjxray-db`.

## Tool versions used

| Tool | Version / commit |
|---|---|
| yosys | 0.63 (Fedora package) |
| nextpnr (openXC7) | `ac59310`, 2026-11-07, with the `himbaechel/uarch/xilinx/meta` submodule at `8a3f5a0` |
| prjxray-db (openXC7) | `a8b0926`, 2026-10-26 |
| prjxray (openXC7) | `a5589d5`, 2026-11-03, with its submodules |
| openFPGALoader | v1.2.0 (`39bb588`) |
| iverilog / Verilator (simulation) | 12.0 / 5.046 |
| CMake, Ninja, g++ | 3.31, system, system |

## Setting it up

Everything lives under one prefix, `OXC7` (default `~/prog/openxc7`, override
with `make OXC7=...`). On Fedora, the packages needed beyond a normal build
environment (cmake, ninja, g++, boost-devel, python3-devel, libusb1-devel):

```
sudo dnf install yosys eigen3-devel pybind11-devel zlib-devel libftdi-devel \
                 hidapi-devel libgpiod-devel yaml-cpp-devel gflags-devel
```

Then, from `$OXC7`:

```
# nextpnr with the xilinx uarch, plus the chipdb for xc7a50t (builds it from prjxray-db)
git clone --depth 1 https://github.com/openXC7/nextpnr.git
git -C nextpnr submodule update --init --depth 1 himbaechel/uarch/xilinx/meta
git clone --depth 1 https://github.com/openXC7/prjxray-db.git
cmake -S nextpnr -B build-nextpnr -G Ninja -DARCH=himbaechel -DHIMBAECHEL_UARCH=xilinx \
      -DHIMBAECHEL_PRJXRAY_DB=$PWD/prjxray-db -DHIMBAECHEL_XILINX_DEVICES=xc7a50t \
      -DBUILD_GUI=OFF -DBUILD_TESTS=OFF -DCMAKE_BUILD_TYPE=Release
ninja -C build-nextpnr

# prjxray: the C++ bitstream writer, plus a python venv for fasm2frames
git clone --depth 1 https://github.com/openXC7/prjxray.git
git -C prjxray submodule update --init --depth 1
cmake -S prjxray -B prjxray/build -G Ninja -DCMAKE_BUILD_TYPE=Release
ninja -C prjxray/build
python3 -m venv venv
venv/bin/pip install pyyaml numpy intervaltree simplejson textx ordered-set pyjson5 scipy sympy
venv/bin/pip install -e prjxray/third_party/fasm -e prjxray/third_party/python-sdf-timing
venv/bin/pip install --no-deps -e prjxray

# the JTAG programmer
git clone --depth 1 https://github.com/trabucayre/openFPGALoader.git
cmake -S openFPGALoader -B build-ofl -G Ninja -DCMAKE_BUILD_TYPE=Release
ninja -C build-ofl
```

The expected layout (`flow/oss/oss.mk` reads exactly these paths): `nextpnr/`
and `build-nextpnr/`, `prjxray-db/`, `prjxray/` (built under `prjxray/build/`),
`venv/`, `openFPGALoader/` and `build-ofl/`. `fasm2frames` prints a warning that
it cannot import the fast Antlr parser and falls back to the slower pure-Python
one; that is harmless.

## What each stage does

- **yosys** runs `synth_xilinx -flatten -arch xc7 -top top` with the boot ROM
  image passed as a parameter (`chparam BOOTROM_INIT`), exactly as the Vivado
  script does. It emits `MMCME2_BASE`, `STARTUPE2`, `IOBUF`, `BUFG`, `DSP48E1`,
  `RAMB36E1` and LUT-RAM cells for nextpnr to place.
- **nextpnr** places and routes with `router2`, reading `board/basys3/basys3.xdc`
  for pins (`-o xdc=`). It derives the clock tree from the MMCM parameters (100
  MHz in, 1000 MHz VCO, 50 MHz out) and reports its own Fmax.
- **fasm2frames + xc7frames2bit** turn the FASM into configuration frames and a
  `.bit` that writes every frame, a fixed 2,191,964 bytes for this device.
- **`xc7compress.py`** shrinks that to 1,357,750 bytes in the current two-core
  build, see below.

## Bitstream compression

An uncompressed xc7a35t bitstream is ~94 KB larger than the 2 MB the flash layout
reserves below the app region, so a flashed one would overwrite the app's first
sectors and a later `make isp` would erase the bitstream's tail. Vivado avoids
this with `COMPRESS TRUE`; prjxray does not implement it.

`flow/oss/xc7compress.py` reproduces the mechanism with **multi-frame writes**.
It keeps everything `xc7frames2bit` wrote (header, start-up prologue,
finalisation) and replaces only the frame transfer:

- Of the part's 5408 frames (xc7compress enumerates them all from
  `part.json`, frame file or not), 2225 are all-zero in the current build
  -- the exact count varies with the design, it is whichever frames no
  enabled feature claims. One zero frame is loaded into
  the frame register with `FDRI`, `CMD=MFW` is issued, and each zero frame
  becomes a `FAR=<address>` write plus a 4-word `MFWR`.
- The other 3183 frames are written with explicit addresses in runs of
  consecutive frames (`CMD=WCFG`, `FAR`, one `FDRI` transfer), each run ending in
  one extra all-zero **pad frame**.

The frame model is the device's: FDRI data passes through a pipeline, frame *j*
is committed when frame *j+1* arrives and `FAR` then steps to the next address in
the same column order, so the **last frame of a transfer is never committed**.
That is why every run needs the pad frame, and why consecutive runs are split
wherever the next address is not `FAR`'s successor. The set of frame addresses
and their order come from `part.json` in `prjxray-db`.

The packet shapes (`FAR`, `MFWR` with 4 or 8 zero words, 12 NOPs after
`CMD=MFW`) were taken from a **Vivado-built compressed image of this same
device**, not from documentation: prjxray names the `MFWR` register but has
nothing that generates compressed streams. The stream carries no CRC word either way, so
there is nothing to recompute. Before writing, the tool replays its own output
through a model of the frame pipeline and refuses to write unless every frame of
the part ends up exactly as the `.frames` file says.

## Programming

```
make ossprogram     # JTAG load, volatile; flash untouched
make ossflash       # write to flash, read back and verify
```

`openFPGALoader` writes the flash through a small helper bitstream
(`spiOverJtag_xc7a35tcpg236.bit.gz`) that it looks for under `/usr/local/share`;
`oss.mk` points it at the copy in the `openFPGALoader` source tree with
`--bridge`, so no `make install` is needed. To start from a clean flash first:
`openFPGALoader -b basys3 --bridge <that file> --bulk-erase`.

The board enumerates as an FT2232: one channel is JTAG (used by
`openFPGALoader`), the other the UART (`/dev/ttyUSB1`, used by `tools/isp.py`).
On the development machine no extra udev rule was needed; if `openFPGALoader`
reports a permission error, add a udev rule for USB ID `0403:6010`.

## Verified on hardware

With the compressed image, on a Basys 3: configuration over JTAG, the MMCM
(100 to 50 MHz), `STARTUPE2` clocking the flash (JEDEC ID read back), UART
bootloader sync, erase/write/CRC-verify of an app over UART with the bitstream
left intact (flash read back), configuration from flash after a power cycle, and
an app executing in place from flash after a further power cycle.

## Limits

- **No timing sign-off.** nextpnr prints its own Fmax estimate (51.81 MHz in
  the current two-core build, a few MHz either way from run to run, against the 50 MHz target, in `build/oss/pnr.log`)
  instead of Vivado's WNS/WHS gate in
  `flow/vivado/build.tcl`, and ignores the xdc `set_false_path` lines.
- **No `CONFIG_*` properties.** `CFGBVS`, `CONFIG_MODE`, `CONFIGRATE` and
  `COMPRESS` in the xdc are ignored, so the flash is read in the power-on default
  mode (x1, slower) rather than SPIx4 at 33 MHz. It boots correctly, only slower.
- **Resource percentages are not trustworthy.** The totals nextpnr prints
  (for example 65,200 LUT sites) look like the `xc7a50t` die the part is aliased
  to, not the xc7a35t's real capacity, so its percentages are not the real
  ones. This is an inference from the numbers, not something checked in the
  source; use the yosys cell counts or a Vivado report for real utilisation.
- **Single board.** The part name `xc7a35tcpg236-1` is written in `oss.mk`; there
  is no board abstraction.
- **XADC and other hard blocks** this design does not use were not checked
  against the fork's support list.
