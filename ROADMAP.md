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
| Region | A run of physical pages that can be mapped, shared, or copied on write |

### Handles

Each process has a flat table of `(object, rights)` entries. Rights are bits: `send`, `receive`,
`map`, `write`, `device`. Handles travel inside messages. There is no derivation tree: closing a
port revokes it for every holder, whose next `call` fails.

### Memory

The kernel owns a physical page allocator and fixed-size pools for processes, threads and ports,
sized at boot. Every allocating call can return `NoMemory`, and each process has a quota.

**Copy-on-write.** `process_clone` creates a process whose address space maps the caller's pages
read-only in both. A write fault copies the page for the writer and remaps it writable. This is
what `fork` is built on; the new process starts with no handles except those the caller names.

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
| Processes and threads | `process_create`, `process_clone`, `thread_create`, `thread_start`, `thread_exit`, `yield` |
| Memory | `region_alloc`, `map`, `unmap` |
| IPC | `port_create`, `call`, `receive`, `reply`, `notify`, `wait` (with timeout) |
| Handles and devices | `handle_close`, `handle_dup`, `irq_bind`, `irq_ack` |

### Devices

At boot the kernel gives `init` one device handle per device-tree node. A device handle maps that
device's MMIO range and binds its interrupt to a port. A driver is an ordinary process looping on
`receive`.

### Interrupts and the clock

- **The GIC is GICv3**, the only one HVF offers. Its CPU interface is the ICC_* system registers;
  every interrupt VOS enables is group 1, at one priority.
- **The clock is the EL1 virtual timer** (PPI 27), which both HVF and TCG give the guest, at 100 Hz.
- **Until the MMU is on, all memory is Device memory**, where `Atomic`'s exclusive accesses fault.
  State an interrupt handler shares with the code it interrupts is a `volatile` module variable,
  which is enough on one core.
- **A synchronous exception the kernel did not plan for is reported and stops the machine.** The
  only one it resumes after is its own `brk` of a known immediate; every other `brk` is the
  compiler's trap after a failed check.

## User space

| Server | Role |
|---|---|
| `init` | ELF loading, the spawn service, handing out device handles, the name service |
| `console` | UART driver, transmit and receive |
| `fs` | KFS and FAT, with the virtio-blk driver in the same process at first |
| `input` | virtio keyboard and tablet |
| `display` | `ramfb` or virtio-gpu driver, and the compositor |
| `posix` | Process IDs, process groups, signal routing and terminals for POSIX programs |

`init`'s spawn service starts an ELF program and passes it the handles it should hold: its console,
its root and working directories, and any pipe ends.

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

### POSIX

VOS's native interface is handles and IPC, and VOS's own programs use it. POSIX is a personality in
user space, as on QNX, so existing C programs can be ported. The kernel knows nothing about it.

- **The C library is [yalibc](https://github.com/edadma/yalibc)**, depended on by tag. It is
  written in C: a portable core (strings, `stdio`, `stdlib`, `math`, `time`, `setjmp`, regular
  expressions) over a small set of system stubs, which each target supplies in a port.
- **VOS's port** (`posix/lib`) supplies those stubs over VOS's servers: `open` and `read` go to
  `fs`, `kill` and `getpid` to the `posix` server, `write` to the console or a pipe ring. Paths
  resolve against the root-directory handle the process was given; `read` of a cached file uses
  the mapped cache. It also replaces yalibc's single-process `fork`, `posix_spawn`, signals and
  threads with real ones. The port lives in VOS because it depends on VOS's protocols.
- **Missing POSIX functions are added to yalibc**, not to VOS, so every target gets them.
- **The `posix` server** holds the state POSIX shares between processes: process IDs, parent and
  child, process groups and sessions, signal routing, and terminals.
- **`fork` uses copy-on-write.** The C library calls `process_clone`, and the `posix` server
  records the new process ID and duplicates the parent's descriptors. dash forks for every pipeline
  stage, subshell and `$(...)`, so `fork` comes before the shell. `posix_spawn` is also provided,
  for programs that need no copy.
- **Signals** are delivered by the `posix` server as a message to a signal thread in the process,
  which the C library runs. A blocked call is interrupted by its server answering `EINTR`.
- **Pipes** are shared-memory rings.
- **`/bin/sh` is a port of dash**, not a shell written for VOS. It is small, standalone, and close
  to the POSIX shell specification.
- **The interactive shell is [vsh](https://github.com/vinctustech/vsh)**, written in sysl. It only
  spawns, never forks, so it can run before `fork` exists: built freestanding, its process, file
  and terminal requests go through hooks that `lib/rt` answers over VOS's servers.

## Milestones

| # | Milestone | Done when |
|---|---|---|
| 0 | Boot, UART, power off | `vos: hello`, QEMU exits ✅ |
| 1 | Exception vectors, GICv3, timer | Timer ticks reach the kernel ✅ |
| 2 | Kernel objects and a first user task | A user task runs and exits |
| 3 | IPC | A user-space console server prints for a client and delivers typed input |
| 4 | `init` | ELF loader, spawn service, device handles, name service |
| 5 | Storage | `fs` reads and writes KFS over virtio-blk, with mapped-cache reads |
| 6 | vsh, native | vsh, built freestanding with `lib/rt` answering the `sysl.process.sys`, `sysl.fs.sys`, `sysl.tty.sys` and related hooks, runs at the console and starts programs through the spawn service, without job control |
| 7 | Display | `ramfb` shows a test pattern from user space |
| 8 | Input | Keyboard and pointer events reach a client |
| 9 | Compositor | Two client windows, focus and dragging |
| 10 | SMP | Four cores under one kernel lock, then finer locking |
| 11 | POSIX layer | A ported C program reads and writes files through yalibc and VOS's platform layer |
| 12 | Copy-on-write `fork` | A forked child writes to its memory and the parent's copy is unchanged |
| 13 | `/bin/sh` | dash runs a script with pipes, redirection and `$(...)` |
| 14 | Signals and terminals | Ctrl-C interrupts a running program; job control in dash and in vsh |

## Layout

The repository is a sysl workspace; each directory below is a package, created when a milestone
needs it. Module names carry the reverse-DNS prefix `com.vinctus.vos` and then the
package, so the kernel's PL011 driver is `kernel/com/vinctus/vos/kernel/pl011/`, module
`com.vinctus.vos.kernel.pl011`.

```
kernel/          the microkernel
abi/             system-call numbers, message layouts and server protocols, shared by both sides
lib/rt/          user-space runtime: entry, system-call wrappers, IPC helpers, rings
servers/         init, console, fs, input, display
posix/server/    the posix server
posix/lib/       VOS's port of yalibc
apps/            native VOS programs
ports/dash/      upstream source pinned by SHA-256, plus VOS's patches
tools/           host programs, such as the disk image builder
scripts/         boot-test.sh
```

What changes with the kernel or the server protocols lives here. What is useful outside VOS lives
in its own repository and is depended on by tag: `kfs`, `fat`, `yalibc`, `vsh`.

## Testing

A boot-test script builds the kernel and user programs, boots QEMU with a watchdog, and checks the
serial transcript. The gate is three runs: HVF, `-O0`, and TCG.

## Reuse

Boot, exception vectors, GICv3, timer, PL011, device-tree parsing and the virtio transport come from
[keel](https://github.com/sysl-lang/keel), adapted. `kfs` and `fat` are used as packages, yalibc as the C library, and vsh as the shell.
