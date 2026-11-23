---
title: Ana sayfa
hide:
  - toc
---

# PicoRV32 yerinde çalıştırma (XIP) SoC'si

Digilent Basys 3 için **çift çekirdekli bir RISC-V soft-core sistemi**. İki çekirdek de
kodunu kartın **QSPI flash'ından yerinde çalıştırır**, küçük bir salt-okunur cache
üzerinden. Uygulama USB-UART ile yüklenir ve bunu yapan bootloader **yazılım değil,
donanımdır**: boot kararı kesinleşene kadar hiçbir CPU boot'a karışmaz.

<div class="grid cards" markdown>

-   :material-chip:{ .lg .middle } **İki özdeş çekirdek**

    ---

    Her biri kendi RAM'i, heap'i ve flash cache'i olan iki `picorv32` tile'ı (rv32im,
    IRQ, timer). Çevre birimlerini, bir mailbox RAM'i ve kilit, FIFO ve doorbell
    içeren bir IPC bloğunu paylaşırlar.

    [:octicons-arrow-right-24: Çift çekirdek tasarımı](dual-core-design.md)

-   :material-memory:{ .lg .middle } **Yerinde çalıştırma**

    ---

    `.text` ve `.rodata` programın tüm ömrü boyunca flash'ta kalır. Her çekirdek
    8 KB'lık, 4 yollu bir `flash_cache` üzerinden okur; flash çalışma sırasında asla yazılmaz.

    [:octicons-arrow-right-24: Flash cache](flash-cache.md)

-   :material-usb-flash-drive:{ .lg .middle } **Donanım bootloader'ı**

    ---

    `rtl/bootfsm.v`, iki CPU da reset'teyken UART'ı ve flash pinlerini yönetir.
    Uygulamayı programlar (CRC doğrulamalı), ancak ondan sonra core 0'ı bırakır.

    [:octicons-arrow-right-24: Sistem içi programlama](in-system-programming.md)

-   :material-swap-horizontal:{ .lg .middle } **DMA motoru**

    ---

    Dört kanal, mailbox RAM ile SPI FIFO'ları arasında kelime taşır; hızı FIFO'ların
    kendi seviyeleri belirler, yetkiyi kanalı başlatan core verir.

    [:octicons-arrow-right-24: DMA motoru](dma-design.md)

</div>

## Sisteme tek bakışta

<div class="diagram" markdown="0">
--8<-- "docs/assets/diagrams/system.tr.svg"
</div>

## Hızlı başlangıç

```bash
make firmware       # her fw/examples/<ad> programı + trampoline ROM imajı
make ossbit         # açık kaynak araçlarla bitstream  -> build/top_oss.bit
make ossprogram     # JTAG ile yükle (geçici)          (ya da: make ossflash)
make isp APP=blink  # UART ile uygulama yükle; istenince btnC'ye bas
make simisp         # uçtan uca test (ayrıca simcache, simdual, simseg7, ...)
```

Boş bir makineden mi başlıyorsun? [Başlarken](getting-started.md) sayfasını izle.
Vivado akışı (`make bit mcs program`) açık kaynak akışına alternatiftir,
bkz. [Derleme ve programlama](build.md).

## Sonra neyi okumalı

| Şunu yapmak istiyorsan… | Oku |
|---|---|
| tüm tasarımı anlamak | [Mimari](architecture.md) |
| bir adres ya da register bulmak | [Bellek haritası](memory-map.md), [Çevre birimleri](peripherals.md) |
| güç açılışı ile `main()` arasında ne olduğunu görmek | [Boot ve flash düzeni](boot-and-flash.md) |
| program yazmak | [Yazılım](software.md) |
| iki çekirdekli program yazmak | [Çift çekirdek tasarımı](dual-core-design.md) |
| RTL'i değiştirmek ve hangi testleri yeniden çalıştıracağını bilmek | [Doğrulama durumu](verification.md) |
| tasarımın neleri yapmadığını bilmek | [Sınırlamalar](limitations.md) |

!!! info "Kartta doğrulandı"
    Beş özgün gereksinim, UART bootloader'ı, tüm tek çekirdekli örnekler ve iki
    çekirdekli test imajları bir Basys 3 Rev D üzerinde çalıştırıldı. Neyin
    simülasyonda, neyin yalnızca donanımda test edildiği [Doğrulama durumu](verification.md)
    sayfasında.
