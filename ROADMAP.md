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

- **An object reference carries its slot's generation.** Each kind of object lives in a pool, and a
  slot's generation goes up when its object is destroyed, so a handle outliving its object names
  nothing rather than whatever took the slot next. That is how closing a port's `receive` handle
  revokes everyone else's at once.
- **A table holds 32 handles**, and a handle is an index into it. A full table answers `NoMemory`.

### Memory

The kernel owns a physical page allocator and fixed-size pools for processes, threads, ports and
regions, sized at boot. Every allocating call can return `NoMemory`, and each process has a quota.

- **The kernel is mapped high.** It is linked at `0xFFFF_0000_0000_0000` plus its physical load
  address and runs in TTBR1, which maps all of physical memory at that offset: QEMU `virt`'s first
  GiB, its devices, as Device-nGnRE and never executable, and RAM as Normal write-back memory. The
  2 MiB holding the image is mapped page by page, so text is read-only and executable, read-only
  data is read-only, everything else is never executable, and the page below the boot stack is a
  guard.
  TTBR0 is left wholly to processes. Boot code builds the tables with the MMU off from a small pool
  in `.bss`, switches on with RAM identity-mapped for the few instructions that need it, and drops
  that map first thing in `kmain`.
- **RAM comes from the device tree**, read for its `/memory` node, up to the 256 MiB the boot maps
  cover. The page allocator is a bitmap of 4 KiB frames, kept in the first free frames, which can
  answer a contiguous run.
- **The kernel has no heap.** Its package declares `heap = false`, so a sysl allocation, which
  cannot fail with `NoMemory`, does not compile there. Kernel objects live in fixed-size pools whose
  slots are taken from frames once at boot: a process per 4 MiB of RAM, at most 255, and four
  threads, ports and regions per process.
- **A quota is a count of frames.** Every frame a process's address space holds, translation tables
  included, is charged against it as it is mapped and refunded as it is freed; a mapping past the
  quota answers `NoMemory`.

**A user address space** is the low half, TTBR0, one per process:

| Range | What is there |
|---|---|
| 0 to 4 MiB | Nothing, so a null pointer and anything near it faults |
| 4 MiB to 1 GiB | The program's segments, where its image says; it is linked at 4 MiB |
| below 4 GiB | The stack, 32 KiB, with an unmapped guard page beneath it |

Each page is a frame of its own, mapped with its segment's permissions and never executable at EL1;
a segment asking to be both writable and executable is refused. Translations are tagged with an
8-bit ASID, the process's pool index plus one, so switching processes changes TTBR0 and flushes
nothing; the kernel runs with an empty TTBR0 table and ASID 0. The kernel reads and writes a
process's memory only through its linear map of the frame the process's own tables name, after
checking the whole range is mapped, so a bad pointer in a system call is an error answer, never a
kernel fault.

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

- **A call is `svc #0`** with its number in x8 and its arguments in x0 to x5. The answer comes back
  in x0, a negative value being an error; every other register is preserved. Number 0 is no call.
- **The numbers and errors are in `abi/`**, a package the kernel and `lib/rt` both depend on, so the
  two sides cannot disagree. A number is given when its call is implemented: so far `thread_exit`.
- **`debug_write(address, length)` is temporary.** It writes a process's bytes straight to the UART
  so the first programs can be seen before there is a console server. It is numbered apart,
  `0xff00`, and it is removed in milestone 3, when a program prints by sending to `console`.
- **A thread ends with `thread_exit(status)`**, and its process with its last thread. The kernel
  reclaims the thread, the process, its handles and every frame of its address space.

### Devices

At boot the kernel gives `init` one device handle per device-tree node. A device handle maps that
device's MMIO range and binds its interrupt to a port. A driver is an ordinary process looping on
`receive`.

### Interrupts and the clock

- **The GIC is GICv3**, the only one HVF offers. Its CPU interface is the ICC_* system registers;
  every interrupt VOS enables is group 1, at one priority.
- **The clock is the EL1 virtual timer** (PPI 27), which both HVF and TCG give the guest, at 100 Hz.
- **State an interrupt handler shares with the code it interrupts is an `Atomic`.** The MMU is on
  before the first interrupt, so that state is in Normal memory, where `Atomic`'s exclusive
  accesses work (in Device memory, all memory before the MMU, they fault). One core would manage
  with `volatile`; the `Atomic` stays right when a second core reads it.
- **A fault at EL0 kills the thread that took it.** The kernel prints one line naming the task, the
  exception class and the address, reclaims the task, and carries on.
- **A synchronous exception the kernel did not plan for at EL1 is reported and stops the machine.**
  The only one it resumes after is its own `brk` of a known immediate; every other `brk` is the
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

### Programs

- **A program is a sysl package in `apps/`**, built freestanding for EL0 with `general_regs_only`
  (the kernel saves no FP/SIMD state yet, and leaves the unit trapping at EL0). It depends on
  `lib/rt` and links with `lib/rt/user.ld`, at 4 MiB, each segment on pages of its own.
- **`lib/rt` is its runtime**: `_start`, which calls the program's `main` and ends the thread with
  its answer; the system-call wrappers; `putchar`, line-buffered over `debug_write` until there is a
  console server; and `exit`, which `panic` ends in.
- **Until `init` exists, the kernel carries its programs.** The boot test builds each into
  `build/apps/`, and the kernel takes the ELF files into its read-only data with `embed`. A small
  loader in the kernel maps each `PT_LOAD` segment and the stack into a new address space; it reads
  nothing else of the file. From milestone 4 `init` loads every other program, and the kernel
  carries `init` alone.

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
| 2 | Kernel objects and a first user task | A user task runs and exits ✅ |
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
`com.vinctus.vos.kernel.pl011`, and the runtime in `lib/rt/` is module `com.vinctus.vos.rt`. A
program in `apps/` is a package of its own, `apps/hello/`, whose `main.sysl` declares no module.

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
build/           built programs the kernel embeds; generated, and ignored by git
```

What changes with the kernel or the server protocols lives here. What is useful outside VOS lives
in its own repository and is depended on by tag: `kfs`, `fat`, `yalibc`, `vsh`.

## Testing

A boot-test script builds the user programs into `build/apps/` and then the kernel that embeds
them, boots QEMU with a watchdog, and checks the serial transcript: lines that must appear in order,
and lines that must appear nowhere. The gate is three runs: HVF, `-O0`, and TCG.

## Reuse

Boot, exception vectors, GICv3, timer, PL011, the MMU and page tables, the page allocator,
device-tree parsing, entering and leaving user mode, the ELF loader and the virtio transport come
from [keel](https://github.com/sysl-lang/keel), adapted. `kfs` and `fat` are used as packages,
yalibc as the C library, and vsh as the shell.
