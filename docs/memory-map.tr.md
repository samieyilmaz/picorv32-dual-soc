# Bellek haritası { #memory-map }

## Kim neyi görür

<div class="diagram" markdown="0">
--8<-- "docs/assets/diagrams/memmap.tr.svg"
</div>

Aşağıdaki tabloda her adres, boyut ve register bloğu ayrıntılı olarak var.

## Adres tablosu

| CPU adresi | Boyut | Hedef |
|---|---|---|
| `0x00000000`–`0x07FFFFFF` | 128 MB | **Eşlenmemiş**, NULL koruma bandı (aşağıya bak) |
| `0x08000000`–`0x081FFFFF` | 2 MB | Flash penceresi, salt-okunur, `flash_cache` üzerinden okunur → fiziksel flash `0x200000`–`0x3FFFFF`; `.text`/`.rodata`'yı tutar, yerinde çalıştırılır |
| `0x08001000` | — | Uygulama girişi: `.boot`, bootloader'ın atladığı `Reset_Handler` (`APP_ENTRY_ADDR`) |
| `0x1FFF0000`–`0x1FFF1FFF` | 8 KB | Boot ROM, salt-okunur (yazmalar atılır ama onaylanır), çift portlu (tile başına bir okuma portu, arbiter yok, `rtl/bootrom.v`): donanım bootloader'ı bıraktıktan sonra core 0'ın girdiği trampoline (`PROGADDR_RESET`) ve `0x1FFF1F00`'daki core 1 başlangıç stub'ı (`PROGADDR_RESET_C1`): ROM imajının tamamı `fw/boot/trampoline.S`, ~40 kelime |
| `0x20000000`–`0x20007FFF` | 32 KB | BRAM (`rtl/bram.v`): IRQ başlığı (tabanda `.isr_vector`, `0x20000080`'de `.itcm` = `PROGADDR_IRQ`), sonra `.data`, `.bss`, stack |
| `0x30000000`–`0x30007FFF` | 32 KB | Heap BRAM: ikinci, bağımsız bir `rtl/bram.v` örneği, yalnızca heap'e ayrılmış, bkz. aşağıda [Heap BRAM](peripherals.md#heap-bram) |
| `0x40000000` | 4 B | UART clock bölücüsü |
| `0x40000004` | 4 B | UART verisi |
| `0x40000008` | — | **Eşlenmemiş**, gelecekteki bir UART `STATUS` register'ı için ayrılmış, bilerek decode edilmez ([UART](peripherals.md#uart)) |
| `0x40020000` | 64 B | `LED` GPIO bloğu (`rtl/gpio.v`): `+0x0`..`+0xC`'de `OUT`/`OUT_SET`/`OUT_CLR`/`OUT_XOR`, sonra `IN`, `DIR`/`DIR_SET`/`DIR_CLR`, `IRQ_RISE`/`IRQ_FALL`/`IRQ_PEND` ([GPIO](peripherals.md#gpio)); `OUT[15:0]` → LD0–LD15. Takma-ad register'ları bitleri tek yazmada değiştirir, yani aynı bloğun farklı bitlerini yazan iki çekirdek birbirinin işini bozmaz |
| `0x40020400` | 64 B | `SWITCH` GPIO bloğu, aynı düzen: 16 yalnızca-giriş pini, debounce'lu, IRQ 3 |
| `0x40020800` | 64 B | `BUTTON` GPIO bloğu, aynı düzen: 4 yalnızca-giriş pini, debounce'lu, IRQ 4 |
| `0x40020C00` | 4 B | `SEG7` tarayıcı register'ı: 4 basamaklı 7 segment, basamak başına bir ham segment baytı (`[8n+6:8n]` = A–G segmentleri, `[8n+7]` = ondalık nokta, 1 = yanık), donanım taraması (`rtl/seg7.v`); font yazılımdadır, `fw/devices/seg7/` |
| `0x40021000` | 4 B | `SPI` `DIV`: clock bölücü |
| `0x40021004` | 4 B | `SPI` `CTRL`: CPOL/CPHA/CS |
| `0x40021008` | 4 B | `SPI` `DATA`: bloklayan tam çift yönlü bayt transferi (`rtl/spi_master.v`), Pmod JA |
| `0x4002100C` | 4 B | `SPI` `STATUS`: meşgul + FIFO sayaçları, salt-okunur |
| `0x40021010` | 4 B | `SPI` `TXW`: TX FIFO'ya 4 bayt kuyruğa alır (burst yolu) |
| `0x40021014` | 4 B | `SPI` `RXN`: N bayt içeri clock'lar, önce RX FIFO'yu temizler |
| `0x40021018` | 4 B | `SPI` `RXW`: RX FIFO'dan 4 bayt çeker, 4 bayt kuyruğa girene dek bloklar |
| `0x40021400` | 4 B | `SPI1` `DIV`: clock bölücü |
| `0x40021404` | 4 B | `SPI1` `CTRL`: CPOL/CPHA/CS |
| `0x40021408` | 4 B | `SPI1` `DATA`: bloklayan tam çift yönlü bayt transferi, ikinci `rtl/spi_master.v` örneği, Pmod JB |
| `0x4002140C` | 4 B | `SPI1` `STATUS`: `SPI` `STATUS` ile aynı düzen |
| `0x40021410` | 4 B | `SPI1` `TXW`: TX FIFO'ya 4 bayt kuyruğa alır |
| `0x40021414` | 4 B | `SPI1` `RXN`: N bayt içeri clock'lar, önce RX FIFO'yu temizler |
| `0x40021418` | 4 B | `SPI1` `RXW`: RX FIFO'dan 4 bayt çeker, 4 bayt kuyruğa girene dek bloklar |
| `0x40021800` | 64 B | `JA_GPIO` GPIO bloğu, aynı düzen: ekranın DC (bit 0) ve RST (bit 1) pinleri, Pmod JA |
| `0x40022000` | 4 B | `I2C` `DIV`: clock bölücü |
| `0x40022004` | 4 B | `I2C` `CTRL`: START/STOP/NACK/RXACK |
| `0x40022008` | 4 B | `I2C` `DATA`: bloklayan bayt yazma/okuma (`rtl/i2c_master.v`), Pmod JB üst sırası (JB7/JB8) |
| `0x4002200C` | — | **Eşlenmemiş**, gelecekteki bir `I2C` `STATUS`/IRQ register'ı için ayrılmış, bilerek decode edilmez ([I2C master](peripherals.md#i2c-master-pmod-jb-top-row)) |
| `0x40023C00` | 4 B | `spimemio` yapılandırması (quad / DDR / dummy cycle): bizimki flash denetleyicisinin yapılandırma register'ının *kendisidir* |
| `0x40030000` | 4 KB | IPC bloğu, çekirdekler arası register'lar ([Çevre birimleri](peripherals.md#ipc-block) ve [Çift çekirdek tasarımı](dual-core-design.md)): `CORE_ID`, 16 kilit, 2 FIFO, doorbell, core1 run kontrolü, `IRQ_ROUTE`, `ACCESS`: her zaman iki çekirdeğe de açık; IRQ 6 = bu core'un RX FIFO'su boş değil, IRQ 7 = doorbell |
| `0x40040000` | 256 B | DMA motoru register'ları: dört kanal (`0x20*n`'de `SRC`/`DST`/`CNT`/`CTRL`/`STATUS`), `+0x80`'de `INTR`, `+0x84`'te `ACTIVE` ([Çevre birimleri](peripherals.md#dma-engine) ve [DMA motoru](dma-design.md)): IPC bloğu gibi iki çekirdeğe de açık; motorun kendisi onlara erişemez; IRQ 8 = bir kanalın bitişi |
| `0x60000000` | 4 KB | Mailbox RAM, **alt yarı**: `.shared`/`.shared_bss` (iki çekirdeğin de gördüğü paylaşımlı değişkenler; `fw/sdk/picorv_soc/linker/picorv_soc.ld` yerleştirir ve korur) |
| `0x60001000` | 4 KB | Mailbox RAM, **üst yarı**: IPC katmanının kendi sabit bölgesi (`fw/sdk/hal/ipc/ipc.h`): mesaj havuzunun 47 bloğu ve log halkası; ikisini de kullanmayan bir program ona dokunmaz |
| `0xE000ED00` | 16 B | `BUSFAULT` register bloğu (`ADDR`/`INFO`/`PEND`), IRQ 5: bkz. [Bus hatası kaydedicisi](peripherals.md#bus-fault-recorder) |

DMA motoru tam olarak üç şeyin bus master'ıdır: iki SPI bloğu
(`0x40021000`/`0x40021400`, onların `TXW`/`RXW`'si) ve mailbox RAM. Okuyacağı ya da
dolduracağı bir tampon paylaşımlı bellekte olmalıdır; bir core'un özel RAM'i, heap'i ve
flash onun bus'ında değildir. Bkz. [DMA motoru](dma-design.md).

Paylaşımlı bölge üzerine iki not. **Çevre birimleri ve mailbox RAM iki çekirdeğe de
açıktır**, ama her çevre biriminin `ACCESS[d]` register'ı hangi çekirdeklerin onu
kullanabileceğine karar verir: reset sonrası yalnızca core 0, ve `ipc_setup()` bazılarını
core 1'e (ya da ikisine) verip atamayı kilitler; maskenin izin vermediği bir core eşlenmemiş
tarzı bir onay alır (okuma 0, yazma atılır, kendi BUSFAULT'una kaydedilir); IPC bloğu ve
mailbox RAM her zaman ikisine de açıktır. **İki mailbox yarısı tek bir block RAM'dir**
(8 KB, `rtl/soc.v`'te `MBOX_BASE`), reset'in temizlemediği bir block RAM; bu yüzden core 0'ın
`Reset_Handler`'ı her çalıştırmada iki bölümü de hazırlar.

Çevre birimleri 1 KB aralıklarla dizilir, ama aralık decode demek değildir: her biri tam
boyutlu (4 B ya da 16 B'lık pencere) decode edilir; yani slot'lar arasındaki boşluklar ve
bir slot içindeki her gerçekleştirilmemiş register (UART `+0x8` dahil) eşlenmemiş
her-şeyi-yakala yoluna düşer ve sıfır okumak yerine `BUSFAULT` tarafından kaydedilir.

BRAM, boot ROM ve flash penceresi, her biri tam boyutlu bir pencere olarak decode edilir
(gerçek destek kapasitesine uyan tek bir bit-dilimi karşılaştırması); upstream picosoc
referans tasarımının aşırı büyük 16 MB'lık üst bayt pencereleri gibi değil. Bu, sınır dışı
bir erişimin sessizce gerçek belleğe geri yansımak yerine eşlenmemiş her-şeyi-yakala yoluna
(onaylanır, sıfır okunur) düşmesini sağlar.

Yazılım tarafındaki bu tablo (`fw/sdk/picorv_soc/picorv_soc.h`), `rtl/soc.v`'nin decode
tablosunun elle yapılmış bir kopyasıdır; yani ikisi elle senkron tutulmalıdır.
`rtl/soc.v` ayrıca elaboration sırasında `PROGADDR_RESET`'in boot ROM içine,
`PROGADDR_IRQ`'nun BRAM içine ve `STACKADDR`'ın BRAM'in tepesine düştüğünü doğrular.

## NULL koruma bandı { #the-null-guard-band }

**`0x08000000`'ın altında hiçbir şey decode edilmez, yani haritanın alt 128 MB'ı.** BRAM
sıfırda başlayabilirdi (eskiden öyleydi), ama o zaman 0 adresi, IRQ vektör tablosunu tutan
canlı, yazılabilir bellekti; bir null işaretçi yazması tabloyu sessizce bozar ve ancak
sonradan dağıtıcıdan vahşi bir atlama olarak ortaya çıkardı. BRAM'i `0x20000000`'a ve
flash penceresini `0x08000000`'a taşımak (bu sırada bant 64 KB'tan şimdiki 128 MB'a
büyüdü), flash penceresinin altındaki her şeyi eşlenmemiş her-şeyi-yakala yoluna bırakır
ve oraya düşen her erişim artık yalnızca atlatılmaz, *raporlanır*:

| Null işaretçi ile erişim | Sonuç |
|---|---|
| yazma | `unmapped_sel` tarafından atılır (yine onaylanır, yani kilitlenme yok): vektör tablosu bozulamaz, **ve** aşağıdaki `BUSFAULT` tarafından **kaydedilir**, IRQ 5 yükselir |
| okuma | sıfır döner **ve** `BUSFAULT` tarafından kaydedilir, IRQ 5 |
| çağrı | `0x00000000`'ı fetch eder, geçersiz bir komut → `CATCH_ILLINSN` bunu IRQ 1 olarak raporlar (kesmeler hâlâ maskeliyse `trap`/LD15): fetch'in kendisi *de* eşlenmemiş bir erişimdir, yani `BUSFAULT` onu da `INFO`'nun komut-fetch biti set olarak kaydeder |

`rtl/busfault.v`, `rtl/tile.v`'de tile başına bir kez örneklenir (her core'un haritasında
`0xE000ED00`) ve her tile'ın `ext_unmapped`'ının yanında durur: decode'un sahiplenmediği
**ilk** erişimi, haritanın neresinde olursa olsun, kaydeder ve IRQ 5 yükseltir; adresi,
bir yazma ve/veya komut fetch'i olup olmadığını saklar. `unmapped_sel` aynı kalır (hemen
onaylar, sıfır okur); kaydedici yalnızca gözlemler. "İlk" önemlidir: ilki servis edilmeden
gelen ikinci bir hatalı erişim yalnızca bir taşma biti set eder ve özgün adresi
bozmaz; teşhis değeri olan ilkidir. Register düzeni için bkz.
[Bus hatası kaydedicisi](peripherals.md#bus-fault-recorder); bir programın onu UART
üzerinden nasıl raporladığı (adres, okuma/yazma/fetch, taşma bayrağı) için
`fw/sdk/picorv_soc/irq/irq.c`'deki `Fault_Handler`'a bak.

Bant `0x08000000`'ın altındaki her şeyi kapsar; bu yüzden null bir tabandan yapılan
yapı-göreli erişimler (`((struct foo *)0)->field`) ona defalarca düşer. Bu, bir gerçek
uygulama çalıştırması boyunca `unmapped_sel`'i izleyen, artık emekli bir tam-SoC
testbench'iyle simülasyonda doğrulandı ([Doğrulama durumu](verification.md)); özellik
yapısı gereği hâlâ geçerlidir. `make simdual`'in `dualcore_own` programı, reddedilen
erişimlerin her core'un `BUSFAULT`'unda kaydedilmesini sınar; gerçek bir uygulamadan
null işaretçi yazması, okuması ya da çağrısı ise yalnızca donanımda denenir.

Flash aygıtı 4 MB'tır, yani CPU adresi `0x08000000` bir flash *ofseti* olamaz: bir **CPU
adresidir** ve decoder pencereyi +2 MB kaydırarak fiziksel flash `0x200000`'a oturtur. Bu,
yükü FPGA bitstream'inin hemen üstüne yerleştirirken
`fw/sdk/picorv_soc/linker/picorv_soc.ld`'ye temiz bir `0x08000000` başlangıcı bırakır.

**Bu 2 MB ofseti ya da ona kilitli bir değeri tutan birkaç yer vardır ve uyumlu olmalıdır:**
`rtl/soc.v`'teki `FLASH_PHYS_BASE` parametresi, üst `Makefile`'da ve `fw/CMakeLists.txt`'te
`FLASH_OFFSET` (ilki ikincisine geçirir), `rtl/bootfsm.v`'deki `FLASH_BASE` (bootloader'ın
uygulama bölgesi tabanı; orada, `APP_SIZE`, `CANARY_PHYS` ve `APP_ENTRY` gibi, sabit bir
sayıdır; `tools/isp.py` tabanı yansıtır) ve CPU tarafındaki
`rtl/soc.v`'te `FLASH_BASE` / `fw/sdk/picorv_soc/linker/picorv_soc.ld`'de `FLASH` çifti,
ki birbirine eşit olmalıdır. (`flow/vivado/mcs.tcl` kopya tutmaz: JTAG yalnızca
bitstream'i taşır, yani imaj akışı ofsete asla ihtiyaç duymaz.) Bunların "birlikte
hareket ettiğine" gözle güvenilmelidir. `rtl/soc.v` ayrıca kendi `FLASH_PHYS_BASE`
varsayılanının 2 MB hizalı olduğunu ve taban + pencerenin 4 MB aygıta sığdığını
elaboration sırasında doğrular.

`rtl/bootfsm.v`'de bu ofsetin yarattığı taban-boyut tuzağına dikkat: `FLASH_BASE` (bir
taban) ve `APP_SIZE` (bir boyut) bugün ikisi de `0x200000`'dır, ama yalnızca ofset ve
pencere ikisi de 2 MB olduğu için; biri diğerinden türetilmemiştir.
`tools/isp.py`'de de aynı çift vardır (yalnızca çevrimdışı `--selftest` iskeleti için
kullanılan sabit `MAX_IMAGE` boyutu ve sahte kartın sentetik `'I'` cevabında bildirdiği
taban); gerçek yükleme yolu ikisini de hiç kullanmaz, hem tabanı hem boyutu gerçek
kartın kendi `'I'` cevabından okur.
