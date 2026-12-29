/* Host-test stand-in for fw/sdk/picorv_soc/picorv_soc.h: just the
 * names fw/devices/sdspi/sdspi.c and the HAL headers it includes touch
 * (SYS_CLK_HZ, the cycle counter, SPI_TypeDef/SPI1). SPI1 is a plain
 * struct here; the mock spi.h routes its byte transfers to the software
 * SD card in sim/sdcard/sdspi_host_test.c. */
#ifndef PICORV_SOC_H
#define PICORV_SOC_H

#include <stdint.h>

#define SYS_CLK_HZ 50000000u

typedef struct {
    volatile uint32_t CTRL;
    volatile uint32_t DIV;
    volatile uint32_t DATA;
} SPI_TypeDef;

#define SPI_CTRL_CPOL (1u << 0)
#define SPI_CTRL_CPHA (1u << 1)
#define SPI_CTRL_CS   (1u << 2)

extern SPI_TypeDef host_spi1;
#define SPI1 (&host_spi1)

/* what sim/sdcard/host/hal/dma/dma.h and the drivers' DMA paths name */
#define MBOX_BASE      0x60000000u
#define MBOX_SIZE      0x2000u
#define SPI1_RXW_ADDR  0x40021418u
#define SPI_TXW_ADDR   0x40021010u

/* A fake cycle counter. It advances on every call and on every SPI byte
 * (host_cycles is bumped by the mock spi.h), so deadline_t timeouts in the
 * driver expire in a bounded number of polls instead of real time. */
extern uint32_t host_cycles;
static inline uint32_t __picorv32_rdcycle(void)
{
    host_cycles += 100u;
    return host_cycles;
}

#endif /* PICORV_SOC_H */
