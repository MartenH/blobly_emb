# Service threads — application work paced by data

> **Status: service threads are built**, on the host and ThreadX, and
> [`examples/service`](../examples/service/) runs one; they have not run on a board yet. **The buffer
> pools are design**: everything here about `[[bulk]]`, `io` and `osal.BulkTx` / `BulkRx` is a
> proposal, tried as a host prototype. Until they exist a service has signals only.

## What it is for

A signal is at most 64 bytes and an FB may never wait. A log block, a measurement window or an image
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
name    = "LogPacker"
thread  = "log_pack"
wait_ms = 50
stack   = 4096
reads   = ["LogStart"]
writes  = ["LogState"]

[[bulk]]
name     = "log"
producer = "log_pack"
consumer = "log_send"
bufsz    = 1024
nbuf     = 4
```

`[[bulk]]` keeps its keys. An end that names a service's thread belongs to that service; any other end
stays platform code, as `examples/h755_threadx` has it today.

`wait_ms` is the longest it waits for data, 1..60000. `stack` is the ThreadX stack in bytes (4096
unless stated); the host ignores it.

Refused at generation:

- a thread that hosts both a service and an FB, or two services: one waiting would stall the other.
  On the host a partition is one thread, so there a service also needs a partition of its own;
- a service thread that is not **below every FB thread** on its core (a higher `priority` number). An
  FB's deadline then never depends on how long a service takes. The comm thread already runs above
  the FBs. The host does not enforce the order: its threads share the PC's cores;
- a service thread that the platform's low threads do not preempt either: the network's (`[doip]`) and
  the display's sit between the FBs and the services, so a long computation does not cost a tester its
  connection;
- a received signal, an io point or a parameter read by a service and by an FB on another thread of a
  ThreadX image: its cell has one reader. Read it in the FB and pass it on in a signal of its own;
- `wait_ms` missing or 0: a service always wakes by itself in the end, so a lost wake costs time and
  never the data;
- a fault's test, a routine or a persistent signal in a service: each is counted or checked against a
  period, and a service has none. An FB does it, on a signal the service writes;
- more than 8 services, one on another core's image, and one on a bare-metal target (one loop, no
  threads);
- with the pools: a pool end that names an FB's thread.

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

With a pool it gets a third argument (design):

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

**Why the platform owns the loop.** The alternative is a `run()` the application never returns from,
with blocking calls in it. It reads naturally for a protocol, but then every service needs its own
way to stop, to be measured and to be tested. With `on_wake` the generated code reads the signals
before the call and publishes them after it, measures load and trace per call, and a host test just
calls the function. `driver/doipnet`'s `pass` is this shape already. The cost: a service that is
halfway through something keeps that in its state, not in its place in the code.

## The buffer interface

`osal.BulkTx` and `osal.BulkRx`, over the existing `boards/common/bulk.h`:

| end | calls |
|---|---|
| producer, `BulkTx` | `loan`, `write(off, src, n)`, `publish(len)`, `dropped` |
| consumer, `BulkRx` | `take`, `len`, `read(off, dst, n)`, `release` |

**Which side may write** is settled by the type: the consumer's end has no call that writes the
payload, and the producer's has none that takes or releases. Three rules make misuse harmless:

- **An end holds one buffer at a time.** A second `loan` returns the one already held, so a buffer
  cannot leak, and a second `publish` or `release` has nothing to act on and returns false.
- **No address leaves `osal`.** Every access goes through the end and is checked against the buffer,
  so a published buffer cannot be touched afterwards.
- **`loan` never waits.** An empty pool returns false and is counted (REQ-BULK-002).

The price is a copy at each end between the application's own memory and the buffer; nothing is copied
in between. An application that must fill a buffer where it lies, from DMA for example, needs a further
call, added when there is a user for it.

The prototype held all three rules, kept 50,000 blocks of 256 B whole and in order between two host
threads, and the compiler refused both a consumer that publishes and a read of the hidden address.
That proves the interface, not the silicon.

**What does not enforce it.** The docs ask for the pool to be in the generated region table with
directional permissions. No such table exists yet, and no target configures its MPU
([memory-protection.md](memory-protection.md)). Until then the boundary is the interface and the
generator, exactly as for signals. When the table comes, a pool is not one RW/RO region: the consumer
writes its own cursors and the free ring. Payload (producer RW, consumer RO) and each side's control
words become separate regions, which means splitting `bulk.h`'s index arrays by owner.

## Waking

- One wake cell per service, with a timed wait: a ThreadX semaphore held at one on target
  (`boards/common/service.c`), a condition variable on the host (`osal.service_wake`). A wake that
  comes while the service is still running is kept, so nothing is missed between its last look and
  the wait. The queue decides whether there is work: a wake left over from an event that an earlier
  run has already taken does not run the service.
- **A queued signal wakes it**, whether an FB, another service or a received frame sent the event. An
  ordinary signal does not: the service reads the latest value on its next run, at most `wait_ms`
  later.
- With the pools, `publish` wakes the consumer and `release` the producer.
- **Between two cores** (with the pools) the wake is what the chip has: the hardware semaphore
  interrupt on the H755. A board without one falls back to `wait_ms`. The wake carries no data, so
  either is correct.

## Its signals and its load

- On the host a service's output rides the triple buffer, never the double: with several events
  waiting it writes again at once, and the double buffer needs the time between two writes to be
  longer than a read. Read in two partitions it rides the seqlock, since the triple buffer has one
  reader.
- On ThreadX a signal between a service and an FB on another thread crosses in one of the image's 8
  byte-sized channels (`boards/common/ioc.h`), one per reading thread. The bus signals use the same 8;
  generation says so when they run out.
- A service's load leaves out the threads that preempted it, so a long run is not charged for the FBs
  above it. Taking longer than a tick is no overrun for a service.
  A run is counted when it ends, and a waiting service wakes every 100 ms to let its load fall. The
  network's and the display's threads report no time of their own, so theirs counts in a service's
  figure when they preempt it.
- With `[trace]` at level `all`, a ThreadX service has its lane like any thread. The host's trace
  runners refuse a node with one.

**Where one cannot be used yet:** a partition whose FBs own `[[fault]]`s or serve routines may have
only one thread on ThreadX, so there is no room for a service beside them.

## Where a pool can sit

| ends | memory | today |
|---|---|---|
| same image, same partition | the image's own memory | generated, no application end |
| same image, two partitions | the same | refused; allowed once both ends are `osal` ends |
| two cores, ThreadX | the board's shared window | generated, platform ends only |
| two cores, host simulation | the process's memory: its partitions are threads of one process | refused; allowed |

If one core of a running pair resets, its pools are not recovered; the system shuts down, as decided
for bulk already.

## Order of work

1. **Service threads**: built. `[[service]]`, `on_wake`, signals and the wake, on the host and ThreadX.
2. **Pools**: the `osal` ends and the four placements above, with an example that passes a block
   from one service to another and reports to an FB.

Three things need the bench before they count as proven: the cross-core wake, the FBs' timing beside a busy service, and stack use.

Not part of this: sockets for applications, and pools that reach another ECU. Both would become
further kinds of end on the same service.
