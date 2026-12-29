/* tools/xrdc/xrdc_host.h — what boards/s32k358frdm/xrdc.c is given in place of the chip when it is built for
 * the host (-DXRDC_HOST, xrdc_test.v): its register blocks are xrdc_host.c's memory, and the model there acts
 * on what was written at each SYNC(). */
#ifndef BLOBLY_XRDC_HOST_H
#define BLOBLY_XRDC_HOST_H

extern uint32_t g_host_xrdc[sizeof(XRDC_Type) / 4u];
extern MC_ME_Type g_host_mc_me;
extern MU_Type g_host_mu2a;
extern int g_host_debugged, g_host_stops, g_host_irq;
extern uint32_t g_host_primask;

void host_sync(void);
uint64_t board_now_us(void); /* boards/common/board.h, which every image is compiled with */

#define XRDC ((XRDC_Type *)(void *)g_host_xrdc)
#define MC_ME (&g_host_mc_me)
#define MU2A (&g_host_mu2a)
#define SYNC() host_sync()
#define DEBUGGED() g_host_debugged
#define STOP() (void)g_host_stops++
#define IRQ_ON() (void)(g_host_irq = 1)
#define IRQ_OFF() (void)(g_host_irq = 0)
#define MASKED() g_host_primask
#define MASK(on) (void)(g_host_primask = (on))

#endif
