# Service threads — application work paced by data

> **Status: built**, service threads and their buffer pools, on the host and ThreadX.
> [`examples/service`](../examples/service/) runs a service on a queue, and passes blocks from one
> service to another through a pool. In the reference system,
> [`h755_node`](../examples/system_full/nodes/h755_node/)'s ModelDetail checks the blocks its other core
> fills: on the board (bench 2026-12-27), and on the PC in CI ([threadx-linux-port.md](threadx-linux-port.md)).

## What it is for

A signal is at most 64 bytes (1,400 in a SOME/IP event) and an FB may never wait. A log block, a measurement window or an image
part is bigger, and the work on it takes as long as it takes. That work belongs in a **service**:
application code that runs when data arrives, or after a timeout, on a thread of its own.

| | FB | service |
|---|---|---|
| runs | every `period_ms` | when data arrives, at the latest after `wait_ms` |
| data | signals, up to 64 B | signals, and buffers from `[[bulk]]` pools |
| timing | must finish inside its period | any length: every FB preempts it |

An FB still never sees a buffer. It starts a service and hears from it through ordinary signals.

## Declaring one

```toml
[[partition.thread]]
name     = "log_pack"
priority = 20

[[service]]
name        = "LogPacker"
thread      = "log_pack"
wait_ms     = 50
deadline_ms = 1000
stack       = 4096
reads       = ["LogStart"]
writes      = ["LogState"]

[[bulk]]
name     = "log"
producer = "log_pack"
consumer = "log_send"
bufsz    = 1024
nbuf     = 4
```

A `[[bulk]]` end that names a service's thread belongs to that service. One that names a partition is
platform code's, as the CM4 end of [h755_node](../examples/system_full/nodes/h755_node/ecu.toml)'s `model`
pool is.

`wait_ms` is the longest it waits for data, 1..60000. `deadline_ms` is the longest one run of `on_wake` may
take, 200..60000: past it the [watchdog](watchdog.md) resets the ECU. Waiting is not counted. 0 says it is not
judged, and a node whose watchdog is off, or that has none, need not state it. `stack` is the stack `on_wake` runs on, on a ThreadX
board, in bytes (4096 unless stated), to which generation adds what unusually large ports take. It lies in
the service's own memory, beside a stack of the platform's; in a partition that says `trusted = true` it is
the thread's one stack. The PC ignores it.

Refused at generation:

- a thread that hosts both a service and an FB, or two services: one waiting would stall the other.
  On the host a partition is one thread, so there a service also needs a partition of its own;
- a service thread that is not **below every FB thread** on its core (a higher `priority` number). An
  FB's deadline then never depends on how long a service takes. The comm thread already runs above
  the FBs. The host does not enforce the order: its threads share the PC's cores;
- a service thread that the platform's low threads do not preempt either: the network's (`[doip]`) and
  the display's sit between the FBs and the services, so a long computation does not cost a tester its
  connection;
- a parameter, or a received signal of more than 4 bytes, read by a service and by an FB on another
  thread of a ThreadX image: its cell has one reader (a received signal of a word is a plain load, for
  any number). Read it in the FB and pass it on in a signal of its own;
- `deadline_ms` missing where the watchdog is on: how long its work takes is nobody else's to know;
- `wait_ms` missing or 0: a service always wakes by itself in the end, so a lost wake costs time and
  never the data;
- a fault's test, a routine or a persistent signal in a service: each is counted or checked against a
  period, and a service has none. An FB does it, on a signal the service writes;
- more than 8 services, one on another core's image, and one on a bare-metal target (one loop, no
  threads);
- a pool end that names an FB's thread, or the partition of a service alone (name its thread); one
  service at both ends of a pool; and two pools of one service whose names differ only in spelling.

## Writing one

The platform owns the loop and the waiting. The application writes one function, as for an FB. From
`examples/service`, where `Job` is a queued signal:

```v
pub fn (mut s Digester) on_wake(inp ports.DigesterIn, mut out ports.DigesterOut) {
	if inp.job_new {
		s.run(inp.job.kib) // as long as it takes
		s.jobs++
	}
	out.digest_state.jobs = s.jobs
	out.digest_state.digest = s.digest
}
```

- **`<signal>_new`** says whether this run has an event of that queued signal; false means another
  queue woke it, or `wait_ms` passed. `<signal>_lost` is the count dropped just before it, as in a
  handler that runs on the queue. Each run takes at most one event of each queue, and it runs again
  at once while any queue holds one.
- **Every output is published on every run**, so set all of `out` each time, from the struct's state.
- `on_wake` never waits and never loops for data: it returns, and the platform calls it again.

With a pool it gets a third argument, a field per pool it holds an end of. For a service that reads a
signal `LogStart`, packs a block and holds the producer's end of pool `log`:

```v
pub fn (mut s LogPacker) on_wake(inp ports.LogPackerIn, mut out ports.LogPackerOut, mut io ports.LogPackerPools) {
	if !inp.log_start.on {
		return
	}
	if !io.log.loan() {
		return // every buffer is in use: counted, and tried again on the next wake
	}
	io.log.write(0, &s.block[0], 1024)
	io.log.publish(1024)
}
```

The consumer drains what is there: `for io.log.take() { io.log.read(...) io.log.release() }`.
[`examples/service/app`](../examples/service/app/) has both (`packer.v`, `checker.v`).

**Why the platform owns the loop.** The alternative is a `run()` the application never returns from,
with blocking calls in it. It reads naturally for a protocol, but then every service needs its own
way to stop, to be measured and to be tested. With `on_wake` the generated code reads the signals
before the call and publishes them after it, measures load and trace per call, and a host test just
calls the function. `driver/doipnet`'s `pass` is this shape already. The cost: a service that is
halfway through something keeps that in its state, not in its place in the code.

## The buffer interface

`bulk.Tx` and `bulk.Rx` (`comm/bulk/handles.v`), over `boards/common/bulk.h`:

| end | calls |
|---|---|
| producer, `bulk.Tx` | `loan`, `size`, `write(off, src, n)`, `publish(len)`, `refused`, `rejected` |
| consumer, `bulk.Rx` | `take`, `len`, `read(off, dst, n)`, `release`, `rejected` |

**Which side may write** is settled by the type: the consumer's end has no call that writes the
payload, and the producer's has none that takes or releases. Three rules make misuse harmless:

- **An end holds one buffer at a time.** A second `loan` returns the one already held, so a buffer
  cannot leak, and a second `publish` or `release` has nothing to act on and returns false.
- **No address leaves an end.** Every access goes through the end and is checked against the buffer,
  so a published buffer cannot be touched afterwards.
- **`loan` never waits.** An empty pool returns false and is counted (REQ-BULK-002).

**What a service holds is a number**, no buffer and no address. The end it stands for, which knows the pool
and the buffer it holds, is the platform's (`comm/bulk/ends.v`), and each call above is one call to the
platform. On a board where the service [runs without privileges](memory-protection.md#the-call) that is a
system call, and the only way to a buffer:

- The platform answers for the thread the end was opened on and no other. A service that uses another
  service's number, or a number it has written over, is recorded as a crash and the ECU restarts.
- The bytes are copied to and from the service's memory **with the service's rights**. An address it may
  not use is its fault, at that address, though the platform makes the access. So the platform cannot be
  used to write where the service may not.

On the PC the same call is a plain one, and a wrong number stops the program.

The price is a copy at each end between the application's own memory and the buffer; nothing is copied
in between. An application that must fill a buffer where it lies, from DMA for example, needs a further
call, added when there is a user for it.

`comm/bulk/ends_test.v` and `handles_test.v` hold the ends to all three, and
`examples/service/blocks_e2e_test.v` passes 20,003 blocks of 1 KB whole and in order between two host
threads. `scripts/app_threads_check.sh` runs two services without privileges on the simulated board and has
each of them misuse its end ([simulated-board.md](simulated-board.md#application-code-that-misbehaves)).
On the board `h755_node`'s service runs without privileges too, on the blocks the H755's CM4 fills (2026-12-27).

## Waking

- One wake cell per service, with a timed wait: a ThreadX semaphore held at one on target
  (`boards/common/service.c`), a condition variable on the host (`osal.service_wake`). A wake that
  comes while the service is still running is kept, so nothing is missed between its last look and
  the wait. The queue decides whether there is work: a wake left over from an event that an earlier
  run has already taken does not run the service.
- **A queued signal wakes it**, whether an FB, another service or a received frame sent the event. An
  ordinary signal does not: the service reads the latest value on its next run, at most `wait_ms`
  later.
- **`publish` wakes the consumer's service, and `release` the producer's.** A producer that was refused
  a buffer runs again once one is free; a consumer runs again while buffers wait and its last run took
  or gave back one, or another came during it. A consumer that leaves a buffer waiting on purpose is not run again
  for that same buffer until `wait_ms` passes. Platform code at the other end wakes the service through
  the generated `bulk_<pool>_publish` / `_release`.
- **Between two cores the other core rings.** On ThreadX the satellite interrupts the owner when it has
  moved a buffer of a pool they share, and that wakes the service at the owner's end
  ([xcore.md](xcore.md) "The doorbell"). The waiting service still looks at its pool at least every
  100 ms, which is all there is on a board without such an interrupt: there it sees a block within
  100 ms, or within `wait_ms` if that is less, and the pool must hold what comes in the meantime.

## Its signals and its load

- On the PC a service's signals use the boards' cells (`boards/common/iocb.c`), as an FB's do: with
  several events waiting it writes again at once, and a write never waits for a reader.
- On ThreadX a signal between a service and an FB on another thread crosses as one between two FBs
  does: one cell for a signal of up to 4 bytes, one per reading thread for a wider one, in a pool
  sized to the node (`tools/loom2v/gen_xthread.v`). A persisted or retained value is in the cell
  before any thread runs, so a service may read one whatever its priority.
- A service's load leaves out the threads that preempted it, so a long run is not charged for the FBs
  above it. Taking longer than a tick is no overrun for a service.
  A run is counted when it ends, and a waiting service wakes every 100 ms to let its load fall. The
  network's and the display's threads report no time of their own, so theirs counts in a service's
  figure when they preempt it.
- With `[trace]` at level `all`, a ThreadX service has its lane like any thread. The host's trace
  runners refuse a node with one.

**Beside FBs that own faults or serve routines:** such a partition may have only one thread of FBs on
ThreadX. A service's thread does not count as one, so a service fits beside them.

## Where a pool can sit

| ends | memory | who may hold an end |
|---|---|---|
| same image, same partition | the platform's arena in that image | a service or platform code, at either end |
| same image, two partitions | the same | a service at both ends |
| same image, a service and the network | the same | a service, and the Ethernet thread as `eth0`: each block is one SOME/IP event ([someip.md](someip.md) "Blocks from a pool") |
| two cores, ThreadX | the board's shared window, each end's part in the half its core writes | the owner's image: a service or platform code; the satellite's: platform code |
| two cores, host simulation | the platform's arena: the partitions are threads of one process | a service at both ends |

The platform's arena is `comm/bulk`'s, and the generated code of both partitions holds only a pool's
place in it, as with a queue. On ThreadX it is `g_bulk`, sized to the image's pools
(`-d bulk_lines=N` in `gen/loom_build.mk`), so the linker says when the RAM does not hold them. On the
host it is part of the shared IOC region, 16 MB, and a node that needs more is refused by the
generator; so is a bare-metal one past 8 KB.

The shared window keeps its bytes across a reset, so the owner marks its pools unusable before it
releases the other core; a pool is used once its producer has set it up in this boot.

**A pool is checked as it is read.** The other core can write anything into the shared window, so what
comes out of it is checked before it is used: a buffer number that is not one of the pool's, or a
length above a buffer's size, is passed over and counted (`rejected`, at either end), and each side
works with the pool's size from its own build, never the one in the window. A core that has gone wrong
can give the other wrong content, but cannot make it read or write outside the pool
(`boards/common/bulk.h`, REQ-BULK-004). A wrong number that is still one of the pool's is not found:
content that matters needs a check of its own.

If one core of a running pair resets, its pools are not recovered; the system shuts down, as decided
for bulk already.

## What is left

Three things need the bench before they count as proven: the cross-core wake, the FBs' timing beside a
service, and stack use. `h755_node`'s bench script checks all three, and that a pool in the shared window
works again after a reset (`BLOB_H755_SERIAL=<serial> ./bench_test.sh --flash` in
`examples/system_full/nodes/h755_node`). No board image has a pool between two services of one core yet.

Not part of this: sockets for applications, and a pool between a service on the second core and the
network (no board here has both). Both would become
further kinds of end on the same service.
