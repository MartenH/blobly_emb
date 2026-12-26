/* xrdc.h — the chip's own protection between its bus masters (xrdc.c), which xrdc_map.h's table states. In
 * the images of a node with both software cores, where BOARD_PROTECT_CORES is 1 (s32k358frdm.h). */
#ifndef BLOBLY_S32K358FRDM_XRDC_H
#define BLOBLY_S32K358FRDM_XRDC_H

#ifdef BOARD_SATELLITE
/* CM7_2, before its image runs: one read that the table does not allow it has to be refused. It tells CM7_0
 * so (mu2.h MU2_GUARDED), or stops here for good: a core that nothing holds does not run. */
void xrdc_prove(void);
#else
/* CM7_0, before it starts CM7_2: the table written, locked until the next reset, compared, and in force. What a
 * restart left locked is compared alone, and where it is another table's the chip is restarted in full.
 * 1 = CM7_2 may start; 0 = it may not, and g_core2_fault says why. */
int xrdc_start(void);
/* CM7_2's word that its read was refused: the controller's log has to say so too. From then on every refused
 * access is recorded as a crash and restarts the ECU. */
void xrdc_proven(void);
/* CM7_2 has written a crash record and asks for the restart: where its fault is an access the controller
 * refused, the record says so. */
void xrdc_name_crash(void);
#endif

#endif
