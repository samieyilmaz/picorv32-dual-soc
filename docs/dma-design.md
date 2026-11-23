# DMA engine

A general-purpose DMA: four channels that move 32-bit words between memory and
the two SPI blocks' FIFOs while a core does something else. It knows nothing
about the display or the SD card; they are two users of it. This page is the
design, the rules a user must keep, and what was verified. The register
reference is [Peripherals](peripherals.md#dma-engine), the addresses are in the
[Memory map](memory-map.md), the code is `rtl/dma.v` and `rtl/arb3.v`, the
driver is `fw/sdk/hal/dma/dma.h`.

## What it is for, and what it does not do

The two SPI blocks already have FIFOs, so the wire runs at its floor (16 clocks a
byte) whoever feeds it. Before the DMA the CPU did the feeding: core 1 loaded
every display word and stored it into `TXW`, core 0 popped every SD word out of
`RXW`. The DMA takes that job. **It does not make a frame faster**: the display
side already runs 0.5 ms above the wire, and the SD side is limited by the card
and the driver, not by who moves the words. What it gives is a core that is free
while a block moves, and a mechanism the next peripheral can use without new RTL.
How much is free is measured, see [Measured](#measured).

## Where it sits

```
   core 0 tile            core 1 tile             DMA engine (rtl/dma.v)
   RAM heap cache         RAM heap cache          4 channels, one bus port
   (private)              (private)               registers: S_DMA 0x40040000
        |                      |                       |
        +------ uncore --------+-----------------------+
                |
   arb2 in front of every shared slave, EXCEPT these three, which have arb3
   (core 0, core 1, DMA round robin):
        SPI (display) -- SPI1 (SD card) -- mailbox RAM 8 KB
```

* **One bus port, three slaves reachable.** The engine reads and writes the two
  SPI blocks' `TXW`/`RXW` and the mailbox RAM (`0x60000000`, 8 KB), nothing else.
  A core's private RAM, its heap, the flash and every other peripheral are not on
  its bus at all, so a buffer a channel is to read or fill must be in shared
  memory (`__SHARED_BSS`, the lower 4 KB of the mailbox; the upper 4 KB is the IPC
  SDK's). `dma_reachable()` is the test a driver makes.
* **`rtl/arb3.v`** is `rtl/arb2.v` with a third master. Same transaction rule
  (the grant is held until the handshake), plain rotation (owner+1, owner+2,
  owner), no fixed priority. Checked by `make simarb3`: three always-asking masters
  complete within one transaction of each other, and a request never waits longer
  than the two others' transactions.
* **No new BRAM.** The mailbox RAM stays single-ported behind its arbiter; a
  true dual-port RAM was considered and left out (open-source inference of it was
  untried, and the engine moves a word every few tens of clocks at most, so it
  does not need a port of its own).
* **Cost.** The engine alone synthesises to 1084 LUTs and 485 flip-flops (yosys,
  stand-alone), each `arb3` to about 80 LUTs (three of them); BRAM is unchanged,
  40 of 50. Fmax fell from 64.75 MHz to 51-57 MHz
  against the 50 MHz clock: three builds of this design gave 57.0, 51.8 and 52.9
  MHz, the router is not deterministic across small edits, so read it as "meets
  50 MHz with a thin margin", not as a number. The first build's critical path
  ran through the engine's address mux into `arb3` (since fixed: the access
  address is a register); in the last one it is an older BRAM path.

## A transfer

One word is: READ (source address), a pause of one clock, WRITE (destination
address, the word the read returned), a pause of one clock. Channels take turns
a word at a time, round robin among those that are running and ready. The
pauses are not decoration: `TXW`/`RXW` count the bytes of one access and reset
when their strobe drops, so two accesses to them must not run together.

**Pacing.** A channel's `TREQ_SEL` names a data request, one of four levels the
SPI blocks export from their FIFO counters: TX has room for a whole word
(`tx_used <= 28`), RX holds a whole word (`rx_used >= 4`), each for the display
and the SD card. The request is looked at once, when a word starts. That is
enough because of the rule below: while a channel uses a FIFO nothing else may,
so a level that was up at the start is still up when the access lands (TX room
only falls by the channel's own writes, RX readiness only by its own reads). The
bus is never stalled waiting for a peripheral.

**Finishing.** `STATUS.DONE` after the last word, or `STATUS.ERR` if an access
was refused or the channel was aborted; both stay until the next `START`. With
`IRQ_EN` the channel raises `IRQ 8` on the core that started it, the pending bit
cleared by writing 1 to `INTR`. `CHAIN_EN` starts the channel `CHAIN_TO` on a
clean finish, with the finishing channel's owner (and the target's own
registers), which is how a second buffer follows a first without the CPU. One
rule comes with that: the engine copies no configuration, so a chained-to
channel must be fully programmed (SRC, DST, CNT and CTRL) before the chaining
channel can finish — a chain landing while the target is mid-reprogram starts
it with the new count and the stale CTRL, or, if the stale count is 0, an
instant spurious DONE. Program the ping-pong's other buffer first, then start
the channel that chains into it (`fw/sdk/hal/dma/dma.h` says the same).

## Authority

A channel acts for the core that wrote `START` (`STATUS.OWNER`). Every access it
makes is decoded with the same `slave_hit()` the cores use and checked against
**that core's** `ACCESS` bits (`rtl/soc.v`, "the DMA engine as a bus master"):
a channel started by a core that may not use SPI1 cannot reach SPI1 either. A
refused access is not forwarded to any arbiter; it is answered at once, the
channel stops with `ERR`, and nothing reaches the peripheral. No bus fault is
raised on either core (no core made the access). The mailbox RAM is open to both
cores, so it is open to the engine; its own registers are not reachable by it.

**Stopping core 1.** When core 1 is held in reset, the channels it started are
aborted, at a word boundary. Never in the middle of an access: an access, once
started, is held until it is answered (`arb2.v`'s rule, which the engine keeps
too), and a write to a channel's registers while it runs is ignored, so the
word in flight cannot have its address changed under it. Both are checked.

## Rules a user must keep

1. **One user per FIFO.** While a channel moves data through `TXW` or `RXW`,
   nothing else uses that block's FIFOs, not the CPU and not another channel.
   The pacing relies on it.
2. **Always pace a FIFO register.** A channel whose source or destination is
   `TXW`/`RXW` must set the matching `TREQ`. With `DMA_TREQ_NONE` an `RXW` read on an
   empty FIFO waits for bytes that may never come, and because the engine has
   one bus port that **stalls every channel**, not just that one; `ABORT` cannot
   help, it acts at a word boundary and this access never ends. (Found in
   simulation when the ownership check was removed: the refused channel's
   unpaced `RXW` read hung core 0's unrelated channel.) The engine does not guard
   against this.
3. **Shared memory, words only.** Addresses are word aligned, counts are words.
   The drivers send or receive a trailing partial word with the CPU.
4. **Configure while idle.** `SRC`/`DST`/`CNT`/the `CTRL` fields are accepted
   only when the channel is not running (a write to a running channel changes
   nothing, `ABORT` excepted). `CNT` 0 is a transfer of nothing and finishes at
   once.
5. **The last word is queued, not sent.** When a transmit channel finishes, its
   last words are in the TX FIFO. Wait for `SPI_STAT_BUSY` to clear before
   dropping chip select, exactly as after CPU `TXW` writes.

## The drivers

* `fw/devices/st7789` (`st7789_send_data`): a run of 64 bytes or more in shared
  memory and word aligned goes by DMA channel 2 (`ST7789_DMA_CH`); anything else
  is sent by the CPU as before (`lw` + `TXW` for aligned data, byte assembly
  otherwise). A transfer that fails is finished by the CPU from where the
  channel's own word count says it stopped.
* `fw/devices/sdspi` (`read_block_data`): a 512-byte block whose destination is
  in shared memory is received by DMA channel 1 (`SDSPI_DMA_CH`) after the same
  `RXN` that starts the clocks; the two CRC bytes are still read by the CPU. A
  failure resets the receive (`RXN` 0) and is reported as an I/O error with the
  stream closed. FatFs passes the caller's buffer straight through for a
  sector-aligned read, so a program that reads a file into a shared buffer gets
  the DMA path with no change; one that reads into private RAM (the `audio_dac`,
  FatFs's own window) is unchanged and the CPU moves it.
* Both count the cycles they spend waiting for a channel
  (`st7789_dma_wait_cycles()`, `sdspi_dma_wait_cycles()`). The wait is a sleep
  (`dma_wait_sleep()`, see below), so that is time the core is halted. Every
  measurement on this page up to "Waiting for a channel" was taken when it was still
  a poll, so "waiting" there means spinning.

## Verification

| Test | What it covers |
|---|---|
| `make simarb3` | the 3-master arbiter: fairness, the transaction lock, data and ready to the right master; saturated and random. Two mutations (fixed priority, no lock) fail it |
| `make simdma` | the engine against a mock bus whose DREQs are real FIFO levels: memory to memory with INC and the interrupt to the starting core, DREQ gating both ways, two channels at once and that they take turns, a chain, a refused read and write, abort, core 1's channels aborted and core 0's untouched, never cutting an access in half, config writes to a running channel ignored, `CNT` 0, wrong byte strobes, a reserved `TREQ`; plus per-clock invariants (an access is held until answered and does not change, no two accesses back to back). Ten mutations are caught |
| `make simdual`, mode 4 | `dma_test.c` on the real SoC with both cores: memory to memory, a chain, 1 KB to the display wire while the CPU hammers the same RAM, an SD block from SPI1 into memory, one refused access per core. Three mutations (ownership check off, interrupt to the wrong core, arbiter lock off) are caught |
| `make simsd` | the SD driver's DMA path and display sink against the software card on the host, including failed transfers (the SoC-level images for the SD driver and for the card-to-display stream were removed; see [Verification status](verification.md)) |

## Measured

On the board (Basys 3), `dualslide_prof` (the two-core slideshow, since removed), the display's chunks and the SD
blocks both going through DMA (the buffers are in the mailbox RAM):

| | CPU moves the words (`lw` + `TXW`, `RXW` pops) | DMA |
|---|---|---|
| frame | 45 ms | **45 ms** |
| core 1, `draw` | 37.4 ms | 37.6 ms, of which **35.7 ms waiting for the channel** |
| core 0, `f_read` | 42.2 ms | 42.7 ms, of which **36.8 ms waiting for the channel** |
| core 1 waiting for data | 6.0 ms | 6.3 ms |

The frame time did not move, as predicted: the SD side limits it and who moves the
words changes nothing there. What changed is how long a core spends doing it.
Core 1 is in the display driver for 37.6 ms a frame and only ~1.9 ms of that is
the CPU's own work (the channel does the rest); with the `lw` loop it was feeding
the FIFO the whole time (about 40% busy by the loop's instruction count, an
estimate, not measured). Core 0's `f_read` is 5.9 ms of FatFs, token waits, CRC and
commands around 36.8 ms of waiting for the block's DMA. Counting the waits for a
free buffer and for data as well, a core could be doing something else for about
38 of the frame's 45 ms (core 0) and 42 (core 1).

One core, same hardware: a variant of the slideshow with its chunk buffer in the
mailbox RAM (since removed; the `slideshow` example now streams directly, below), so
both drivers use DMA and the single core waits for them one after the other, takes **78 ms a frame, the same as the CPU path**, of
which it waits 36.8 ms for the SD channel and 34.4 ms for the display channel:
71.2 ms waiting, ~6.8 ms its own work (9%). Serial read-then-draw stays serial; DMA
does not overlap them, the second core does.

Per frame, where each configuration's core time goes (core-ms: the frame times the
number of cores; "own" is the CPU doing work, "channel" the wait for a DMA
channel (a poll when these were measured), "other" waiting for the other core's buffer or data):

| | frame | core-ms | CPU own | waiting for a channel | other waits |
|---|---|---|---|---|---|
| one core, CPU moves (the former `slideshow`) | 78 | 78 | 78 (100%) | 0 | 0 |
| one core, DMA through a buffer (variant, removed) | 78 | 78 | 6.8 (9%) | 71.2 (91%) | 0 |
| two cores, CPU moves (`dualslide`, removed) | 45 | 90 | ~81 (90%) | 0 | ~7.5 |
| two cores, DMA (`dualslide_prof`, removed) | 45 | 90 | ~9.4 (10%) | 72.5 (81%) | ~7.6 (8%) |
| **one core, card straight to the display** (`slideshow`) | **39** | 39 | **~2.2 (6%)** | 36.8 (94%) | 0 |

The one-core CPU row's split (read ~42, draw ~37) is the two-core program's figures,
not measured in the former `slideshow`, which printed only the total; the other three rows are
measured (the two-core CPU row from the earlier `lw` run). Channel waits stand for
the channel's active time, to within the poll's granularity. The channels'
activity is the same in both DMA rows, ~36 ms each on the wire (floor 36.9 ms); in
the one-core case they run one after the other, in the two-core case side by side.

### The card straight to the display

A channel with SPI1's `RXW` as its source and the display's `TXW` as its destination
moves a block without it ever being in RAM. The SD driver does this when a block is
read into `SDSPI_DISPLAY_SINK` (sdspi.h): a pointer *value* that is not memory,
which FatFs, handing whole sectors to `disk_read()` with the pointer advanced, passes
through untouched. A program streams an image with

```
st7789_image_begin();
st7789_stream_begin();                          // panel selected for data
f_read(&file, SDSPI_DISPLAY_SINK, size, &got);  // card -> display, block by block
st7789_stream_end();                            // last words out, CS released
```

and reading and drawing become one pass on one core. The CPU still handles what is
not pixel data: each block's data token, the `RXN` that starts the clocks, and the CRC
(only the 512 data bytes are moved by the channel, so none of those reach the
panel). Reads FatFs makes into its own buffers in between -- its FAT sectors -- are not
diverted, only the sink range is.

Measured: **39 ms a frame on one core**, 94% of it waiting for the channel (the
wire floor is 36.9 ms), faster than the two-core version because it also drops the
per-1-KB `f_read` calls, the buffer hand-offs and the cross-core synchronisation,
and the display showed the images correctly. Cautions: the file must be read from
offset 0 in whole sectors (the unaligned head and tail FatFs copies out of its own
window would otherwise be written through the sink pointer); the channel is paced
only by the SD side, and a write that finds the display's TX FIFO full waits for room
(bounded, that FIFO drains by itself at the rate the card fills the other); the
panel's chip select stays low across the card's token and CRC gaps between blocks,
which the ST7789 tolerates. A second pacing input per channel would make the TX side
explicit; it was not needed.

### Waiting for a channel

The waits above were polls: the core spun on `STATUS.BUSY`, available time rather than
used time. The drivers now start their channel with `DMA_CTRL_IRQ_EN` and sleep in
`dma_wait_sleep()` (`fw/sdk/hal/dma/dma.h`): the core halts in `waitirq`, which returns
when any interrupt line is pending, masked or not. The channel's line is a *level* --
high from its finish until `INTR` is cleared -- so a finish that comes before the
sleep is not lost (the line is already up and the `waitirq` returns at once), and no
handler is needed: `IRQ 8` stays masked. The timeout is the core's one-shot timer, set
and restored the way `deadline_sleep()` (`fw/sdk/hal/delay/delay.c`) does it (so a program that relies on its own
timer tick must not expect it served while a wait like this sleeps); a timed-out
channel is aborted and its abort-finish interrupt acknowledged. A program that wants the
core for something else issues the transfer with `dma_start()`, does its work, then
calls `dma_wait_sleep()`; the wait returns at once if the transfer is over.

Verified in `dualcore_dma` (mode 4): a block received by DMA while the core sleeps shows
the core touching the DMA registers 3 times in 8,558 clocks, against ~80 when the
`__WFI()` is removed (the testbench fails then), and a channel that can never run times
out after 1 ms (within 45,000-250,000 clocks) still BUSY, then aborts cleanly. Removing
the acknowledgement or the timeout alarm is caught as well.

`dualcore_dma` (the engine on both cores: copy, chain, interrupt routing to the
starting core, a refused access for each core, 1 KB to the display while the CPU
hammers the same mailbox RAM, an SD block compared with the CPU's own read) gave
0x600D on the board.

Seen on the first board run of the DMA path: it worked without changes, the display
showed the images correctly, and the three DMA-specific failure modes the
simulation had been built to catch (a refused access, a stalled FIFO register, an
access cut in half) did not occur.
