# How do I add a shell command?

The CAN shell ([../com-modules.md](../com-modules.md)) runs on the bus-owning comm
thread: one raw frame in = one command line, one ISO-TP text block out. Built-ins
(`help`, `ps`, `watch`, `bmc`, `uptime`, `stat`, ...) come with the platform — `ps`, `watch` and `bmc` are
`boards/common/shell_glue.c`, which `gen/loom_build.mk` lists whenever `[shell]` is on;
example-specific commands are one config entry + one C function.

## 1. Name it in `[shell]`

```toml
[shell]
commands = ["bulkperf"]        # each name X -> C `shell_X(out, cap)` in the glue
bus = "can0"
in  = 0x7F0                    # command line (raw frame, <= 8 chars)
out = 0x7F1                    # response (ISO-TP block)
fc  = 0x7F2                    # host flow control
```

## 2. Implement it in the example's `target_ext.c`

`target_ext.c` is the example's own C beside the shared glue (system_full's
[`h755_node`](../../examples/system_full/nodes/h755_node/target_ext.c) has one). A node without one creates it and lists it in its
Makefile's `BSP` next to `$(LOOM_GLUE_SRCS)`; it defines only its own symbols — never one the
shared glue files define (`tools/loom2v/threadx_makefiles_test.v` refuses that).

```c
/* return the number of bytes written into out (cap is the response buffer size) */
int shell_bulkperf(unsigned char *out, int cap) {
    char *p = (char *)out, *end = (char *)out + cap;
    /* ... let the CM4 burst for 0.2 s and count the blocks ... */
    p = ps_u32(p, end, blocks);
    p = ps_str(p, end, " blk in ");
    p = ps_u32(p, end, us);
    p = ps_str(p, end, " us\n");
    return (int)(p - (char *)out);
}
```

Rules: bounded work (it runs on the comm thread between bus ticks, which the
[watchdog](../watchdog.md) lets be silent for 1 s), no allocation, no
blocking. `make gen` emits the adapter + `g_sh.register(...)`; the command shows up in
`help` automatically.

## 3. Talk to it

From the blobly_net GUI: the Shell panel (`Shl`). From a Linux host with can-utils:

```sh
isotprecv -s 7F2 -d 7F1 -b 0 can0 &          # listen for the ISO-TP response
cansend can0 7F0#$(echo -n "bulkperf" | xxd -p) # send the command line
```

Commands that take arguments receive the raw line: the generated adapter passes
`(args, args_len, now, rsp)` to V-side commands; C-side `shell_X(out, cap)` commands
are argument-less by contract (add parsing when a command earns it).
