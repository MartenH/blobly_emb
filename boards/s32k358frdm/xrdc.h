/* xrdc.h — the chip's own protection between its bus masters (xrdc.c), which xrdc_map.h's table states. In
 * the images of a node with both software cores, where BOARD_PROTECT_CORES is 1 (s32k358frdm.h). */
#ifndef BLOBLY_S32K358FRDM_XRDC_H
#define BLOBLY_S32K358FRDM_XRDC_H

#ifdef BOARD_SATELLITE
/* CM7_2, before its image runs: one read that the table does not allow it has to be refused, and the
 * controller's log to name it. It clears the log, tells CM7_0 (mu2.h MU2_GUARDED) and returns once CM7_0 has
 * closed the controller to it. Otherwise it stops here for good: a core that nothing holds does not run. */
void xrdc_prove(void);
/* the two regions of CM7_2's MPU that it borrows, this one and the next: the first that its map (mpu_map.h) leaves
 * free, and the application's (mpu.c), which no thread runs with yet */
#define XRDC_LENT (MCU_MPU_REGIONS - 4u)
#else
/* CM7_0, before it starts CM7_2: the table written, locked until the next reset, compared, and in force.
 * 1 = CM7_2 may start; 0 = it may not, and g_core2_fault says why. */
int xrdc_start(void);
/* CM7_2's word that its read was refused. The controller's own registers are closed to it for writing, and from
 * then on every refused access is recorded as a crash and restarts the ECU. 1 = CM7_2 may run its image; 0 = they
 * are not closed, and g_core2_fault says why. */
int xrdc_proven(void);
#endif

#endif
