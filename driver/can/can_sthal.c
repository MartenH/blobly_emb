#include "can_port.h"
#include "stm32h7xx_hal.h"
#include <string.h>

/* CAN-FD backend for STM32 H7 over the ST HAL — bare-metal, no AUTOSAR.
 *
 * On the STM32H735G-DK FDCAN1 and FDCAN2 are wired to onboard 3V3 CAN-FD
 * transceivers brought out to the board edge, so buses "0" and "1" map straight
 * to a physical CAN-FD connector with no extra Click/transceiver. FDCAN3's
 * connector is cut off as the board is delivered (docs/porting.md).
 *
 * Clock tree, GPIO AF, and bit timing (nominal + data) are set up by CubeMX in
 * the app's startup (MX_FDCANx_Init, called from main.v before gen.run); this
 * backend only starts/stops the peripheral and moves frames. recv() polls Rx
 * FIFO0, matching the bridge's polled tick — no ISR needed for first bring-up
 * (for lower latency an Rx IRQ only has to wake the polling thread, as
 * boards/common/comm_glue_fdcan.c does for can_fdcan.c; the frames stay in FIFO0). */

extern FDCAN_HandleTypeDef hfdcan1;
extern FDCAN_HandleTypeDef hfdcan2;
extern FDCAN_HandleTypeDef hfdcan3;

static FDCAN_HandleTypeDef *bus_handle(int idx) {
	switch (idx) {
	case 0:  return &hfdcan1;
	case 1:  return &hfdcan2;
	case 2:  return &hfdcan3;
	default: return 0;
	}
}

/* A length is representable only as an exact CAN/CAN-FD DLC: 0..8, or
 * 12,16,20,24,32,48,64. A length like 9..11 would be padded up to the next DLC
 * here, but the generated bridge matches the literal DBC length on rx, so the
 * frame would be discarded. Reject it instead of silently changing the length. */
static int dlc_exact(uint8_t len) {
	if (len <= 8)
		return 1;
	switch (len) {
	case 12:
	case 16:
	case 20:
	case 24:
	case 32:
	case 48:
	case 64:
		return 1;
	default:
		return 0;
	}
}

/* byte count <-> HAL DLC code (the code lives in bits [19:16] of DataLength). */
static uint32_t len_to_dlc(uint8_t len) {
	if (len <= 8)  return (uint32_t)len << 16;   /* FDCAN_DLC_BYTES_0..8 */
	if (len <= 12) return FDCAN_DLC_BYTES_12;
	if (len <= 16) return FDCAN_DLC_BYTES_16;
	if (len <= 20) return FDCAN_DLC_BYTES_20;
	if (len <= 24) return FDCAN_DLC_BYTES_24;
	if (len <= 32) return FDCAN_DLC_BYTES_32;
	if (len <= 48) return FDCAN_DLC_BYTES_48;
	return FDCAN_DLC_BYTES_64;
}
static uint8_t dlc_to_len(uint32_t dlc) {
	switch (dlc) {
	case FDCAN_DLC_BYTES_12: return 12;
	case FDCAN_DLC_BYTES_16: return 16;
	case FDCAN_DLC_BYTES_20: return 20;
	case FDCAN_DLC_BYTES_24: return 24;
	case FDCAN_DLC_BYTES_32: return 32;
	case FDCAN_DLC_BYTES_48: return 48;
	case FDCAN_DLC_BYTES_64: return 64;
	default: return (uint8_t)(dlc >> 16);        /* 0..8 */
	}
}

/* Rx-FIFO0 overrun events per instance (idx 0..2): each is >=1 frame lost (REQ-CAN-DRV-008). */
static uint32_t rx_lost[3];
static uint8_t  hal_closed[3];     /* close() Stopped it deliberately: recovery must not restart */
static uint8_t  hal_recovering[3]; /* INIT cleared, waiting for PSR.BO to clear */
static uint32_t hal_busoff_rec[3]; /* COMPLETED bus-off recoveries since open (REQ-CAN-DRV-009) */

/* Bus-off recovery, ST-HAL backend (REQ-CAN-DRV-009). The HAL owns the controller but exposes
 * the M_CAN registers through hf->Instance, so the recovery is the same as the register backend:
 * on PSR.BO with CCCR.INIT latched, clear INIT to start the ISO 11898-1 sequence. Polled from
 * send()/tx_ready()/recv() at comm-thread cadence, no ISR. A HAL-level restart (Stop/Start after
 * ErrorStatusCallback) would re-run filter config and clear FIFOs for no gain here. */
static void hal_busoff_poll(int h, FDCAN_HandleTypeDef *hf) {
	if (h < 0 || h >= 3 || hal_closed[h] || !hf || !hf->Instance)
		return;
	FDCAN_GlobalTypeDef *c = hf->Instance;
	if (c->PSR & FDCAN_PSR_BO) {
		/* count only a COMPLETED recovery (when PSR.BO clears); clear INIT to (re-)start it, and
		 * re-clear on a re-latch from a still-bad bus — one recovery either way (codex #265 r4). */
		if (c->CCCR & FDCAN_CCCR_INIT) {
			c->CCCR &= ~FDCAN_CCCR_INIT;
		}
		hal_recovering[h] = 1;
	} else if (hal_recovering[h]) {
		hal_recovering[h] = 0;
		hal_busoff_rec[h]++;
	}
}

int blob_can_open(const char *name, int fd_mode) {
	int idx = (name && name[0]) ? (name[0] - '0') : 0;
	FDCAN_HandleTypeDef *hf = bus_handle(idx);
	if (!hf) return -1;
	(void)fd_mode; /* classic vs FD is fixed by the CubeMX bit-timing init */
	/* Accept all ids into FIFO0; tighten with hardware filters in MX init if wanted. */
	HAL_FDCAN_ConfigGlobalFilter(hf, FDCAN_ACCEPT_IN_RX_FIFO0, FDCAN_ACCEPT_IN_RX_FIFO0,
	                             FDCAN_REJECT_REMOTE, FDCAN_REJECT_REMOTE);
	if (HAL_FDCAN_Start(hf) != HAL_OK) return -1;
	/* Fresh session: clear a stale message-lost flag + the tally so a close/reopen of this
	 * bus doesn't report the previous session's overruns ("since open"). */
	__HAL_FDCAN_CLEAR_FLAG(hf, FDCAN_FLAG_RX_FIFO0_MESSAGE_LOST);
	if (idx >= 0 && idx < 3) {
		rx_lost[idx] = 0;
		hal_closed[idx] = 0;
		hal_recovering[idx] = 0;
		hal_busoff_rec[idx] = 0;
	}
	return idx;
}

int blob_can_send(int h, uint32_t id, const uint8_t *data, uint8_t len, int flags) {
	hal_busoff_poll(h, bus_handle(h)); /* send-only callers recover too (codex #265) */
	FDCAN_HandleTypeDef *hf = bus_handle(h);
	if (!hf) return -1;
	if (!dlc_exact(len)) return -1; /* don't pad to a different on-wire length */
	int fd_mode = flags & BLOB_CAN_FLAG_FD;
	FDCAN_TxHeaderTypeDef tx;
	tx.Identifier          = id & 0x1FFFFFFFu;
	tx.IdType              = (flags & BLOB_CAN_FLAG_EXT) ? FDCAN_EXTENDED_ID : FDCAN_STANDARD_ID;
	tx.TxFrameType         = FDCAN_DATA_FRAME;
	tx.DataLength          = len_to_dlc(len);
	tx.ErrorStateIndicator = FDCAN_ESI_ACTIVE;
	tx.BitRateSwitch       = fd_mode ? FDCAN_BRS_ON : FDCAN_BRS_OFF;
	tx.FDFormat            = fd_mode ? FDCAN_FD_CAN : FDCAN_CLASSIC_CAN;
	tx.TxEventFifoControl  = FDCAN_NO_TX_EVENTS;
	tx.MessageMarker       = 0;
	if (HAL_FDCAN_AddMessageToTxFifoQ(hf, &tx, (uint8_t *)data) != HAL_OK) return -1;
	return 0;
}

/* 1 if the Tx FIFO queue has a free slot — the burst sender gates on this so it never
 * overruns the FIFO or blocks. */
int blob_can_tx_ready(int h) {
	FDCAN_HandleTypeDef *hf = bus_handle(h);
	hal_busoff_poll(h, hf);
	return (hf && HAL_FDCAN_GetTxFifoFreeLevel(hf) > 0) ? 1 : 0;
}

/* Wire-done (REQ-BOOT-012): TXBRP still set = a requested transmission not yet
 * completed. Same register the bare-metal backend reads, via the HAL handle. */
int blob_can_tx_idle(int h) {
	FDCAN_HandleTypeDef *hf = bus_handle(h);
	if (!hf)
		return 1;
	hal_busoff_poll(h, hf); /* tx_idle drain path recovers too (codex #265 r3) */
	return hf->Instance->TXBRP == 0u;
}

int blob_can_recv(int h, uint32_t *id, uint8_t *data, uint8_t *len, int *flags) {
	FDCAN_HandleTypeDef *hf = bus_handle(h);
	if (!hf) return -1;
	hal_busoff_poll(h, hf); /* receive-only callers recover too (codex #265 r2) */
	/* Note + clear a FIFO0 message-lost since the last drain, before the empty-check, so a
	 * loss that left the FIFO drained is still counted (REQ-CAN-DRV-008). */
	if (__HAL_FDCAN_GET_FLAG(hf, FDCAN_FLAG_RX_FIFO0_MESSAGE_LOST) && h >= 0 && h < 3) {
		rx_lost[h]++;
		__HAL_FDCAN_CLEAR_FLAG(hf, FDCAN_FLAG_RX_FIFO0_MESSAGE_LOST);
	}
	if (HAL_FDCAN_GetRxFifoFillLevel(hf, FDCAN_RX_FIFO0) == 0) return -1;
	FDCAN_RxHeaderTypeDef rx;
	if (HAL_FDCAN_GetRxMessage(hf, FDCAN_RX_FIFO0, &rx, data) != HAL_OK) return -1;
	if (rx.RxFrameType == FDCAN_REMOTE_FRAME) return -1; /* remote frames carry no payload */
	*id  = rx.Identifier;
	*len = dlc_to_len(rx.DataLength);
	*flags = 0;
	if (rx.IdType == FDCAN_EXTENDED_ID) *flags |= BLOB_CAN_FLAG_EXT;
	if (rx.FDFormat == FDCAN_FD_CAN)    *flags |= BLOB_CAN_FLAG_FD;
	return 0;
}

/* Rx-FIFO0 overrun events since open — recv() samples FDCAN_FLAG_RX_FIFO0_MESSAGE_LOST
 * and accumulates it here (REQ-CAN-DRV-008). */
uint32_t blob_can_rx_overruns(int h) {
	return (h >= 0 && h < 3) ? rx_lost[h] : 0u;
}

uint32_t blob_can_busoff_recoveries(int h) {
	hal_busoff_poll(h, bus_handle(h)); /* poll here too (codex #265 r5) */
	return (h >= 0 && h < 3) ? hal_busoff_rec[h] : 0u;
}

void blob_can_close(int h) {
	FDCAN_HandleTypeDef *hf = bus_handle(h);
	if (h >= 0 && h < 3)
		hal_closed[h] = 1; /* deliberate: hal_busoff_poll must not restart it (codex #265 r2) */
	if (hf) HAL_FDCAN_Stop(hf);
}
