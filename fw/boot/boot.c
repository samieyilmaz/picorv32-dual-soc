/* UART in-system programmer bootloader -- entered directly at
 * PROGADDR_RESET (BOOTROM_BASE, the boot ROM) by startup_boot.S. For up to
 * BOOT_WAIT_CYCLES it listens on the UART for the host's sync burst; if it
 * syncs, it services the wire protocol below until a 'G' jumps to the app.
 * Otherwise -- or if the app region looks erased -- it jumps to (or stays
 * waiting to program) the app at APP_ENTRY_ADDR itself.
 *
 * The exact wire protocol (sync bytes, ACK/NAK, command layout, CRC32) is
 * a hard contract shared with tools/isp.py and sim/tb_isp.v -- see
 * docs/in-system-programming.md's "Wire protocol" section. Every byte on
 * the wire is little-endian.
 *
 * Flash is only ever touched through flash_spi.c's bitbang driver -- this
 * file never reads the memory-mapped flash window, so flash_cache stays
 * cold the whole time the bootloader runs (see docs/flash-cache.md, and
 * docs/in-system-programming.md's restatement of the invariant).
 */

#include <stdint.h>
#include "picorv_soc.h"
#include "flash_spi.h"
#include "uart.h"
#include "delay.h"

/* ---- timing ------------------------------------------------------------- */

/* 2 s at 50 MHz. There is no separate sim-timing bootloader build -- sim/
 * tb_isp.v waits out this real window too (wait_for_sync() polls the UART
 * concurrently with this timeout, so the testbench never actually has to
 * sit through the full 2 s to make its point; see its check1_no_sync). */
#ifndef BOOT_WAIT_CYCLES
#define BOOT_WAIT_CYCLES 100000000u
#endif

/* 20 ms at 50 MHz: once a command letter has been read, every remaining
 * byte of that frame must arrive within this many cycles of the previous
 * one, and after a NAK the line must fall silent for this long before the
 * command loop resumes. sim/tb_isp.v's FRAME_IDLE_CYCLES/POST_NAK_IDLE_CYCLES
 * must track this value exactly, since it is the real one used everywhere
 * (no separate sim-timing override any more). Protects against a dropped
 * byte or a corrupted length silently turning payload bytes (or a resent
 * frame) into a stray command -- e.g. a stray 'E' or 'G' inside misread
 * data. */
#ifndef FRAME_IDLE_CYCLES
#define FRAME_IDLE_CYCLES 1000000u
#endif

/* ---- protocol constants -------------------------------------------------- */

#define ACK 0x06u
#define NAK 0x15u

/* Rolling 4-byte sync match; see wait_for_sync(). */
#define SYNC_PATTERN 0xA55AC33Cu

/* Confirmation payload for 'F' (full-chip erase): the four bytes
 * 'E','R','A','S' as they sit on the wire, little-endian assembled.
 * 'F' is the one command whose effect cannot be undone and whose target
 * is the whole device, bitstream included -- not just the app region --
 * so a bare command letter is not enough. A stray 'F' (or any wrong
 * magic) is NAK'd and drained exactly like any other bad frame. */
#define ERASE_ALL_MAGIC 0x53415245u

/* The app region is CPU-address-relative (off 0 == CPU FLASH_BASE); the
 * +2 MB bias to a physical flash address is the same one rtl/soc.v's
 * FLASH_PHYS_BASE parameter applies to the memory-mapped window.
 *
 * FLASH_PHYS_BASE is normally supplied by fw/boot/CMakeLists.txt (BOOT_DEFS,
 * derived from fw/CMakeLists.txt's FLASH_OFFSET) so this file restates
 * nothing; the literal below is only a fallback for a standalone build with
 * no -D at all, mirroring how BOOT_WAIT_CYCLES/FRAME_IDLE_CYCLES above are
 * handled. Must still agree with rtl/soc.v's FLASH_PHYS_BASE and the linker
 * script's FLASH origin by hand. */
#ifndef FLASH_PHYS_BASE
#define FLASH_PHYS_BASE  0x00200000u
#endif

/* APP_REGION_SIZE (a window SIZE) and FLASH_PHYS_BASE (a window BASE) are
 * numerically equal today -- both 2 MB -- but that is coincidence, not a
 * relationship: one is "how big", the other is "where". Do NOT assume a
 * change to one implies the other; tools/isp.py's MAX_IMAGE is the SIZE
 * counterpart of this constant, at isp.py's own base counterpart -- see the
 * comments there. */
#define APP_REGION_SIZE  0x00200000u

/* Physical address of the app's Reset_Handler -- CPU APP_ENTRY_ADDR
 * through the same bias. Both it and FLASH_BASE come from picorv_soc.h,
 * so the CPU-side window base is not restated here. Read directly over
 * bitbang SPI (no flash-window access) to decide whether a valid app is
 * present. */
#define APP_CANARY_PHYS  (FLASH_PHYS_BASE + (APP_ENTRY_ADDR - FLASH_BASE))

#define LD_WAIT (1u << 14)   /* LD14: lit while waiting for sync, blinks if stuck */

static inline void reply(uint8_t b)
{
    UART->DATA = b;
}

/* Blocks until a byte arrives, but no longer than FRAME_IDLE_CYCLES since
 * the call -- used only once a frame is in progress (after a command
 * letter), per the receive-timing rule above. Returns -1 on timeout. */
static int recv_byte(void)
{
    deadline_t d = deadline_start_cycles(FRAME_IDLE_CYCLES);
    int c;

    while ((c = uart_getc()) < 0)
        if (deadline_expired(d))
            return -1;
    return c;
}

static int recv_bytes(uint8_t *buf, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        int c = recv_byte();
        if (c < 0)
            return -1;
        buf[i] = (uint8_t)c;
    }
    return 0;
}

static int recv_u32(uint32_t *out)
{
    uint8_t b[4];
    if (recv_bytes(b, 4) < 0)
        return -1;
    *out = (uint32_t)b[0] | ((uint32_t)b[1] << 8) |
           ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
    return 0;
}

static int recv_u16(uint16_t *out)
{
    uint8_t b[2];
    if (recv_bytes(b, 2) < 0)
        return -1;
    *out = (uint16_t)((uint32_t)b[0] | ((uint32_t)b[1] << 8));
    return 0;
}

static void send_u32(uint32_t v)
{
    UART->DATA = (uint8_t)v;
    UART->DATA = (uint8_t)(v >> 8);
    UART->DATA = (uint8_t)(v >> 16);
    UART->DATA = (uint8_t)(v >> 24);
}

/* Every NAK path in the command handlers below goes through here instead
 * of a bare reply(NAK): after refusing a frame (bad range/len, CRC
 * mismatch, BP bits, or a frame timeout) the line is drained until it has
 * been silent for FRAME_IDLE_CYCLES, so a resend -- or whatever tail of
 * the bad frame is still in flight -- can never be mistaken for a fresh
 * command letter by the command loop this returns to. */
static void nak_and_drain(void)
{
    reply(NAK);

    deadline_t d = deadline_start_cycles(FRAME_IDLE_CYCLES);
    for (;;) {
        if (uart_getc() >= 0) {
            d = deadline_start_cycles(FRAME_IDLE_CYCLES);   /* saw a byte: reset the quiet timer */
            continue;
        }
        if (deadline_expired(d))
            return;
    }
}

/* ---- CRC32 (zlib: reflected 0xEDB88320, init/final 0xFFFFFFFF) ---------- */

/* Bitwise, no table -- a table-driven CRC32 would cost 1 KB of the
 * bootloader's 4 KB RAM budget, which matters regardless of the M
 * extension (this build is rv32im, but that buys speed per byte, not
 * RAM back). No division/multiply either: the classic bit-serial
 * algorithm doesn't need them. */
static uint32_t crc32_byte(uint32_t crc, uint8_t byte)
{
    crc ^= byte;
    for (int b = 0; b < 8; b++)
        crc = (crc & 1u) ? (crc >> 1) ^ 0xEDB88320u : (crc >> 1);
    return crc;
}

static uint32_t crc32_buf(const uint8_t *buf, uint32_t len)
{
    uint32_t crc = 0xFFFFFFFFu;
    for (uint32_t i = 0; i < len; i++)
        crc = crc32_byte(crc, buf[i]);
    return crc ^ 0xFFFFFFFFu;
}

/* ---- command handlers ---------------------------------------------------- */

/* '0x49' -- ACK, JEDEC ID, region base, region size, protocol version.
 * Version 2 added the 'F' full-chip erase; version 1 otherwise behaves
 * identically. */
static void cmd_info(void)
{
    reply(ACK);
    send_u32(flash_jedec());
    send_u32(FLASH_PHYS_BASE);   /* region base, physical */
    send_u32(APP_REGION_SIZE);
    UART->DATA = 2;              /* protocol version */
}

/* '0x45' -- u32 off, u32 len -> erase every 4K sector overlapping
 * [off, off+len). */
static void cmd_erase(void)
{
    uint32_t off, len;

    if (recv_u32(&off) < 0) { nak_and_drain(); return; }
    if (recv_u32(&len) < 0) { nak_and_drain(); return; }

    /* off+len <= APP_REGION_SIZE, without letting off+len overflow u32. */
    if (len > APP_REGION_SIZE || off > APP_REGION_SIZE - len) {
        nak_and_drain();
        return;
    }
    if (flash_bp_set()) {
        nak_and_drain();
        return;
    }

    if (len != 0) {
        uint32_t first = off & ~0xFFFu;
        uint32_t last  = (off + len - 1) & ~0xFFFu;

        for (uint32_t sect = first; sect <= last; sect += 0x1000u) {
            if (flash_erase_4k(FLASH_PHYS_BASE + sect) != 0) {
                nak_and_drain();
                return;
            }
        }
    }
    reply(ACK);
}

/* '0x46' -- u32 magic (must be ERASE_ALL_MAGIC) -> chip-erase the WHOLE
 * 4 MB device: the app region and the bitstream below it. After this the
 * board only boots again after a JTAG reprogram (the boot ROM lives in
 * the bitstream's BRAM); until power-cycle the running programmer stays
 * alive, so the host can immediately re-upload an app. The erase itself
 * takes tens of seconds on a real part -- no reply until it finishes. */
static void cmd_erase_all(void)
{
    uint32_t magic;

    if (recv_u32(&magic) < 0) { nak_and_drain(); return; }
    if (magic != ERASE_ALL_MAGIC) { nak_and_drain(); return; }
    if (flash_bp_set()) { nak_and_drain(); return; }

    if (flash_erase_chip() != 0) {
        nak_and_drain();
        return;
    }
    reply(ACK);
}

/* '0x57' -- u32 off, u16 len (1..256), len data bytes, u32 crc32(data) ->
 * program, splitting at 256 B page boundaries. */
static void cmd_write(void)
{
    static uint8_t buf[256];
    uint32_t off, crc_rx;
    uint16_t len;

    if (recv_u32(&off) < 0) { nak_and_drain(); return; }
    if (recv_u16(&len) < 0) { nak_and_drain(); return; }

    /* Drain exactly `len` bytes regardless of whether it is in range, so
     * the trailing crc32 stays aligned on the wire; anything past the
     * 256 B buffer is read and discarded rather than overflowing it. */
    for (uint32_t i = 0; i < len; i++) {
        int c = recv_byte();
        if (c < 0) { nak_and_drain(); return; }
        if (i < sizeof buf)
            buf[i] = (uint8_t)c;
    }
    if (recv_u32(&crc_rx) < 0) { nak_and_drain(); return; }

    if (len < 1 || len > 256 ||
        off > APP_REGION_SIZE || (uint32_t)len > APP_REGION_SIZE - off) {
        nak_and_drain();
        return;
    }
    if (flash_bp_set()) { nak_and_drain(); return; }
    if (crc32_buf(buf, len) != crc_rx) { nak_and_drain(); return; }

    uint32_t addr = FLASH_PHYS_BASE + off;
    uint32_t remaining = len;
    uint32_t written = 0;

    while (remaining > 0) {
        uint32_t page_off = addr & 0xFFu;
        uint32_t chunk = 256u - page_off;
        if (chunk > remaining)
            chunk = remaining;
        if (flash_program_page(addr, buf + written, chunk) != 0) {
            nak_and_drain();
            return;
        }
        addr += chunk;
        written += chunk;
        remaining -= chunk;
    }
    reply(ACK);
}

/* '0x43' -- u32 off, u32 len -> ACK + u32 crc32 of a bitbang read-back,
 * streamed a byte at a time so a 2 MB range never needs buffering. */
static void cmd_crc(void)
{
    uint32_t off, len;

    if (recv_u32(&off) < 0) { nak_and_drain(); return; }
    if (recv_u32(&len) < 0) { nak_and_drain(); return; }

    if (len > APP_REGION_SIZE || off > APP_REGION_SIZE - len) {
        nak_and_drain();
        return;
    }

    reply(ACK);

    uint32_t crc = 0xFFFFFFFFu;
    flash_read_begin(FLASH_PHYS_BASE + off);
    for (uint32_t i = 0; i < len; i++)
        crc = crc32_byte(crc, flash_read_byte());
    flash_read_end();

    send_u32(crc ^ 0xFFFFFFFFu);
}

/* '0x47' -- ACK, then release the flash and jump to the app. Never
 * returns: either the app runs, or (erased app region) this falls back
 * into the programmer loop. */
static void command_loop(int blink);

static void cmd_go(void)
{
    reply(ACK);

    /* That write only latched ACK into simpleuart's shift register. Let its
     * 10 bits go out (div + 2 cycles each), plus 2 bit-times of margin,
     * before jumping, so an app that calls its own uart_init() early can't
     * change the divider mid-byte. */
    deadline_t d = deadline_start_cycles(12u * (UART_DIV_VAL + 2u));
    while (!deadline_expired(d))
        ;

    /* The one 'G' that can jump blind: after an 'E' with no 'W' behind it,
     * or a host that programs nothing. Jumping into erased flash parks the
     * core on an illegal instruction with interrupts still masked -- no
     * LEDs, no UART, the ISP dead until a power cycle. Make the same canary
     * check boot_main's timeout path makes (bitbang, never through the
     * flash window), and stay a programmer if the app is not there. */
    uint8_t raw[4];
    flash_read(APP_CANARY_PHYS, raw, 4);
    uint32_t canary = (uint32_t)raw[0] | ((uint32_t)raw[1] << 8) |
                      ((uint32_t)raw[2] << 16) | ((uint32_t)raw[3] << 24);
    if (canary == 0xFFFFFFFFu)
        command_loop(1);   /* erased: LD14-blinking programmer, never returns */

    GPIO->OUT = 0;
    flash_release();
    ((void (*)(void))APP_ENTRY_ADDR)();
    for (;;)
        ;   /* unreachable: the app must not return */
}

/* ---- sync + command loop -------------------------------------------------- */

/* Waits up to BOOT_WAIT_CYCLES for the host's "A5 5A C3 3C" sync burst,
 * matched with a rolling 4-byte window (earliest byte in the high byte:
 * after receiving A5,5A,C3,3C in order, window == 0xA55AC33C). Sends one
 * ACK and returns 1 on match; returns 0 on timeout. LD14 is lit the whole
 * time. */
static int wait_for_sync(void)
{
    uint32_t window = 0;
    deadline_t d = deadline_start_cycles(BOOT_WAIT_CYCLES);

    GPIO->OUT = LD_WAIT;

    for (;;) {
        int c = uart_getc();
        if (c >= 0) {
            window = (window << 8) | (uint32_t)(uint8_t)c;
            if (window == SYNC_PATTERN) {
                reply(ACK);
                return 1;
            }
        }
        if (deadline_expired(d))
            return 0;
    }
}

/* Services I/E/F/W/C/G forever (a 'G' jumps away and never returns here).
 * A complete sync sequence gets another ACK; any other byte is silently
 * ignored, per the protocol. When blink is set (no valid app was found;
 * see boot_main()) LD14 blinks at idle to signal "stuck as a programmer"
 * instead of staying solid. */
static void command_loop(int blink)
{
    deadline_t blink_d = deadline_start_cycles(SYS_CLK_HZ / 4);
    uint32_t led = GPIO->OUT & LD_WAIT;
    uint32_t window = 0;

    for (;;) {
        int c = uart_getc();

        if (c < 0) {
            if (blink && deadline_expired(blink_d)) {
                led ^= LD_WAIT;
                GPIO->OUT = led;
                blink_d = deadline_start_cycles(SYS_CLK_HZ / 4);
            }
            continue;
        }

        /* Sync is answered here too, not only in wait_for_sync(): with no
         * valid app the board reaches this loop straight from the timeout,
         * and a host restarted mid-session needs an ACK to begin as well.
         * Frame payloads never pass through here, and the host flushes its
         * input after syncing, so a late burst's extra ACK is harmless. */
        window = (window << 8) | (uint32_t)(uint8_t)c;
        if (window == SYNC_PATTERN) {
            reply(ACK);
            window = 0;
            continue;
        }

        switch (c) {
        case 'I': cmd_info();     break;
        case 'E': cmd_erase();    break;
        case 'F': cmd_erase_all(); break;
        case 'W': cmd_write();    break;
        case 'C': cmd_crc();      break;
        case 'G': cmd_go();       break;   /* does not return */
        default: continue;                  /* unknown byte: ignored */
        }
        window = 0;   /* a frame was consumed; never match sync across it */
    }
}

/* ---- entry ---------------------------------------------------------------- */

void boot_main(void)
{
    uart_init();
    flash_init();

    if (wait_for_sync())
        command_loop(0);   /* never returns */

    /* No sync within the window: peek at the app's Reset_Handler word
     * (bitbang, never through the flash window) to tell a programmed app
     * apart from an erased chip. */
    uint8_t raw[4];
    flash_read(APP_CANARY_PHYS, raw, 4);
    uint32_t canary = (uint32_t)raw[0] | ((uint32_t)raw[1] << 8) |
                       ((uint32_t)raw[2] << 16) | ((uint32_t)raw[3] << 24);

    if (canary == 0xFFFFFFFFu)
        command_loop(1);   /* erased: stay a programmer forever, LD14 blinking; never returns */

    GPIO->OUT = 0;
    flash_release();
    ((void (*)(void))APP_ENTRY_ADDR)();

    for (;;)
        ;   /* unreachable: the app must not return */
}
