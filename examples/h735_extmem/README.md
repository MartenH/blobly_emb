# h735_extmem — the STM32H735G-DK's external memories

A bare-metal C image that tests both memories beside the chip, and the script that reads its result.

| memory | part | bus | mapped at | driver |
|---|---|---|---|---|
| 16 MB HyperRAM | S70KL1281 | OCTOSPI2, 8-line DTR, 91.7 MHz | 0x70000000 | `boards/h735dk/hyperram.c` |
| 64 MB NOR flash | MX25LM51245G | OCTOSPI1, 8-line DTR, 68.75 MHz | 0x90000000 | `boards/h735dk/norflash.c` |

Both pass on the bench. Measured by this image, D-cache off: HyperRAM 174 MB/s written, 150 MB/s
read; NOR flash 137 MB/s read, about 0.24 s to erase a 64 KB block and 43 ms to program it.

```sh
BLOB_H735_SERIAL=<serial> ./bench_test.sh --flash
```

It overwrites the start of the internal flash, and the **last 64 KB block** of the NOR flash. The
rest of the NOR flash is not touched. On the system_full bench that board is h735_node's: reflash it
afterwards, bootloader included (`make flash` in `examples/system_full/nodes/h735_node`).

## Using them in a node

Link the driver's `.c` file, call its init, and use the mapped address.

- **HyperRAM:** `hyperram_init()` writes a test pattern over the first and last 64 KB. In a node with
  `[display]` the display thread makes that call, and the framebuffers are the first 512 KB.
- **NOR flash:** read it through the mapped window. `norflash_erase` and `norflash_program`
  (`norflash.h`) write it, from one thread. Call `norflash_init()` in `tx_application_define`, or
  after `board_timebase_init()` in a bare-metal image. Earlier, the cycle counter it waits on is off
  after a power-on ([docs/lifecycle.md](../../docs/lifecycle.md#start-on-one-core), step 5), and it
  never returns; later, threads change the same registers. loom2v generates `tx_application_define`
  and has no setting for this call, so a generated ThreadX node cannot use the NOR flash yet.
- **Neither holds anything the linker places.** `threadx.ld` and `bare.ld` have no region for them.

## If the NOR flash fails

The checks run in order, so the first failure says where to look:

- **The id is not 0xC2853A:** the pins, or the one-line start at 25 MHz.
- **The id is right, 8-line DTR does not answer:** the mode switch, `NOR_DUMMY_REG` (5, as ST's
  component has it), or the clock: above 68.75 MHz the part ignored write enable (`NOR_PRESCALER`).
- **The erase or program check fails:** `NOR_DUMMY_READ` (20, the part's power-on setting), or the
  clock. Raise `NOR_PRESCALER` to tell them apart.
