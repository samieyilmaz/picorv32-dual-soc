#!/usr/bin/env python3
"""Generates the documentation's block diagrams as SVG, one file per language:

    docs/assets/diagrams/<name>.<lang>.svg      (lang = en, tr)

Run it from anywhere:  python3 tools/docs/diagrams.py [name ...]

The pages show the files as images; on the site inline_svg.py inlines them, so they take the
light/dark palette. Edit the drawing here, never the generated SVG.
"""

import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
from svgkit import Svg  # noqa: E402

OUT = os.path.join(os.path.dirname(__file__), "..", "..", "docs", "assets", "diagrams")
LANGS = ("en", "tr")


def L(en, tr):
    return {"en": en, "tr": tr}


# ============================================================================
# 1. The whole SoC
# ============================================================================
def system(lang):
    d = Svg(1120, 690, lang, L("Block diagram of the whole SoC", "SoC'nin blok diyagramı"))

    # ---- clock and reset (board/basys3/top.v) ------------------------------
    d.box(20, 16, 150, 46, "100 MHz", L("oscillator (W5)", "osilatör (W5)"), "clk")
    d.box(215, 16, 190, 46, "MMCM + BUFG", L("100 MHz → 50 MHz", "100 MHz → 50 MHz"), "clk")
    d.box(450, 16, 270, 46, L("Reset synchroniser", "Reset senkronlayıcı"),
          L("btnC · MMCM lock · 1024 clk hold", "btnC · MMCM lock · 1024 clk bekleme"), "clk")
    d.arrow([(170, 39), (215, 39)])
    d.arrow([(405, 39), (450, 39)])
    d.note(740, 43, L("clk (50 MHz) and resetn go to every block below",
                      "clk (50 MHz) ve resetn aşağıdaki her bloğa gider"), "start")
    d.text(20, 80, "board/basys3/top.v", "n m", "start")

    # ---- the SoC ------------------------------------------------------------
    d.group(20, 92, 890, 588, "rtl/soc/soc.v", mono=True, side="bottom")

    # flash path along the top
    d.box(440, 112, 280, 40, "arb_flash", L("round robin between the two caches' misses",
                                            "iki cache'in miss'leri arasında round robin"), "flash", True)
    d.box(756, 112, 134, 40, "spimemio", L("QSPI flash controller", "QSPI flash denetleyicisi"), "flash", True)
    d.arrow([(720, 132), (756, 132)])
    d.box(934, 104, 170, 56, "QSPI flash", "MX25L3233F · 4 MB", "ext")
    d.arrow([(890, 132), (934, 132)], both=True)
    d.note(1019, 178, L("via STARTUPE2 + IOBUF", "STARTUPE2 + IOBUF üzerinden"))

    # boot logic on the left
    d.box(40, 118, 200, 76, "bootfsm", [L("hardware ISP bootloader", "donanım ISP bootloader'ı"),
                                        L("holds both tiles in reset", "iki tile'ı reset'te tutar"),
                                        L("UART · flash bit-bang", "UART · flash bit-bang")], "boot", True)
    d.box(40, 208, 200, 62, L("Boot ROM 8 KB", "Boot ROM 8 KB"),
          [L("trampoline + core 1 stub", "trampoline + core 1 stub"),
           L("dual-port, one read port per tile", "çift port, tile başına bir okuma portu")], "boot")
    d.arrow([(240, 156), (270, 230)], dash=True)

    # legend
    ly = 310
    d.text(40, ly - 8, L("Legend", "Açıklama"), "l", "start")
    for i, (cls, en, tr) in enumerate([
        ("cpu", "CPU", "CPU"), ("mem", "Memories", "Bellekler"),
        ("flash", "Flash and its path", "Flash ve yolu"), ("boot", "Boot logic", "Boot mantığı"),
        ("io", "Peripherals", "Çevre birimleri"), ("bus", "Buses, arbiters, decode", "Bus, arbiter, decode"),
        ("clk", "Clock and reset", "Saat ve reset"), ("dma", "DMA engine", "DMA motoru"),
        ("ipc", "IPC, ownership", "IPC, sahiplik"), ("ext", "Outside the FPGA", "FPGA dışında")]):
        d.swatch(40, ly + i * 20, cls, L(en, tr))

    # ---- two tiles ----------------------------------------------------------
    def tile(x, title, mirror):
        d.group(x, 186, 300, 186, title, side="right" if mirror else "left")
        cache_x = x + (175 if not mirror else 15)
        cpu_x = x + (15 if not mirror else 135)
        d.box(cache_x, 218, 110, 42, "flash_cache", "8 KB · 4-way", "flash", True)
        d.box(cpu_x, 218, 150, 42, "picorv32", L("rv32im · IRQ · timer", "rv32im · IRQ · timer"), "cpu", True)
        d.box(x + 15, 270, 125, 42, "BRAM 32 KB", ".data .bss stack", "mem")
        d.box(x + 150, 270, 135, 42, "Heap 32 KB", L("malloc only", "yalnızca malloc"), "mem")
        d.box(x + 15, 322, 125, 40, "BUSFAULT", L("first stray access", "ilk hatalı erişim"), "bus", True)
        d.box(x + 150, 322, 135, 40, L("local decode", "yerel decode"),
              L("RAM · heap · cache · fault", "RAM · heap · cache · fault"), "bus")
        return cache_x + 55

    c0 = tile(270, L("Tile 0 · core 0", "Tile 0 · core 0"), False)
    c1 = tile(590, L("Tile 1 · core 1", "Tile 1 · core 1"), True)
    d.arrow([(c0, 218), (c0, 152)])
    d.arrow([(c1, 218), (c1, 152)])

    # ---- shared slaves ------------------------------------------------------
    d.arrow([(330, 372), (330, 408)], both=True)
    d.arrow([(830, 372), (830, 408)], both=True)
    d.note(338, 395, L("every other address", "diğer tüm adresler"), "start")
    d.note(838, 395, L("every other address", "diğer tüm adresler"), "start")
    d.box(270, 408, 620, 38, L("Shared-slave arbiters", "Paylaşımlı slave arbiter'ları"),
          L("arb2: core 0 ↔ core 1   ·   arb3: + DMA engine",
            "arb2: core 0 ↔ core 1   ·   arb3: + DMA motoru"), "bus")

    d.group(260, 458, 650, 212, L("shared slaves (uncore)", "paylaşımlı slave'ler (uncore)"), side="right")
    d.arrow([(323, 490), (323, 446)])
    d.note(331, 474, L("master", "master"), "start")

    row1 = [("DMA engine", L("4 channels · master", "4 kanal · master"), "dma"),
            ("UART", "USB-UART", "io"),
            ("LED", "LD0–LD15 · GPIO", "io"),
            ("SW · BTN", [L("switches · buttons", "anahtar · buton"), "IRQ 3 / 4"], "io"),
            ("SEG7", L("segment scan", "segment tarama"), "io"),
            ("I2C", "Pmod JB", "io")]
    for i, (t, s, c) in enumerate(row1):
        d.box(274 + i * 106, 490, 98, 46, t, s, c)
    row2 = [("SPI", L("Pmod JA display", "Pmod JA ekran"), "io"),
            ("SPI1", L("Pmod JB SD card", "Pmod JB SD kart"), "io"),
            ("JA_GPIO", "display DC/RST · GPIO", "io"),
            ("IPC", [L("locks · FIFOs", "kilit · FIFO"), "doorbell"], "ipc")]
    for i, (t, s, c) in enumerate(row2):
        d.box(274 + i * 106, 548, 98, 46, t, s, c)
    d.box(698, 548, 204, 46, "Mailbox RAM 8 KB", L("shared by both cores and DMA", "iki core ve DMA ortak"), "mem")
    d.box(274, 606, 98, 52, "SPICFG", L("flash bit-bang", "flash bit-bang"), "boot")
    d.box(380, 606, 98, 52, "BOOTSTS", L("boot decision", "boot kararı"), "boot")
    d.box(486, 606, 416, 52, L("Peripheral ownership", "Çevre birimi sahipliği"),
          L("IPC ACCESS[d]: which core may use which block", "IPC ACCESS[d]: hangi core hangi bloğu kullanabilir"), "ipc")
    return d.render()


# ============================================================================
# helpers
# ============================================================================
def msg(d, x1, x2, y, text, dash=False):
    """A sequence-diagram message: an arrow with its text above the line."""
    d.arrow([(x1, y), (x2, y)], dash=dash)
    d.text((x1 + x2) / 2, y - 7, text, "s")


def lifeline(d, x, y1, y2):
    d.path(f"M{x} {y1} L{x} {y2}", "arr dash")


# ============================================================================
# 2. The memory map and who sees what
# ============================================================================
def memmap(lang):
    d = Svg(1130, 770, lang, L("Memory map and who can reach what", "Bellek haritası ve kim neye erişir"))
    cols = [(790, L("core 0", "core 0")), (900, L("core 1", "core 1")), (1010, "DMA")]
    d.text(20, 30, L("address", "adres"), "l", "start")
    d.text(220, 30, L("region", "bölge"), "l", "start")
    d.text(650, 30, L("size", "boyut"), "l", "start")
    for x, t in cols:
        d.text(x + 50, 30, t, "l")

    OK = ("mem", "✓")
    NO = ("ext", "✗")

    def own():
        return ("cpu", L("own", "kendi"))

    rows = [
        ("0xE000ED00", None, "BUSFAULT", L("records the first stray access · IRQ 5", "ilk hatalı erişimi kaydeder · IRQ 5"),
         "16 B", "bus", [own(), own(), NO]),
        ("0x60000000", None, "Mailbox RAM", L("lower 4 KB: .shared · upper 4 KB: IPC pool and log ring",
                                              "alt 4 KB: .shared · üst 4 KB: IPC havuzu ve log halkası"),
         "8 KB", "mem", [OK, OK, OK]),
        ("0x40040000", None, L("DMA registers", "DMA register'ları"), L("4 channels · the engine cannot reach them itself",
                                                                           "4 kanal · motor kendi register'larına erişemez"),
         "256 B", "dma", [OK, OK, NO]),
        ("0x40030000", None, L("IPC block", "IPC bloğu"), L("locks · FIFOs · doorbell · ACCESS table", "kilitler · FIFO · doorbell · ACCESS tablosu"),
         "4 KB", "ipc", [OK, OK, NO]),
        ("0x40000000", "… 0x40024000", L("Peripherals", "Çevre birimleri"),
         L("UART · GPIO (LED, switches, buttons, JA) · SEG7 · SPI×2 · I2C",
           "UART · GPIO (LED, anahtar, buton, JA) · SEG7 · SPI×2 · I2C"),
         L("1 KB slots", "1 KB slot"), "io",
         [("ipc", "ACCESS"), ("ipc", "ACCESS"), ("dma", L("SPI FIFOs", "SPI FIFO'ları"))]),
        ("0x30000000", None, "Heap RAM", L("malloc only · a separate block RAM", "yalnızca malloc · ayrı bir block RAM"),
         "32 KB", "mem", [own(), own(), NO]),
        ("0x20000000", None, "BRAM", L(".isr_vector · .itcm · .data · .bss · stack", ".isr_vector · .itcm · .data · .bss · stack"),
         "32 KB", "mem", [own(), own(), NO]),
        ("0x1FFF0000", None, "Boot ROM", L("trampoline + core 1 stub · one read port per core",
                                         "trampoline + core 1 stub · core başına bir okuma portu"),
         "8 KB", "boot", [("mem", L("✓ read", "✓ okuma")), ("mem", L("✓ read", "✓ okuma")), NO]),
        ("0x08000000", None, L("Flash window", "Flash penceresi"),
         L("execute in place · read-only · through each core's flash_cache",
           "yerinde çalıştırma · salt okunur · her core'un flash_cache'i üzerinden"),
         "2 MB", "flash", [("mem", L("✓ read", "✓ okuma")), ("mem", L("✓ read", "✓ okuma")), NO]),
        ("0x00000000", "… 0x07FFFFFF", L("NULL guard band", "NULL koruma bandı"),
         L("nothing decoded: reads 0, writes dropped, BUSFAULT records it",
           "hiçbir şey decode edilmez: okuma 0, yazma atılır, BUSFAULT kaydeder"),
         "128 MB", "ext", [("bus", "fault"), ("bus", "fault"), NO]),
    ]
    y = 48
    for addr, addr2, name, sub, size, cls, chips in rows:
        d.text(20, y + 24 if addr2 is None else y + 21, addr, "t m", "start")
        if addr2:
            d.text(20, y + 38, addr2, "s m", "start")
        d.box(210, y, 420, 52, name, sub, cls)
        d.text(650, y + 31, size, "t", "start")
        for (x, _), (ccls, ctext) in zip(cols, chips):
            d.box(x, y + 6, 100, 40, ctext, None, ccls)
        y += 62
    # legend
    ly = y + 6
    d.swatch(20, ly, "cpu", L("own = private to each core: the same address is a different RAM",
                              "kendi = her core'a özel: aynı adres farklı bir RAM"))
    d.swatch(20, ly + 22, "ipc", L("ACCESS = allowed per block by the ownership table (after reset: core 0 only)",
                                   "ACCESS = sahiplik tablosuyla blok başına izin (reset sonrası: yalnızca core 0)"))
    d.swatch(20, ly + 44, "ext", L("✗ = not on that master's bus", "✗ = o master'ın bus'ında yok"))
    return d.render()


# ============================================================================
# 3. Boot flow
# ============================================================================
def boot(lang):
    d = Svg(940, 990, lang, L("From power-on to main()", "Güç açılışından main()'e"))
    cx, w = 290, 360
    x0 = cx - w / 2

    def step(y, title, sub, cls, h=48):
        d.box(x0, y, w, h, title, sub, cls)

    step(14, L("Power-on or PROG", "Güç açılışı ya da PROG"), None, "ext", 40)
    step(84, L("FPGA configures itself from the flash", "FPGA kendini flash'tan yapılandırır"),
         L("the bitstream, JP1 in the QSPI position", "bitstream, JP1 QSPI konumunda"), "flash")
    step(158, L("Clock and reset settle", "Saat ve reset oturur"),
         L("MMCM locks · resetn released 1024 clocks later", "MMCM kilitlenir · resetn 1024 clk sonra bırakılır"), "clk")
    step(232, "bootfsm", L("both tiles held in reset · LD14 lit", "iki tile reset'te · LD14 yanık"), "boot")
    d.diamond(cx - 160, 308, 320, 84, L("sync A5 5A C3 3C", "senkron A5 5A C3 3C"), L("within 2 s?", "2 sn içinde mi?"), "bus")
    # yes -> ISP
    bx = 560
    d.box(bx, 326, 350, 48, L("Serve the ISP commands", "ISP komutlarını sun"),
          L("I · E · F · W · C · G over the UART (tools/isp.py)", "UART üzerinden I · E · F · W · C · G (tools/isp.py)"), "boot")
    d.arrow([(cx + 160, 350), (bx, 350)])
    d.text(cx + 178, 342, L("yes", "evet"), "s", "start")
    # no -> read canary
    d.arrow([(cx, 392), (cx, 428)])
    d.text(cx + 8, 414, L("no", "hayır"), "s", "start")
    step(428, L("Read the app's first word", "Uygulamanın ilk kelimesini oku"),
         L("flash 0x201000, bit-banged, never through the window", "flash 0x201000, bit-bang ile, pencereden asla"), "boot")
    d.arrow([(bx + 175, 374), (bx + 175, 452)])
    d.arrow([(bx + 175, 452), (x0 + w, 452)])
    d.text(bx + 183, 410, "G", "t", "start")
    d.arrow([(cx, 476), (cx, 512)])
    d.diamond(cx - 160, 512, 320, 84, L("word = 0xFFFFFFFF", "kelime = 0xFFFFFFFF"), L("(region erased)?", "(bölge silinmiş mi)?"), "bus")
    d.box(bx, 530, 350, 48, L("Stay a programmer", "Programcı olarak kal"),
          L("LD14 blinks · wait for the host", "LD14 yanıp söner · host'u bekle"), "boot")
    d.arrow([(cx + 160, 554), (bx, 554)])
    d.text(cx + 178, 546, L("yes", "evet"), "s", "start")
    d.arrow([(cx, 596), (cx, 634)])
    d.text(cx + 8, 618, L("no", "hayır"), "s", "start")
    step(634, L("Release core 0", "Core 0'ı bırak"),
         L("into the boot ROM at 0x1FFF0000", "0x1FFF0000'daki boot ROM'a"), "boot")
    step(708, L("Trampoline", "Trampoline"),
         L("reads BOOTFLAG / BOOTENTRY, jumps to the app", "BOOTFLAG / BOOTENTRY'yi okur, uygulamaya atlar"), "boot")
    step(782, "Reset_Handler  @ 0x08001000",
         L("executes in place from flash", "flash'tan yerinde çalışır"), "cpu")
    d.box(x0, 856, w, 66, L("Start-up", "Başlangıç"),
          [L("sp · gp · copy IRQ header and .data", "sp · gp · IRQ başlığı ve .data kopyası"),
           L("zero .bss · set up the mailbox RAM", ".bss sıfırla · mailbox RAM'i hazırla"),
           "SystemInit()"], "cpu")
    d.box(x0, 940, w, 40, "main()", None, "cpu", True)
    for ya, yb in [(54, 84), (132, 158), (206, 232), (280, 308), (656 - 8 + 0, 656 + 0)]:
        pass
    for ya, yb in [(54, 84), (132, 158), (206, 232), (280, 308), (682, 708), (756, 782), (830, 856), (922, 940)]:
        d.arrow([(cx, ya), (cx, yb)])
    return d.render()


# ============================================================================
# 4. Starting core 1 (sequence)
# ============================================================================
def corestart(lang):
    d = Svg(1110, 600, lang, L("How core 0 starts core 1", "Core 0, core 1'i nasıl başlatır"))
    lanes = [(150, L("core 0", "core 0"), "cpu"), (410, L("IPC block", "IPC bloğu"), "ipc"),
             (670, L("boot ROM stub", "boot ROM stub'ı"), "boot"), (930, L("core 1", "core 1"), "cpu")]
    for x, t, c in lanes:
        d.box(x - 80, 16, 160, 40, t, None, c)
        lifeline(d, x, 56, 580)
    c0, ipc, stub, c1 = [x for x, _, _ in lanes]
    msg(d, c0, ipc, 100, "ACCESS[d] ← owners", False)
    msg(d, c0, ipc, 134, L("ACCESS_LOCK ← 1  (table frozen)", "ACCESS_LOCK ← 1  (tablo dondurulur)"))
    msg(d, c0, ipc, 168, L("CORE1_ENTRY ← core1_entry", "CORE1_ENTRY ← core1_entry"))
    msg(d, c0, ipc, 202, L("CORE1_RUN ← 1", "CORE1_RUN ← 1"))
    d.arrow([(ipc, 240), (stub, 240)], dash=True)
    d.text((ipc + stub) / 2, 233, L("core 1 leaves reset", "core 1 reset'ten çıkar"), "s")
    d.box(c0 - 78, 222, 156, 70, L("waits", "bekler"),
          [L("for C1_STATUS.started", "C1_STATUS.started için"), L("(10 ms timeout)", "(10 ms zaman aşımı)")], "bus")
    msg(d, stub, ipc, 290, L("C1_STATUS.started ← 1", "C1_STATUS.started ← 1"))
    d.arrow([(ipc, 322), (c0 + 78, 322)], dash=True)
    d.text((ipc + c0 + 78) / 2 + 10, 315, "started", "s")
    msg(d, stub, c1, 368, L("jump to CORE1_ENTRY", "CORE1_ENTRY'ye atla"))
    d.box(c1 - 150, 392, 300, 70, L("core1_entry", "core1_entry"),
          [L("sp · gp · copy IRQ header and .data", "sp · gp · IRQ başlığı ve .data kopyası"),
           L("zero .bss  (its own RAM, never .shared)", ".bss sıfırla (kendi RAM'i, .shared asla)")], "cpu")
    d.box(c1 - 150, 484, 300, 52, L("reads ipc_core1_fn", "ipc_core1_fn'yi okur"),
          L("a word of the mailbox RAM, set by core 0", "mailbox RAM'de core 0'ın yazdığı kelime"), "mem")
    d.box(c1 - 150, 552, 300, 36, "core1_main()", None, "cpu", True)
    d.arrow([(c1, 462), (c1, 484)])
    d.arrow([(c1, 536), (c1, 552)])
    return d.render()


# ============================================================================
# 5. The DMA engine and its bus
# ============================================================================
def dma(lang):
    d = Svg(1080, 470, lang, L("The DMA engine, its bus and its pacing", "DMA motoru, bus'ı ve hız kontrolü"))
    d.box(20, 50, 190, 54, "core 0", L("starts a channel", "bir kanal başlatır"), "cpu")
    d.box(20, 130, 190, 54, "core 1", L("starts a channel", "bir kanal başlatır"), "cpu")
    d.arrow([(210, 77), (300, 100)])
    d.arrow([(210, 157), (300, 150)])
    d.text(292, 122, "SRC DST CNT CTRL", "s m", "end")
    d.group(300, 30, 310, 262, L("rtl/dma/dma.v", "rtl/dma/dma.v"), mono=True, side="right")
    for i in range(4):
        d.box(320 + (i % 2) * 135, 62 + (i // 2) * 44, 125, 36, L(f"channel {i}", f"kanal {i}"), None, "dma")
    d.box(320, 156, 270, 50, L("one word at a time", "her seferinde bir kelime"),
          "READ → pause → WRITE → pause", "dma")
    d.box(320, 216, 270, 60, L("TREQ gate", "TREQ kapısı"),
          [L("a word starts only when the paced", "bir kelime ancak hız verilen"), L("FIFO has room or holds a word", "FIFO'da yer ya da veri varsa başlar")], "dma")
    d.box(660, 70, 110, 200, "arb3", [L("core 0", "core 0"), L("core 1", "core 1"), "DMA"], "bus")
    d.arrow([(610, 170), (660, 170)], both=True)
    d.box(830, 40, 220, 60, "SPI · TXW / RXW", L("display, Pmod JA", "ekran, Pmod JA"), "io")
    d.box(830, 128, 220, 60, "SPI1 · TXW / RXW", L("SD card, Pmod JB", "SD kart, Pmod JB"), "io")
    d.box(830, 216, 220, 60, "Mailbox RAM 8 KB", L("buffers must live here", "tamponlar burada olmalı"), "mem")
    d.arrow([(770, 90), (830, 90)], both=True)
    d.arrow([(770, 158), (830, 158)], both=True)
    d.arrow([(770, 246), (830, 246)], both=True)
    # pacing feedback and the interrupt
    d.arrow([(1050, 70), (1066, 70), (1066, 316), (450, 316), (450, 292)], dash=True)
    d.text(760, 334, L("data requests: the SPI FIFOs' TX room / RX holds a word", "veri istekleri: SPI FIFO'larının TX yeri / RX'te kelime var"), "s")
    d.arrow([(300, 260), (105, 260), (105, 184)], dash=True)
    d.text(112, 282, L("IRQ 8 → the starting core", "IRQ 8 → başlatan core"), "s", "start")
    d.box(300, 360, 750, 80, L("Not on the engine's bus", "Motorun bus'ında olmayanlar"),
          [L("private BRAM and heap · the flash · every other peripheral", "özel BRAM ve heap · flash · diğer tüm çevre birimleri"),
           L("the DMA and IPC registers themselves", "DMA ve IPC register'larının kendisi")], "ext")
    return d.render()


# ============================================================================
# 6. The 7-segment scan (timing)
# ============================================================================
def seg7(lang):
    d = Svg(960, 380, lang, L("How the 7-segment block scans", "7 segment bloğu nasıl tarar"))
    x0, px = 190, 140          # time zero and pixels per millisecond
    top = 70
    d.text(20, 30, L("time", "zaman"), "l", "start")
    for ms in range(6):
        x = x0 + ms * px
        d.line(x, 40, x, 300, "axis")
        d.text(x, 30, f"{ms} ms", "s")
    # strobe row
    d.text(20, top + 6, "strobe", "t m", "start")
    for ms in range(5):
        x = x0 + ms * px
        d.path(f"M{x} {top + 14} L{x} {top - 10} L{x + 10} {top - 10} L{x + 10} {top + 14}", "wave")
    d.path(f"M{x0} {top + 14} L{x0 + 5 * px} {top + 14}", "wave")
    # an_n rows (active low)
    for i in range(4):
        y = top + 50 + i * 42
        d.text(20, y + 6, f"an_n[{i}]", "t m", "start")
        hi, lo = y - 10, y + 12
        pts = [(x0, hi)]
        for p in range(5):
            if p == i or p == i + 4:
                a, b = x0 + p * px, x0 + (p + 1) * px
                pts += [(a, hi), (a, lo), (b, lo), (b, hi)]
        pts.append((x0 + 5 * px, hi))
        d.path("M" + " L".join(f"{x} {yy}" for x, yy in pts), "wave")
    # seg_n bus
    y = top + 50 + 4 * 42 + 10
    d.text(20, y + 6, "seg_n[7:0]", "t m", "start")
    for ms in range(5):
        a, b = x0 + ms * px, x0 + (ms + 1) * px
        n = ms % 4
        d.path(f"M{a + 6} {y - 12} L{b - 6} {y - 12} L{b} {y + 6} L{b - 6} {y + 24} L{a + 6} {y + 24} L{a} {y + 6} Z", "wave")
        d.text((a + b) / 2, y + 11, f"~DATA[{8 * n + 7}:{8 * n}]", "s m")
    d.note(x0, 358, L("Each digit is lit for SCAN_CYCLES clocks (1 ms at 50 MHz), so each one re-lights at 250 Hz. "
                      "A DATA write shows up at the next strobe.",
                      "Her basamak SCAN_CYCLES clock boyunca yanar (50 MHz'de 1 ms), yani her biri 250 Hz'de yenilenir. "
                      "Bir DATA yazması bir sonraki strobe'ta görünür."), "start")
    return d.render()


# ============================================================================
# 7. The ISP wire protocol (sequence)
# ============================================================================
def isp(lang):
    d = Svg(860, 680, lang, L("The ISP protocol, one upload", "ISP protokolü, tek bir yükleme"))
    h, f = 190, 650
    d.box(h - 90, 16, 180, 40, "tools/isp.py", L("the host PC", "host PC"), "ext")
    d.box(f - 90, 16, 180, 40, "bootfsm", L("hardware bootloader", "donanım bootloader'ı"), "boot")
    lifeline(d, h, 56, 620)
    lifeline(d, f, 56, 620)
    y = 100
    msg(d, h, f, y, L("A5 5A C3 3C   (sync, inside the 2 s window)", "A5 5A C3 3C   (senkron, 2 sn penceresinde)"))
    msg(d, f, h, y + 34, "ACK 0x06", True)
    msg(d, h, f, y + 78, "I")
    msg(d, f, h, y + 112, L("ACK · JEDEC ID · base · size · version", "ACK · JEDEC ID · taban · boyut · sürüm"), True)
    msg(d, h, f, y + 156, L("E  off  len", "E  off  len"))
    msg(d, f, h, y + 190, L("ACK  (sectors erased)", "ACK  (sektörler silindi)"), True)
    d.group(60, y + 214, 740, 96, L("for every 256-byte frame", "her 256 baytlık çerçeve için"))
    msg(d, h, f, y + 258, "W  off  len  data  crc32")
    msg(d, f, h, y + 292, L("ACK  (programmed)", "ACK  (programlandı)"), True)
    msg(d, h, f, y + 342, "C  off  len")
    msg(d, f, h, y + 376, L("ACK · crc32 of the flash read back", "ACK · flash'tan okunan crc32"), True)
    msg(d, h, f, y + 420, "G")
    msg(d, f, h, y + 454, "ACK", True)
    d.box(f - 150, y + 476, 300, 56, L("canary valid → release core 0", "canary geçerli → core 0'ı bırak"),
          L("trampoline → app", "trampoline → uygulama"), "boot")
    d.note(h - 100, y + 556, L("NAK + the board discards input until the line is quiet 20 ms",
                               "NAK + kart hat 20 ms sessiz kalana dek girdiyi atar"), "start")
    return d.render()


DIAGRAMS = {"system": system, "memmap": memmap, "boot": boot, "corestart": corestart,
            "dma": dma, "seg7": seg7, "isp": isp}



def main():
    names = sys.argv[1:] or list(DIAGRAMS)
    os.makedirs(OUT, exist_ok=True)
    for name in names:
        for lang in LANGS:
            svg = DIAGRAMS[name](lang)
            assert "\n\n" not in svg
            path = os.path.join(OUT, f"{name}.{lang}.svg")
            with open(path, "w", encoding="utf-8") as f:
                f.write(svg)
            print("wrote", os.path.relpath(path))


if __name__ == "__main__":
    main()
