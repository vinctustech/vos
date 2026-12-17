# VOS — roadmap

VOS (Vinctus Operating System) is a small microkernel operating system for aarch64, written in
[sysl](https://sysl.sh). It runs on QEMU's `virt` machine under HVF on Apple silicon. The kernel
does as little as possible; drivers, filesystems and the display live in user-space servers.

Every place sysl cannot cleanly express what VOS needs is recorded in `FINDINGS.md`.

## Principles

- **Small kernel.** Address spaces, threads, scheduling, IPC and interrupt delivery. Nothing else.
- **Authority moves by handles.** A process can only touch what it holds a handle to.
- **IPC carries decisions, shared memory carries bytes, steady streams use rings.**
- **Everything in sysl.** C appears only in ports of existing C programs.

## Kernel

### Objects

| Object | What it is |
|---|---|
| Process | An address space and a handle table |
| Thread | A register context running in a process |
| Port | A message endpoint |
| Region | A run of physical pages that can be mapped and shared |

### Handles

Each process has a flat table of `(object, rights)` entries. Rights are bits: `send`, `receive`,
`map`, `write`, `device`. Handles travel inside messages. There is no derivation tree: closing a
port revokes it for every holder, whose next `call` fails.

### Memory

The kernel owns a physical page allocator and fixed-size pools for processes, threads and ports,
sized at boot. Every allocating call can return `NoMemory`, and each process has a quota.

### IPC

Synchronous, QNX-style:

- `call(port, message)` blocks until the reply arrives.
- `receive(port)` returns a message and a reply token; `reply(token, message)` answers it.
- A message is 64 bytes plus up to 4 handles. Bulk data goes through shared regions.
- `notify(port, bits)` is the only asynchronous path (interrupts, timers, ring doorbells). It ORs
  bits into the port and never blocks the sender.

### System calls

| Group | Calls |
|---|---|
| Processes and threads | `process_create`, `thread_create`, `thread_start`, `thread_exit`, `yield` |
| Memory | `region_alloc`, `map`, `unmap` |
| IPC | `port_create`, `call`, `receive`, `reply`, `notify`, `wait` (with timeout) |
| Handles and devices | `handle_close`, `handle_dup`, `irq_bind`, `irq_ack` |

### Devices

At boot the kernel gives `init` one device handle per device-tree node. A device handle maps that
device's MMIO range and binds its interrupt to a port. A driver is an ordinary process looping on
`receive`.

## User space

| Server | Role |
|---|---|
| `init` | ELF loading, handing out device handles, the name service |
| `console` | UART driver |
| `fs` | KFS and FAT, with the virtio-blk driver in the same process at first |
| `input` | virtio keyboard and tablet |
| `display` | `ramfb` or virtio-gpu driver, and the compositor |

### File I/O

The slow path in a pure microkernel is a hop and a copy per server per operation. VOS avoids it:

- **Data lands in place.** `fs` owns the page cache as regions; the block driver DMAs straight into
  them.
- **Clients map the cache.** `open` returns a handle to the file's cache region, mapped read-only.
  A cached `read` is a `memcpy` in the client library, with no IPC. A miss is one `call` for a range
  of pages. `mmap` falls out of the same mechanism.
- **Writes go through a shared buffer**, committed with one `call` per range.
- **Streams use rings.** A client and `fs` may share a submission/completion ring, batched and
  signalled with `notify`.
- **Few hops.** The block driver lives inside `fs` until isolating it is worth a hop.

Metadata (`open`, `stat`, directory listing) is a synchronous `call`.

### Display

- A client gets a shared surface region, draws into it, and sends `present(damage)`.
- The compositor blends surfaces into the framebuffer and routes input to the focused window.
- Input events reach a client through a shared ring and a `notify`.
- QEMU devices: `ramfb` first, then `virtio-gpu-device` (2D); `virtio-keyboard-device` and
  `virtio-tablet-device` for input; `-display cocoa` on the Mac.

## Milestones

| # | Milestone | Done when |
|---|---|---|
| 0 | Boot, UART, power off | `vos: hello`, QEMU exits |
| 1 | Exception vectors, GICv3, timer | Timer ticks reach the kernel |
| 2 | Kernel objects and a first user task | A user task runs and exits |
| 3 | IPC | A user-space UART server prints for a client |
| 4 | `init` | ELF loader, device handles, name service |
| 5 | Storage | `fs` reads and writes KFS over virtio-blk, with mapped-cache reads |
| 6 | Display | `ramfb` shows a test pattern from user space |
| 7 | Input | Keyboard and pointer events reach a client |
| 8 | Compositor | Two client windows, focus and dragging |
| 9 | SMP | Four cores under one kernel lock, then finer locking |

## Testing

A boot-test script builds the kernel and user programs, boots QEMU with a watchdog, and checks the
serial transcript. The gate is three runs: HVF, `-O0`, and TCG.

## Reuse

Boot, exception vectors, GICv3, timer, PL011, device-tree parsing and the virtio transport come from
[keel](https://github.com/sysl-lang/keel), adapted. `kfs` and `fat` are used as packages.
