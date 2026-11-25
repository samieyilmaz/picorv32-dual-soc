# Boot ve flash düzeni

Güç açılışı ile `main()` arasında ne olduğu ve her şeyin 4 MB'lık flash'ta (Basys 3'teki
Macronix MX25L3233F, JEDEC ID `0xC22016`) nerede durduğu.

## Tek bakışta

<div class="diagram" markdown="0">
--8<-- "docs/assets/diagrams/boot.tr.svg"
</div>

## Güç açılışı sırası

1. **FPGA kendini flash'tan yapılandırır**, güç açılışında ya da **PROG** basışında.
   **JP1 QSPI konumunda olmalı**; JTAG konumunda kart bunun yerine bir programcı bekler.
2. **Saat ve reset oturur.** MMCM kilitlenir, sonra `resetn` 1024 clock daha düşük
   tutulur ([Mimari](architecture.md#clock-and-reset)).
3. **Donanım bootloader'ı çalışır (`rtl/bootfsm.v`).** İki CPU tile'ı da, o kartı
   yönetirken reset'te tutulur: UART'ı ve flash bit-bang'i kendisi sürer, `A5 5A C3 3C`
   senkron burst'ü için en çok 100.000.000 clock (**2 sn**) dinler (LD14 yanık, hiçbir
   yerde CPU çalışmıyor).
   - Senkron geldi: host `G` gönderene kadar tel protokolünü sunar
     ([Sistem içi programlama](in-system-programming.md)).
   - Senkron yok: uygulamanın ilk komut kelimesini fiziksel `0x201000`'den okur
     (bit-bang ile, flash penceresinden asla). Bu kelime `0xFFFFFFFF` ise bölge silinmiştir,
     yani sonsuza dek programcı olarak kalır, **LD14 yanıp söner**.
   - Aksi halde tile'ları bırakır: core 0, `0x1FFF0000`'daki ROM'a girer; ROM artık
     yalnızca **trampoline**'i tutar (`fw/boot/trampoline.S`, bitstream'e
     `build/fw/trampoline.hex`'ten gömülür): FSM'in BOOTFLAG/BOOTENTRY'sini (BOOTSTS
     penceresi) okuyan ve `0x08001000`'e atlayan beş komut. Boot ROM yalnızca bitstream
     ile değişir; FPGA'ya dokunmadan değişen şey **uygulamadır**.
4. **Uygulamanın `Reset_Handler`'ı çalışır** (aşağıda), sonra `main()`.

Bootloader bellek-eşlemeli flash penceresini asla okumaz ve flash son içeriğine
ulaşana dek tile'lar reset'te tutulur; bu yüzden uygulama ilk fetch'ini yaparken
`flash_cache` hâlâ soğuktur. Bu, `sim/tb_isp.v` ile doğrulanır.

## `Reset_Handler` ne yapar

`fw/sdk/picorv_soc/startup/startup.S`, flash'tan yerinde çalışarak:

1. `sp` = BRAM'in tepesi, `gp` = `__global_pointer$`.
2. **IRQ başlığını** (`.isr_vector` + `.itcm`, en çok 4 KB) flash'tan `0x20000000`'daki
   BRAM'e kopyalar. Kesmeler reset'te maskelidir, yani bu bitmeden hiçbiri tetiklenemez.
3. **`.data`**'yı flash'tan `0x20001000`'deki BRAM'e kopyalar.
4. **`.bss`**'i sıfırlar.
5. **Mailbox RAM'i** hazırlar, iki çekirdeğin de gördüğü bellek: `.shared`'ı flash'tan
   kopyalar ve `.shared_bss`'i sıfırlar. Bunu yalnızca core 0'ın `Reset_Handler`'ı
   yapar, `main()`'den önce ve dolayısıyla core 1 çalışabilmeden önce; core 1'in kendi
   başlangıcı (`core1_entry`) onlara asla dokunmaz.
6. `SystemInit()`'i (zayıf, varsayılan boş) çağırır, sonra `main()`'i. `main()` dönerse
   16 LED'in hepsi yanar ve CPU park eder.

`.text` ve `.rodata` kopyalanmaz: yerinde çalışır ve okunur, her fetch cache'ten geçer.

Buradaki her komut SPI üzerinden getirilir, soğuk bir miss'te yaklaşık 2,5 µs; bu
yüzden bu döngüler kısa tutulur.

## Flash düzeni

```
Fiziksel flash        İçerik
0x000000 ──────────   FPGA bitstream'i
   ...                  Vivado (COMPRESS TRUE):  ~1,0 MB
                        açık kaynak akış:        1.357.750 B (sıkıştırılmış)
   ...                boş (silinmiş, 0xFF)
0x1FFFFF
0x200000 ──────────   uygulama bölgesi (2 MB), CPU'ya 0x08000000'da görünür
  +0x0000               .isr_vector (128 B) + .itcm   -> BRAM'e kopyalanır
  +0x1000               .boot  (Reset_Handler, uygulama girişi, canary kelimesi)
  ...                   .text, .rodata               -> yerinde çalışır/okunur
  ...                   .data'nın ilk değerleri      -> BRAM'e kopyalanır
0x3FFFFF
```

- CPU'nun flash penceresi `0x08000000–0x081FFFFF` (2 MB). `rtl/soc.v`, fiziksel adresi
  oluştururken `FLASH_PHYS_BASE = 0x200000` ofsetini ekler; böylece linker hâlâ
  `0x08000000` başlangıcı görür, yük ise bitstream'in üstünde durur.
  Bkz. [Bellek haritası](memory-map.md).
- **Bitstream ile uygulama bölgesi çakışmamalı.** *Sıkıştırılmamış* bir xc7a35t
  bitstream'i 2.191.964 bayttır ve 2 MB'ı aşar; bu yüzden açık kaynak akış onu
  sıkıştırır ([Açık kaynak akış](open-source-flow.md)).
- UART yüklemesi yalnızca uygulama bölgesine dokunur; tek bilinçli istisna tam çip
  silme `F`'dir. Bitstream yalnızca JTAG ile değişir (`make ossflash` ya da Vivado ile
  `make mcs program`).
- `+2 MB` ofseti elle uyumlu tutulması gereken birkaç yerde durur: `rtl/soc.v`'te
  `FLASH_PHYS_BASE`, üst `Makefile`'da `FLASH_OFFSET`, `rtl/bootfsm.v`'de
  `FLASH_BASE`/`APP_SIZE`, `tools/isp.py`, `sim/tb_isp.v` ve linker script'indeki
  `FLASH` başlangıcı.

## Yeniden programlama yolları

| Değiştirmek istediğin | Yol | Dokunduğu yer |
|---|---|---|
| uygulama | `make isp APP=<ad>` (UART, btnC'ye bas) | yalnızca uygulama bölgesi |
| uygulamayı sil, boot edilebilir kal | `make ispclear` | yalnızca uygulama bölgesi |
| RTL ya da bootloader | `make ossflash` (ya da Vivado ile `mcs program`) | bitstream bölgesi |
| her şey, temiz başlangıç | `make ispwipe` ya da `openFPGALoader --bulk-erase`, sonra JTAG | tüm çip |

Tam silmeden sonra, bitstream JTAG ile yeniden yazılana dek kart hiçbir şey açmaz.
Flash'a yazmadan bir JTAG yüklemesi (`make ossprogram`), tasarımı bir sonraki güç
döngüsüne kadar uçucu yapılandırma belleğinden çalıştırır.
