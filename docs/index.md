---
title: Home
hide:
  - toc
---

# PicoRV32 execute-in-place SoC

A dual-core **RISC-V soft-core system** for the Digilent Basys 3. Both cores run
their code **in place out of the board's QSPI flash**, through a small read-only
cache, and the app is uploaded over the USB-UART by a **bootloader that is hardware,
not software**: no CPU is involved in booting until the boot decision is final.

<div class="grid cards" markdown>

-   :material-chip:{ .lg .middle } **Two identical cores**

    ---

    Two `picorv32` tiles (rv32im, IRQ, timer), each with its own RAM, heap and flash
    cache. They share the peripherals, a mailbox RAM and an IPC block with locks,
    FIFOs and a doorbell.

    [:octicons-arrow-right-24: Dual-core design](dual-core-design.md)

-   :material-memory:{ .lg .middle } **Execute in place**

    ---

    `.text` and `.rodata` stay in the flash for the program's whole life. Each core
    fetches through an 8 KB, 4-way `flash_cache`; the flash is never written at run time.

    [:octicons-arrow-right-24: Flash cache](flash-cache.md)

-   :material-usb-flash-drive:{ .lg .middle } **Hardware bootloader**

    ---

    `rtl/boot/bootfsm.v` owns the UART and the flash pins while both CPUs are held in
    reset. It programs the app (CRC-verified) and only then releases core 0.

    [:octicons-arrow-right-24: In-system programming](in-system-programming.md)

-   :material-swap-horizontal:{ .lg .middle } **DMA engine**

    ---

    Four channels move words between the mailbox RAM and the SPI FIFOs, paced by
    the FIFOs' own levels, with the authority of the core that started them.

    [:octicons-arrow-right-24: DMA engine](dma-design.md)

</div>

## The system at a glance

![Block diagram of the SoC](assets/diagrams/system.en.svg)

## Quick start

```bash
make firmware       # every fw/examples/<name> program + the trampoline ROM image
make bit mcs        # bitstream with Vivado  -> build/top.bit, build/top.mcs
make program        # write it to the flash over JTAG
make isp APP=blink  # upload an app over UART; press btnC when prompted
make simisp         # end-to-end test (plus simcache, simdual, simseg7, ...)
```

Starting from a blank machine? Follow [Getting started](getting-started.md). All
make targets are in [Build and program](build.md).

## Where to read next

| If you want to… | Read |
|---|---|
| understand the whole design | [Architecture](architecture.md) |
| find an address or a register | [Memory map](memory-map.md), [Peripherals](peripherals.md) |
| see what happens between power-on and `main()` | [Boot and flash layout](boot-and-flash.md) |
| write a program | [Software](software.md) |
| write a two-core program | [Dual-core design](dual-core-design.md) |
| change the RTL, and know which tests to re-run | [Verification status](verification.md) |
| know what the design does not do | [Limitations](limitations.md) |

!!! info "Verified on the board"
    Booting from the flash, the UART bootloader, the examples (except `audio_dac`,
    which needs a DAC) and the two-core test images have run on a Basys 3 Rev D. What is tested in
    simulation and what only on hardware is listed in [Verification status](verification.md).
