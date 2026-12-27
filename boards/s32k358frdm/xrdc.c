/* xrdc.c — the S32K358's domain controller (XRDC) in force: the chip itself holds CM7_2, DMA and every other
 * bus master to the table in xrdc_map.h (docs/memory-protection.md "Outside the cores"). An MPU holds only
 * the core it is in, and only while that core's code leaves it on; this one no core can switch off, once
 * CM7_0 has locked it, before the next reset.
 *
 * In order, all of it before CM7_2 has a bus:
 *   CM7_0  writes the table, reads it back, switches the controller on and reads it back again (xrdc_start).
 *          Only then does it start CM7_2 (xcore_release.c)
 *   CM7_2  tries one read the table does not allow it, and says so once it was refused (xrdc_prove)
 *   CM7_0  finds that read in the controller's log, clears the log and turns its interrupt on (xrdc_proven)
 *
 * From then on a refused access ends as any crash does: a record (crash.h, CRASH_REFUSED) and a restart. A
 * core that is refused takes a bus fault and writes its own record; what was refused to DMA only the log
 * knows, and CM7_0 writes the record (XRDC_IRQHandler).
 *
 * The boot manager leaves the controller alone, and so does a node with one core.
 *
 * Sources: those of xrdc_map.h, and the bench for what the chip's own start-up code has locked (its
 * g_xrdc_chips_rows). It does not hold CM7_2 yet (#578, docs/s32k358.md "The protection between the cores"),
 * and whether the table outlives the restart after a crash is not known. tools/xrdc runs this file against a
 * model of the controller. */
#if BOARD_PROTECT_CORES
#include "xrdc.h"
#include "xrdc_map.h"
#include "S32K358_MC_ME.h"
#include "S32K358_MU.h"

#ifdef XRDC_HOST
#include "xrdc_host.h" /* tools/xrdc: the registers as plain memory, and what stands in for the core */
#else
#include "mu2.h"
#define XRDC IP_XRDC
#define MC_ME IP_MC_ME
#define MU2A IP_MU_2__MUA
#define SYNC() __asm__ volatile("dsb\n\tisb" ::: "memory")
#define DEBUGGED() ((CoreDebug->DHCSR & CoreDebug_DHCSR_C_DEBUGEN_Msk) != 0u)
#define STOP() __asm__ volatile("bkpt #0")
#define IRQ_ON()                          \
	do {                                  \
		NVIC_SetPriority(XRDC_IRQn, 4u);  \
		NVIC_ClearPendingIRQ(XRDC_IRQn);  \
		NVIC_EnableIRQ(XRDC_IRQn);        \
	} while (0)
#define IRQ_OFF() NVIC_DisableIRQ(XRDC_IRQn)
#define MASKED() __get_PRIMASK()
#define MASK(on) __set_PRIMASK(on)
#endif
/* crash.c calls crash_log on its way out of a fault, where the FPU is not to be touched */
#define NO_FPU __attribute__((target("general-regs-only")))

#ifdef BOARD_SATELLITE
/* A read that may fault: nonzero = it did. FAULTMASK switches this core's own MPU off for the read
 * (MPU_CTRL.HFNMIENA is 0, mpu.c), which so reaches the bus, and with CCR.BFHFNMIGN the refusal is a flag
 * instead of a fault. */
static uint32_t refused(uint32_t address) {
	uint32_t ccr = SCB->CCR, mask = __get_FAULTMASK();
	SCB->CCR = ccr | SCB_CCR_BFHFNMIGN_Msk;
	__set_FAULTMASK(1);
	SCB->CFSR = SCB_CFSR_BUSFAULTSR_Msk; /* write-one-to-clear */
	SYNC();
	(void)*(volatile uint32_t *)address;
	SYNC();
	uint32_t bus = SCB->CFSR & SCB_CFSR_BUSFAULTSR_Msk;
	SCB->CFSR = bus;
	__set_FAULTMASK(mask);
	SCB->CCR = ccr;
	SYNC();
	return bus;
}

void xrdc_prove(void) {
	/* the last word of CM7_0's RAM */
	if (refused(XRDC_SRAM_1 - 4u) == 0u) {
		__asm__ volatile("cpsid i" ::: "memory");
		for (;;) {
		}
	}
	mu2_ask(MU2_GUARDED);
}
#else

/* the fields of a master's word, of either form: what the header names no field for is not compared */
#define MDA_CORE                                                                                                    \
	(XRDC_MDA_W0_0_DFMT0_VLD_MASK | XRDC_MDA_W0_0_DFMT0_LK1_MASK | XRDC_MDA_W0_0_DFMT0_DFMT_MASK                    \
	 | XRDC_MDA_W0_0_DFMT0_PID_MASK | XRDC_MDA_W0_0_DFMT0_PIDM_MASK | XRDC_MDA_W0_0_DFMT0_PE_MASK                  \
	 | XRDC_MDA_W0_0_DFMT0_DIDS_MASK | XRDC_MDA_W0_0_DFMT0_DID_MASK)
#define MDA_OTHER                                                                                                   \
	(XRDC_MDA_W0_1_DFMT1_VLD_MASK | XRDC_MDA_W0_1_DFMT1_LK1_MASK | XRDC_MDA_W0_1_DFMT1_DFMT_MASK                    \
	 | XRDC_MDA_W0_1_DFMT1_DIDB_MASK | XRDC_MDA_W0_1_DFMT1_SA_MASK | XRDC_MDA_W0_1_DFMT1_PA_MASK                    \
	 | XRDC_MDA_W0_1_DFMT1_DID_MASK)
/* a row's rights, and that it goes by them alone: no semaphore */
#define RIGHTS                                                                                                      \
	(XRDC_PDAC_W0_D0ACP_MASK | XRDC_PDAC_W0_D1ACP_MASK | XRDC_PDAC_W0_D2ACP_MASK | XRDC_PDAC_W0_D3ACP_MASK          \
	 | XRDC_PDAC_W0_SNUM_MASK | XRDC_PDAC_W0_SE_MASK)
/* a row counts, and is read-only until the next reset */
#define ROW_LOCKED (XRDC_PDAC_W1_VLD_MASK | XRDC_PDAC_W1_LK2(3u))
#define ROW_STATE (XRDC_PDAC_W1_VLD_MASK | XRDC_PDAC_W1_LK2_MASK)
_Static_assert(XRDC_PDAC_W1_VLD_MASK == XRDC_XRDC_MRGD_W3_VLD_MASK && XRDC_PDAC_W1_LK2_MASK == XRDC_XRDC_MRGD_W3_LK2_MASK
	&& XRDC_PDAC_W0_SNUM_MASK == XRDC_XRDC_MRGD_W2_SNUM_MASK && XRDC_PDAC_W0_SE_MASK == XRDC_XRDC_MRGD_W2_SE_MASK,
	"a peripheral's row and a memory's end alike");
#define SWITCHED_ON (XRDC_CR_GVLD_MASK | XRDC_CR_LK1_MASK)

/* a register of the controller by its address, for g_core2_fault_reg */
#define ADDRESS_OF(reg) (IP_XRDC_BASE + (uint32_t)((uintptr_t)(reg) - (uintptr_t)XRDC))

/* One word of the table, compared, and written where it differs and may be. 0 = it holds something else. */
static int word(int write, volatile uint32_t *reg, uint32_t value, uint32_t fields) {
	if (((*reg ^ value) & fields) == 0u) return 1;
	if (!write) return board_core2_fault(CORE2_FAULT_TABLE, ADDRESS_OF(reg));
	*reg = value;
	return 1;
}

/* a peripheral's row (xrdc_map.h says which are read back) */
static int slot_row(int write, uint32_t slot) {
	volatile uint32_t *row = (volatile uint32_t *)&XRDC->PDAC_SLOT[0] + 2u * slot;
	uint32_t needs = 0;
	enum xrdc_slot_kind kind = xrdc_slot_kind(slot, &needs);
	int open = write && (row[1] & XRDC_PDAC_W1_LK2_MASK) == 0u;
	if (!open && kind != XRDC_SLOT_OURS) {
		if (write || kind == XRDC_SLOT_UNKNOWN) return 1;
		return word(0, &row[0], needs, needs) && word(0, &row[1], XRDC_PDAC_W1_VLD_MASK, XRDC_PDAC_W1_VLD_MASK);
	}
	return word(open, &row[0], xrdc_slot_rights(slot), RIGHTS) && word(open, &row[1], ROW_LOCKED, ROW_STATE);
}

/* a memory's row that xrdc_map.h does not name. Rows that overlap add up, so one that is not ours would open
 * what ours close: it does not count, or, where it is the security core's to fill, it opens nothing to CM7_2
 * and to DMA but what the chip is known to open */
static int spare_row(int write, uint32_t mrc, uint32_t n) {
	volatile uint32_t *row = &XRDC->MRGDN[mrc][n].XRDC_MRGD_W0;
	if (mrc == 0u && n >= XRDC_HSE_ROWS) {
		if (write || (row[3] & XRDC_XRDC_MRGD_W3_VLD_MASK) == 0u) return 1;
		uint32_t first = row[0] & XRDC_XRDC_MRGD_W0_SRTADDR_MASK, last = row[1] | ~XRDC_XRDC_MRGD_W1_ENDADDR_MASK;
		for (uint32_t i = 0; i < sizeof g_xrdc_chips_rows / sizeof g_xrdc_chips_rows[0]; i++) {
			if (g_xrdc_chips_rows[i].first <= first && last <= g_xrdc_chips_rows[i].last && first <= last) return 1;
		}
		return word(0, &row[2], 0u, XRDC_PDAC_W0_D1ACP(XRDC_OPEN) | XRDC_PDAC_W0_D2ACP(XRDC_OPEN));
	}
	int open = write && (row[3] & XRDC_XRDC_MRGD_W3_LK2_MASK) == 0u;
	return word(open, &row[3], 0u, XRDC_XRDC_MRGD_W3_VLD_MASK);
}

/* The whole table, written or compared: one walk for both, so that what is compared is what was written. A
 * row's last word, which makes it count and locks it, is written after the others: a write of one of those
 * takes the row out of force. A row that is locked already is compared, not written: 0 while writing = a
 * restart left another one there. */
static int table(int write) {
	volatile uint32_t *master = &XRDC->MDA_W0_0_DFMT0; /* and the next one 32 bytes on */
	for (uint32_t n = 0; n < sizeof g_xrdc_masters / sizeof g_xrdc_masters[0]; n++, master += 8) {
		uint32_t value = g_xrdc_masters[n];
		if (write && n == XRDC_HSE) continue; /* the chip's own word: compared alone */
		int open = write && (*master & XRDC_MDA_W0_0_DFMT0_LK1_MASK) == 0u;
		if (!word(open, master, value, (value & XRDC_MDA_W0_1_DFMT1_DFMT_MASK) != 0u ? MDA_OTHER : MDA_CORE)) return 0;
	}
	for (uint32_t slot = 0; slot < XRDC_SLOTS; slot++) {
		if (!slot_row(write, slot)) return 0;
	}
	uint32_t used[XRDC_MRCN_COUNT] = {0};
	for (uint32_t i = 0; i < sizeof g_xrdc_memories / sizeof g_xrdc_memories[0]; i++) {
		const struct xrdc_memory *m = &g_xrdc_memories[i];
		volatile uint32_t *row = &XRDC->MRGDN[m->mrc][used[m->mrc]++].XRDC_MRGD_W0;
		int open = write && (row[3] & XRDC_XRDC_MRGD_W3_LK2_MASK) == 0u;
		if (!word(open, &row[0], m->first, XRDC_XRDC_MRGD_W0_SRTADDR_MASK)) return 0;
		if (!word(open, &row[1], m->last & XRDC_XRDC_MRGD_W1_ENDADDR_MASK, XRDC_XRDC_MRGD_W1_ENDADDR_MASK)) return 0;
		if (!word(open, &row[2], m->rights, RIGHTS)) return 0;
		if (!word(open, &row[3], ROW_LOCKED, ROW_STATE)) return 0;
	}
	for (uint32_t mrc = 0; mrc < XRDC_MRCN_COUNT; mrc++) {
		uint32_t rows = (XRDC->MRCFG[mrc] & XRDC_MRCFG_NMRGD_MASK) >> XRDC_MRCFG_NMRGD_SHIFT;
		for (uint32_t n = used[mrc]; n < rows && n < XRDC_MRCN_MRGDN_COUNT; n++) {
			if (!spare_row(write, mrc, n)) return 0;
		}
	}
	return 1;
}

/* The log. DERRLOC[domain] names, a bit each, the parts of the controller that refused that domain
 * something: its memory controllers from bit 0, its peripheral controllers from bit 16. Each part keeps every
 * domain's first refusal, in the entry of the bit's number, until it is cleared. The interrupt stays raised
 * as long. Which entries there are any domain reads; an entry is read and cleared by its own domain alone. */
#define LOG_ENTRIES (XRDC_DERRLOC_MRCINST_MASK | XRDC_DERRLOC_PACINST_MASK)
#define CORE_0 0u /* CM7_0's domain, and its record's number */
#define CORE_1 1u /* CM7_2's */

NO_FPU static uint32_t logged(uint32_t domain) { return XRDC->DERRLOC[domain] & LOG_ENTRIES; }

/* the domain to record a refusal of, CM7_2 first: it has more to say than the log. XRDC_DERRLOC_COUNT = none */
static uint32_t refused_domain(void) {
	if (logged(CORE_1) != 0u) return CORE_1;
	uint32_t domain = 0;
	while (domain < XRDC_DERRLOC_COUNT && logged(domain) == 0u) domain++;
	return domain;
}

/* CM7_0 in another domain, for its entries of the log ([RM] 19.7.3.2): 1 = the controller takes it for one of
 * them, which it does some cycles after the write. No interrupt handler runs meanwhile. What this core reaches
 * there of what it otherwise does, xrdc_map.h says. */
#define DID_READS 1000u
static int in_domain(uint32_t domain) {
	XRDC->MDA_W0_0_DFMT0 = XRDC_CM7_0_IN(domain);
	for (uint32_t n = 0; n < DID_READS; n++) {
		SYNC();
		if ((XRDC->HWCFG1 & XRDC_HWCFG1_DID_MASK) == domain) return 1;
	}
	return 0;
}

struct refusal {
	uint32_t address, access;
};
static struct refusal entry(uint32_t domain, uint32_t n) {
	uint32_t was = MASKED();
	MASK(1u);
	(void)in_domain(domain);
	struct refusal r = {XRDC->DERRW0[n].DERR_W0, XRDC->DERRW0[n].DERR_W1};
	(void)in_domain(CORE_0);
	MASK(was);
	return r;
}

/* a domain's entries cleared, 0 = one stays */
static int log_cleared(uint32_t domain) {
	if (logged(domain) == 0u) return 1;
	uint32_t was = MASKED();
	MASK(1u);
	if (in_domain(domain)) {
		for (uint32_t left = logged(domain); left != 0u; left &= left - 1u) {
			XRDC->DERRW0[__builtin_ctz(left)].DERR_W3 = XRDC_DERR_W3_RECR(1u);
		}
		SYNC();
	}
	int back = in_domain(CORE_0);
	MASK(was);
	return (back && logged(domain) == 0u) || board_core2_fault(CORE2_FAULT_LOG, ADDRESS_OF(&XRDC->DERRLOC[domain]));
}

/* 1 = the log is read as what refused accesses leave. Before CM7_2's proof it holds that proof, and what
 * CM7_2 read ahead before its MPU was on, which no crash is to be put down to. */
static int g_watching;

/* A restart may have left the controller as it was, or a part of it: not known from the headers. What the
 * image before this one did not lock is written anew, and what it did has to be the same. */
int xrdc_start(void) {
	g_watching = 0;
	uint32_t clocked = MC_ME->PRTN1_COFB0_STAT;
	if ((clocked & MC_ME_PRTN1_COFB0_STAT_BLOCK30_MASK) == 0u) return board_core2_fault(CORE2_FAULT_CLOCK, clocked);
	uint32_t found = XRDC->CR & SWITCHED_ON;
	if (found == XRDC_CR_GVLD_MASK) {
		XRDC->CR = 0u; /* off while the table is written */
		SYNC();
	}
	if ((found == XRDC_CR_LK1_MASK && !word(0, &XRDC->CR, SWITCHED_ON, SWITCHED_ON)) || !table(1)) {
		board_unlock();
		return 0;
	}
	SYNC();
	if (!table(0)) return 0; /* and the controller stays off: half a table is not one */
	(void)word(1, &XRDC->CR, SWITCHED_ON, SWITCHED_ON);
	SYNC();
	if (!word(0, &XRDC->CR, SWITCHED_ON, SWITCHED_ON) || !table(0)) return 0;
	/* and what the restart was for is not in the log any more, now that this table says what CM7_0 reaches
	 * from another domain */
	for (uint32_t domain = 0; domain < XRDC_DERRLOC_COUNT; domain++) {
		if (!log_cleared(domain)) return 0;
	}
	return 1;
}

/* A core's own bus fault, before crash.c resets the chip for it (crash.h). CM7_2 does not reach the log:
 * CM7_0 looks for it, in xrdc_name_crash. */
NO_FPU void crash_log(volatile uint32_t *record) {
	if ((MC_ME->PRTN1_COFB0_STAT & MC_ME_PRTN1_COFB0_STAT_BLOCK30_MASK) == 0u) return;
	for (uint32_t left = logged(CORE_0); left != 0u; left &= left - 1u) {
		uint32_t n = (uint32_t)__builtin_ctz(left);
		crash_as_refused(record, XRDC->DERRW0[n].DERR_W0, XRDC->DERRW0[n].DERR_W1);
	}
}

void xrdc_name_crash(void) {
	for (uint32_t left = g_watching ? logged(CORE_1) : 0u; left != 0u; left &= left - 1u) {
		struct refusal r = entry(CORE_1, (uint32_t)__builtin_ctz(left));
		crash_name_refused(CORE_1, r.address, r.access);
	}
}

/* how long a core that was refused may take to write its own record */
#define RECORD_US 1000u

/* The controller refused somebody something. With a debugger on this core it stops here, as in a crash: a
 * debugger's own read of what the table closes comes here too. Entered with nothing in the log, it stays off,
 * since it would come again for ever. */
void XRDC_IRQHandler(void) {
	SYNC(); /* a bus fault of this core's own comes first, and does not return */
	uint32_t domain = refused_domain();
	if (domain == XRDC_DERRLOC_COUNT) {
		IRQ_OFF();
		(void)board_core2_fault(CORE2_FAULT_LOG, ADDRESS_OF(&XRDC->DERRLOC[0]));
		return;
	}
	if (DEBUGGED()) STOP();
	if (domain == CORE_1) {
		uint64_t until = board_now_us() + RECORD_US;
		while ((MU2A->RSR & MU_RSR_RF1_MASK) == 0u && board_now_us() < until) {
		}
	}
	if (domain == CORE_1 && (MU2A->RSR & MU_RSR_RF1_MASK) != 0u) {
		xrdc_name_crash();
	} else {
		struct refusal r = entry(domain, (uint32_t)__builtin_ctz(logged(domain)));
		crash_refused(domain == CORE_1 ? CORE_1 : CORE_0, r.address, r.access);
	}
	diag_sys_reset();
}

void xrdc_proven(void) {
	/* the read was of SRAM_0, behind memory controller 1. What CM7_2 read ahead before its MPU was on may
	 * have come first there, so which address the entry holds is not asked */
	if ((logged(CORE_1) & (1u << 1)) == 0u) {
		(void)board_core2_fault(CORE2_FAULT_LOG, ADDRESS_OF(&XRDC->DERRLOC[CORE_1]));
		return;
	}
	if (!log_cleared(CORE_1)) return;
	g_watching = 1;
	IRQ_ON();
	(void)board_core2_fault(0u, 0u);
	if (refused_domain() != XRDC_DERRLOC_COUNT) XRDC_IRQHandler(); /* what was refused to DMA until now */
}
#endif
#endif
