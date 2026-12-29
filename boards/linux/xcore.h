/* xcore.h — the memory the cores of the Linux board share: one page range that board.c maps at XCORE_BASE
 * in every core's process, the half the other core writes read-only. The layout is boards/common/xcore_map.h.
 * It keeps its contents through a reset (chip.c), as a chip's retained RAM does. */
#ifndef BLOBLY_LINUX_XCORE_H
#define BLOBLY_LINUX_XCORE_H

#define XCORE_BASE 0x40000000u
#define XCORE_SIZE 0x00010000u

#include "xcore_map.h"

/* the bench's control cell, in the owner's half (xcore_map.h): a shell's `bulkperf` asks the other core's
 * pool producer for block after block (examples/system_full/nodes/h755_node) */
#define XCORE_BULK_BURST_ADDR (XCORE_BASE + 0x0C00u)

#endif
