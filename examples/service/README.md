# service: code that runs when data arrives

An FB runs every `period_ms` and sees the latest value of each signal. This ECU has the three things
that run on data instead, on one CAN bus. Each has a frame that starts it, a frame that reports it, a
Lua script for `vcan0` and an end-to-end test that needs no CAN.

| | send | what runs | report |
|---|---|---|---|
| queued signals | `CommandFrame` 0x101: a number of steps | `Dispatcher`, an FB, once per frame; `Worker`, an FB on the other core, once per step, in order | `StepProgress` 0x111 |
| a service | `JobFrame` 0x100: a number of KiB | `Digester`, on a thread of its own, for as long as the digest takes | `JobProgress` 0x110 |
| a buffer pool | `OrderFrame` 0x102: a number of 1 KB blocks | `Packer`, a service that fills buffers, and `Checker`, a service on the other core that reads them | `BlockProgress` 0x112 |

`Reporter` is an ordinary FB with a 10 ms period. `JobProgress` carries a count of its runs (`Beat`),
so a tester sees that a long job or a thousand blocks never hold it up.

## Which one do I need?

- **Every event counts, and the work is short:** a queued signal (`queue = N`) and a handler with
  `on = "<Signal>"`. [docs/communication.md](../../docs/communication.md), "Queued signals".
- **The work takes longer than a period:** a `[[service]]`.
  [docs/service-threads.md](../../docs/service-threads.md).
- **The data is larger than a signal's 64 bytes:** a `[[bulk]]` pool between two services, in the same
  document.

## Run it

```sh
make run                                  # on vcan0 (make vcan at the root brings it up)
cansend vcan0 101#0500                    # five steps:  StepsDone goes up by 5
cansend vcan0 100#0004                    # a digest over 1024 KiB: JobsDone, once it is ready
cansend vcan0 102#E803                    # 1000 blocks: BlocksGood goes up by 1000
make test BLOBLY_NET=/path/to/blobly_net  # test/service.lua, events.lua and blocks.lua
```

`jobs_e2e_test.v`, `events_e2e_test.v` and `blocks_e2e_test.v` run the same generated node with the
test at the far end of the bus, in CI. `blocks_e2e_test.v` passes 20,003 blocks.
