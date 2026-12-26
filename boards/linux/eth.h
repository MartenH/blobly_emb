/* boards/linux/eth.h — Ethernet of the PC's board: the same functions as an STM32H7 board's eth.h, for the same
 * NetX driver (net/nx_driver_eth.c). The wire is a TAP interface (eth.c). */
#ifndef BLOBLY_LINUX_ETH_H
#define BLOBLY_LINUX_ETH_H

#include <stdint.h>

#define ETH_BUF_SIZE 1536u /* a frame, 1514 bytes, and room */

/* Attach to the interface, or wait for it: 0 also where there is none yet, which is a cable not plugged in. */
int eth_init(const uint8_t mac[6]);

/* One frame out. -1: not sent, as nothing is attached or the PC's end is down. */
int eth_send(const uint8_t *frame, uint32_t len);

/* One frame that has come, its length, or 0. */
uint32_t eth_recv(uint8_t *buf, uint32_t buf_size);

/* 1 while attached and the PC's end is up. Attaches once the interface is there. */
int eth_link_up(void);

/* An address no other node on the PC's networks has, the same at every start. */
void eth_unique_mac(uint8_t mac[6]);

/* A TAP interface passes every frame, and NetX picks its own. */
void eth_set_mac(const uint8_t mac[6]);
void eth_multicast_all(void);

/* What runs, in an ISR, when a frame has come. */
void eth_set_rx_callback(void (*cb)(void));

#endif
