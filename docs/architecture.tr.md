# Mimari

Bu sayfa tüm makinenin haritası: FPGA'da neler var, parçalar nasıl bağlı, saat ve reset
nasıl üretiliyor ve CPU nasıl yapılandırılmış. Blok başına register ayrıntıları
[Çevre birimleri](peripherals.md) sayfasında, adres haritası [Bellek haritası](memory-map.md)
sayfasında; güç açılışı sırası ve flash düzeni [Boot ve flash düzeni](boot-and-flash.md)
sayfasında.

## Blok diyagramı

<div class="diagram" markdown="0">
--8<-- "docs/assets/diagrams/system.tr.svg"
</div>

CPU'nun erişebildiği her şey tek bir 32 bit bus üzerindedir; neyin arbitre edilip neyin
edilmediği çift çekirdek çalışmasıyla değişti ([Çift çekirdek tasarımı](dual-core-design.md)):
bir tile'ın içinde tek master CPU'dur; bu yüzden RAM, heap, cache ve BUSFAULT arbitrasyon
olmadan cevap verir. Ama iki tile'ın paylaştığı her slave'in (her çevre birimi, IPC bloğu,
mailbox RAM; boot ROM hariç) önünde kendi 2:1 round-robin arbiter'ı vardır ve iki
cache'in miss'leri `spimemio`'nun önündeki bir round-robin arbiter'da buluşur. İki çekirdek
farklı paylaşımlı slave'lere erişirse paralel ilerler; aynısına erişirse biri bekler
(`mem_ready` düşük). Flash'a iki yoldan erişilir: bellek-eşlemeli (`flash_cache` ve
`spimemio` üzerinden, yerinde çalıştırma için) ve `SPICFG` register'ı üzerinden SPI
pinlerini bit-bang ile sürerek (yalnızca donanım bootloader'ı, `rtl/bootfsm.v`, kullanır;
bkz. [Sistem içi programlama](in-system-programming.md)).

Bir tile'ın içinde CPU, kendi RAM, heap, flash cache ve BUSFAULT'unu yerel olarak decode
eder (tam boyutlu bölgeler, geri kalanı için `unmapped_sel`) ve diğer her adresi
uncore'a iletir. Paylaşımlı slave'ler, boot ROM (çift portlu, tile başına bir port) ve IPC
bloğu iki çekirdeğin buluştuğu parçalardır. Gerekçe ve erişim kuralları
[Çift çekirdek tasarımı](dual-core-design.md) sayfasında.

## Modüller

| Dosya | Rolü |
|---|---|
| `board/basys3/top.v` | Kart üst seviyesi: MMCM, reset, STARTUPE2, QSPI IOBUF'ları, tüm pin portları |
| `rtl/soc.v` | Uncore: `bootfsm`, boot ROM, çevre birimleri, `spimemio`/`SPICFG`, paylaşımlı slave'ler için decode ve okuma verisi mux'ı, erişim maskesinin uygulanması ve aşağıdaki iki arbiter; iki tile'ı örnekler |
| `rtl/tile.v` | CPU tile'ı: picorv32, ana ve heap BRAM, `flash_cache`, BUSFAULT, tile-yerel decode; diğer her adresi uncore'a iletir |
| `rtl/arb2.v` | 2:1 round-robin arbiter, aşağıdaki üçü (`arb3`) dışındaki her paylaşımlı slave'in önünde; her seferinde bir işlem sunar ve hiçbir çekirdeğin diğerini aç bırakmasına izin vermez |
| `rtl/arb3.v` | 3:1 round-robin arbiter, DMA motorunu üçüncü master olarak ekleyen `arb2`; iki SPI bloğunun ve mailbox RAM'in önünde, motorun erişebildiği tek slave'ler |
| `rtl/dma.v` | DMA motoru: dört kanal, tek bus-master portu, SPI FIFO'larının veri istekleriyle hızlandırılır; bkz. [DMA motoru](dma-design.md) |
| `rtl/arb_flash.v` | İki tile'ın `flash_cache` miss'leri arasında round-robin arbiter, `spimemio`'nun önünde |
| `rtl/ipc.v` | IPC bloğu: `CORE_ID`, 16 donanım kilidi, iki 32 kelimelik FIFO, doorbell, durdurma el sıkışmalı core1 run/entry, `IRQ_ROUTE`, `ACCESS`; bkz. [Çift çekirdek tasarımı](dual-core-design.md) ve [Çevre birimleri](peripherals.md#ipc-block) |
| `rtl/vendor/picorv32.v` | CPU (upstream, değiştirilmemiş, ISC) |
| `rtl/vendor/spimemio.v` | QSPI flash denetleyicisi: bellek-eşlemeli okumalar artı bit-bang modu (upstream, değiştirilmemiş) |
| `rtl/vendor/simpleuart.v` | UART (upstream, değiştirilmemiş) |
| `rtl/flash_cache.v` | `spimemio`'nun önünde salt-okunur 8 KB 4 yollu cache; bkz. [Flash cache](flash-cache.md) |
| `rtl/bram.v` | bayt-yazma etkinleştirmeli block RAM; tile başına iki kez örneklenir (ana RAM 32 KB, heap 32 KB) |
| `rtl/bootfsm.v` | Donanım ISP bootloader'ı: iki tile'ı reset'te tutar, UART'ı ve `SPICFG` üzerinden flash bit-bang'i yönetir, boot kararı verildiğinde core 0'ı trampoline'e bırakır; bkz. [Donanım bootloader'ı](boot-fsm-design.md) |
| `rtl/bootrom.v` | 8 KB salt-okunur ROM, sentezde `build/fw/trampoline.hex`'ten başlatılır (trampoline ve core 1 stub'ı, yaklaşık 40 kelime); çift portlu, tile başına bir okuma portu |
| `rtl/gpio.v` | Genel amaçlı G/Ç bloğu: pin başına yön, atomik çıkış set/clear/toggle, isteğe bağlı debounce, pin başına kenar kesmeleri. LED'ler, anahtarlar, butonlar, ekranın DC/RST pinleri için tek blok; bkz. [Çevre birimleri](peripherals.md#gpio) |
| `rtl/seg7.v` | 4 basamaklı çoklanmış 7 segment tarayıcısı: basamak başına ham segment baytı, font yazılımdadır |
| `rtl/spi_master.v` | SPI master; iki kez örneklenir (Pmod JA ve Pmod JB) |
| `rtl/i2c_master.v` | I2C master, açık-drain (Pmod JB üst sırası) |
| `rtl/busfault.v` | Eşlenmemiş bir adrese ilk erişimi yakalar ve IRQ 5 yükseltir |

## Bus protokolü

CPU'nun yerel bellek arayüzü, değişmeden:

- `mem_valid` + `mem_addr` + `mem_wstrb` (sıfırdan farklı = yazma) çıkar; erişim
  `mem_ready`'nin yüksek olduğu clock'ta tamamlanır. `mem_instr` fetch'leri işaretler.
- Seçilebilir her bölge **tam boyutlu** decode edilir (bir taban ve bir bit sayısıyla
  `in_region()`); upstream referans SoC'nin 16 MB'lık üst bayt pencereleriyle değil.
  Hiçbirine uymayan adres `unmapped_sel`'e düşer.
- **Her erişim her zaman onaylanır.** Eşlenmemiş okumalar sıfır döndürür, eşlenmemiş
  yazmalar atılır, ama `mem_ready` yine yükselir; bu yüzden hatalı bir işaretçi çekirdeği
  kilitleyemez. Bunun yerine `rtl/busfault.v` ilk böyle adresi kaydeder ve IRQ 5 yükseltir
  ([NULL koruma bandı](memory-map.md#the-null-guard-band)). Salt-okunur boot ROM'a ve
  flash penceresine yazmalar da aynı şekilde atılır ama onaylanır.
- BRAM, heap BRAM ve boot ROM (okumalar), seçimden bir clock sonra kayıtlı bir `ready` ile
  onaylar. Çoğu çevre birimi aynı clock'ta kombinasyonel olarak onaylar; UART veri
  register'ı, iki SPI veri register'ı ve I2C kontrol/veri register'ları transferleri
  bitene kadar `mem_ready`'yi düşük tutar, yani onlara bir yazma CPU'yu transferin
  süresi kadar durdurur. Flash penceresinin ready'si `flash_cache`'ten gelir: hit'te
  kısa sabit gecikme, miss'te tam bir SPI satır doldurma ([Flash cache](flash-cache.md)).
- Okumalar, `soc.v`'nin sonundaki, aynı `*_sel` sinyalleriyle seçim yapan tek bir
  `mem_rdata` mux'ından geçer.

## Saat ve reset { #clock-and-reset }

`board/basys3/top.v` ikisini de üretir ve tasarımda başka hiçbir şey üretmez:

- **Saat:** 100 MHz osilatör bir `MMCME2_BASE`'i besler (VCO 1000 MHz, çıkış bölümü 20)
  ve bir `BUFG` üzerinde tek 50 MHz sistem saatini verir. 50 MHz seçildi çünkü `spimemio`
  SCK'yı sistem clock'u başına bir kez çevirir, yani SCK = 25 MHz, ve Basys 3 flash'ı
  düz `0x03 READ`'i 40 MHz'te sınırlar: 100 MHz sistem saati onu spesifikasyon dışına
  sürerdi.
- **Reset:** `btnC` ve MMCM `LOCKED` sinyali ayrı ayrı iki flip-flop'lu bir
  senkronlayıcıdan (`ASYNC_REG`) geçer. Düğme basılıyken ya da MMCM kilitsizken, ve
  ikisi de düzeldikten sonra 1024 clock boyunca `resetn` düşük tutulur; böylece CPU ilk
  fetch'ini yapmadan önce saat kararlıdır. `btnC` bu yüzden tam bir reset'tir:
  `bootfsm` baştan başlar ve 2 sn'lik senkron penceresini yeniden açar.
- **Flash saati:** 7-series'te CCLK pini sıradan G/Ç olarak sürülemez; `STARTUPE2`
  `flash_clk`'yı ona yönlendirir (`USRCCLKO`, `USRCCLKTS` 0'a bağlı). Bu primitive
  ayrıca açık kaynak akışın neden openXC7 fork'u nextpnr'a ihtiyaç duyduğunun sebebidir,
  bkz. [Açık kaynak akış](open-source-flow.md).
- **QSPI veri hatları:** dört `IOBUF`, `spimemio`'nun `oe`/`do`/`di` üçlülerini çift
  yönlü `QspiDB[3:0]` pinlerine çevirir; chip select düz bir çıkıştır.

## CPU yapılandırması

`rtl/soc.v`'de örneklendiği haliyle picorv32:

| Parametre | Değer | Neden |
|---|---|---|
| ISA | rv32im, `c` yok | `COMPRESSED_ISA=0`; toolchain bayrakları uymalı (`-march=rv32im -mabi=ilp32`) |
| `ENABLE_FAST_MUL` / `ENABLE_DIV` | 1 / 1 | kısmi çarpımlı çarpıcı (4 DSP48E1) ve DSP maliyeti olmayan seri bölücü |
| `BARREL_SHIFTER` | 1 | |
| `ENABLE_IRQ`, `ENABLE_IRQ_QREGS`, `ENABLE_IRQ_TIMER` | 1 | picorv32'nin q-register'lı kendi kesme düzeni ve yerleşik geri sayım timer'ı |
| `ENABLE_COUNTERS` | 1 (`COUNTERS64` 0) | `rdcycle`/`rdinstret`, 32 bit; 50 MHz'te ~86 sn'de sarar |
| `CATCH_MISALIGN`, `CATCH_ILLINSN` | 1, 1 | hizasız erişim ve geçersiz komut, trap yerine IRQ 2 ve IRQ 1 yükseltir |
| `PROGADDR_RESET` | `0x1FFF0000` | boot ROM: `bootfsm` core 0'ı bıraktığında trampoline'e girer; trampoline uygulamaya atlar |
| `PROGADDR_IRQ` | `0x20000080` | BRAM'deki IRQ giriş stub'ı |
| `STACKADDR` | `0x20008000` | ana BRAM'in tepesi |
| `LATCHED_IRQ` | `0x00000007` | yalnızca üç çekirdek olayı latch'li kalır; harici hatlar seviyedir |

`soc.v`, üç adresin decode tablosunun eşlediği bölgelerin içinde olduğunu
elaboration zamanında `$error` korumalarıyla kontrol eder; böylece boot/vektör/stack
düzenini bozan bir elle düzenleme kartta değil elaboration'da başarısız olur.

## Kesmeler { #interrupts }

Core başına: çift çekirdek çalışmasından beri 3 ve 4 numaralı hatlar core başına
(`IRQ_ROUTE`) yönlendirilir, 6 ve 7 core başına IPC kaynaklarıdır.

| IRQ | Kaynak | Notlar |
|---|---|---|
| 0 | picorv32 timer'ı | tek atımlık geri sayım (`timer` komutu), core'un kendisinin |
| 1 | `ebreak` / geçersiz komut | çekirdek içi |
| 2 | hizasız erişim / bus hatası | çekirdek içi |
| 3 | `SWITCH` (`gpio`), `IRQ_ROUTE` bit 1:0 ile yönlendirilir | seviye, herhangi bir `IRQ_PEND` biti set olduğu sürece yüksek |
| 4 | `BUTTON` (`gpio`), `IRQ_ROUTE` bit 3:2 ile yönlendirilir | seviye, aynı |
| 5 | `BUSFAULT` | seviye, `PEND` set olduğu sürece yüksek |
| 6 | IPC: benim RX FIFO'm boş değil | core başına, o core'un `FIFO_IE`'siyle kapılanır |
| 7 | IPC: doorbell (`DB_PEND & DB_IE`) | core başına, çekirdekler arası uyandırma |
| 8 | DMA: `IRQ_EN`'li biten bir kanal | core başına: kanalı başlatan core; seviye, `DMA->INTR`'a yazarak temizlenir |
| 9..31 | boş | sıfıra bağlı, gelecekteki kaynaklar için bir kanca |

Harici hatlar **`PEND`'e yazarak temizlenen seviyelerdir** (6 ve 7 için FIFO'yu boşaltıp
`DB_PEND`'i temizleyerek), darbe değil; `LATCHED_IRQ`'nun 3..31 bitlerini latch'siz
bırakmasının nedeni budur: varsayılan hepsi-bir latch'leme ile çekirdek, handler'a
girişte hâlâ yüksek olan hattı yeniden latch'ler ve olay başına bir sahte kesme
dağıtırdı. Yazılım tarafı (tek vektör, bir C dağıtıcısı, IRQ başına zayıf handler'lar)
[Yazılım](software.md) sayfasında anlatılır.
