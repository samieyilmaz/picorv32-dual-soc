# Sıfırdan başlamak

Bu projeyi temiz bir Linux makinesinde ve bir Basys 3 ile yeniden kurmak için bir
kontrol listesi. Her adım, onu açıklayan sayfaya bağlanır.

## Neye ihtiyacın var

- Bir **Digilent Basys 3** (proje Rev D üzerinde geliştirildi; flash'ı Macronix
  MX25L3233F, JEDEC ID `0xC22016`) ve bir micro-USB kablo.
- Bir Linux PC.
- Bazı örnekler için isteğe bağlı Pmod donanımı: JA'da bir ST7789 ekran, JB'de bir SD
  kart ve bir MCP4725 DAC ([Çevre birimleri](peripherals.md)).

## Kart kurulumu

- **JP1 atlama teli QSPI konumunda** olmalı; böylece FPGA açılışta kendini flash'tan
  yapılandırır. (JTAG konumunda kart bir programcı bekler.)
- PROG/UART yazılı micro-USB portu gereken tek kablodur. İki seri-port benzeri kanallı
  tek bir FT2232 olarak görünür: JTAG (Vivado kullanır) ve
  `/dev/ttyUSB1` üzerindeki UART (`tools/isp.py` kullanır; seninki farklıysa
  `make`'e `PORT=...` ver).
- **btnC** reset düğmesidir. Reset, boot FSM'ini yeniden başlatır ve `make isp` için
  2 sn'lik pencereyi yeniden açar.

## Host yazılımı

| Ne için | Neye ihtiyaç var | Kim kullanır |
|---|---|---|
| yazılım | rv32im/ilp32 bare-metal GCC; CMake >= 3.20; make; Python 3 | `make firmware` ([Yazılım](software.md#toolchain)) |
| `printf`/`malloc` ile yazılım | aynı hedef için derlenmiş newlib-nano | `heap`, `slideshow`, `audio_dac` |
| simülasyon | iverilog (12.0 denendi), Verilator >= 5 (`--timing`; 5.046 denendi) | `make sim*` |
| bitstream, programlama | Vivado (2026.1 denendi), `PATH`'te ya da `VIVADO_DIR=<kurulum dizini>` ile | `make bit mcs program` ([Derleme ve programlama](build.md)) |
| uygulama yükleme | `pyserial` kurulu Python 3 | `make isp` ([Sistem içi programlama](in-system-programming.md)) |

## Adımların sırası

1. **Host araçlarını kart olmadan kontrol et.** `make simcache simarb simgpio
   simbusfault simseg7 simspi simi2c simipc simarb3 simdma simsd simisp
   simdual` her biri için `RESULT: PASS` yazdırmalı (`simisp` tüm SoC'yi donanım
   bootloader'ıyla simüle eder, yaklaşık yarım dakika; `simdual` SoC'nin iki çekirdeğini
   beş gerçek yazılım imajıyla çalıştırır, her biri birkaç saniye) ve
   `python3 tools/isp.py --selftest` `PASS` yazdırmalı. Bkz.
   [Doğrulama durumu](verification.md).
2. **Derle.** `make`, `build/fw/` altındaki tüm yazılım imajlarını ve
   `build/top.bit` bitstream'ini üretir (bitstream için 3-4 dakika).
3. **Bitstream'i flash'a yaz.** Kartı tak, aç, `make mcs program` çalıştır, sonra kartı
   kapatıp aç. Flash'ta uygulama yoksa bootloader programcı olarak kalır ve **LD14
   yanıp söner**.
4. **Uygulama yükle.** `make isp APP=blink`, sonra istenince **btnC**'ye bas. İyi bir
   çalıştırma `CRC OK` ile biter ve LED'ler yürümeye başlar (çıktı ayrıca flash'ın JEDEC
   ID'sini de gösterir, Rev D'de `0x1620c2`). Bundan sonra kart, açıldıktan 2 sn sonra bu
   uygulamayı kendisi başlatır.

Bir adım başarısız olursa, [Bring-up notları](bring-up.md) şimdiye kadar bulunan kart
seviyesindeki tuzakları listeler, [Boot ve flash düzeni](boot-and-flash.md) boot
sırasını ve LD14'ün neden yanıp söndüğünü açıklar.

## Sonra nereye

| Şunu yapmak için… | Oku |
|---|---|
| tüm tasarımı anlamak | [Mimari](architecture.md) |
| bir register ya da adres bulmak | [Bellek haritası](memory-map.md), [Çevre birimleri](peripherals.md) |
| program yazmak | [Yazılım](software.md) |
| RTL'i değiştirmek | [Mimari](architecture.md), sonra yeniden çalıştırılacak testler için [Doğrulama durumu](verification.md) |
| tasarımın neleri yapmadığını bilmek | [Sınırlamalar](limitations.md) |
