# VOS — findings against sysl

Places where sysl could not cleanly express what VOS needs. Each finding records what was written,
the shortest input that shows it, the exact diagnostic, what the reference says, and the workaround.
The file lists only open issues: a finding that a later sysl fixes is removed.

Inputs for the freestanding target are checked with `sysl emit-llvm --target aarch64-freestanding`
in a package whose manifest mirrors `kernel/sysl.hocon` (`codegen { general_regs_only = true,
strict_align = true }`, `capabilities { heap = false }`). References are to sysl's reference and
library pages (`docs/content/reference/`, `docs/content/library/`) for the release checked.

## Milestone 0: booting

## 1. Every `asm` block names every other processor, even in a package that builds for one target (minor)

Checked on sysl 0.21.2.

VOS runs on aarch64 alone, and each of its `asm` blocks (twelve, in `kernel/main.sysl`, `trap`,
`task/user.sysl`, `mm/table.sysl`, `psci` and `lib/rt`) ends with the same line:

    [x86_64, thumb, riscv64, riscv32, craft, wasm32] unavailable "VOS runs on aarch64 only"

Declaring the package aarch64-only does not lift it. With `only_targets = ["aarch64-freestanding"]`
in the manifest's `package` block:

    module com.probe

    @export("probe")
    probe()
        asm
            [aarch64] "wfi"

    error: this assembly has no arm for 'x86_64', 'riscv64', 'riscv32', 'thumb', 'wasm32' or 'craft'.
    Every processor needs an answer, so that one without instructions is found here rather than by
    whoever first builds for it — write the instructions, write an empty arm if none are needed there,
    or write 'unavailable' with the reason there is nothing to write

The rule is inline-assembly.md, "Every architecture needs an answer": "The arms must cover every
processor a target can be built for". But packages.md, "A package that builds for some targets only",
says that on a target `only_targets` leaves out, "every command refuses the package before reading a
line of it". In such a package no build can reach the other arms, and the manifest already tells
whoever builds for another processor that there is nothing for it.

Workaround (used): the `unavailable` arm on every block. VOS's manifests do not set `only_targets`,
since it would not remove a single arm.

Clean form: in a package with `only_targets`, a block names only the processors those targets have;
or a module may state once that it is one processor's.

## Milestone 1: exceptions and a timer interrupt

## 2. No integer renders in hexadecimal without an allocator (minor)

Checked on sysl 0.21.2.

The kernel reports `ESR_EL1`, `ELR_EL1` and `FAR_EL1` in hexadecimal (`trap.details`, `task.kill`),
and has `heap = false`. Decimal reaches the UART through `println` and the kernel's `putchar` without
an allocation; hexadecimal does not:

    module com.probe

    import sysl.fmt.hex

    @export("putchar")
    putchar(c: int) -> int = c

    @export("probe")
    probe(value: u64)
        println("esr=", value)
        println(hex(value, 16))

    error: this reaches 'sysl.fmt.hex.ulong', which makes heap storage through
    'sysl.Rendering.finish', and 'aarch64-freestanding' provides no allocator — an allocator-free
    module may only call what is allocator-free itself

The first `println` is accepted. A format string, `println(f"esr=${value}%016x")`, is refused at the
string: "the string a value renders as needs an allocator, and 'aarch64-freestanding' provides no
allocator — it may hold and release storage made elsewhere, and may make none of its own".

library/core.md, "Rendering to a sink", says rendering into a `Writer` "costs no allocation and a
module under `no alloc` can still log". That path is the `display_*` family, whose `FormatSpec` holds
a width, a precision and a side and no radix, so `display_int` and `display_uint` write decimal only.
The one allocation-free hexadecimal renderer in the library is `debug_address`, a raw pointer's
`Debug`: `0x` and no padding digits.

Workaround (used): `pl011.put_hex`, a loop over sixteen nibbles.

Clean form: a radix in `FormatSpec` that `display_uint` honours, so an `f"%x"` hole can render into a
`Writer` without building its string; or an allocation-free `display_hex`.

## Milestone 2: kernel objects and a first user task

## 3. `embed` cannot be pointed at a build's output directory (minor)

Checked on sysl 0.21.2.

The kernel takes each program's ELF file into its image with `embed`, and the file is the output of
another package's build. Where that output goes is the build's business: `scripts/boot-test.sh` puts
the kernel in `VOS_OUT` (default `scratch/`), and the programs belong beside it. But the path is a
string literal, read against the source file:

    const DIRECTORY = "."
    val bytes = embed(DIRECTORY + "/data.bin")
    println(bytes.len)

    error: 'embed' reads its file while compiling, and a build that is replayed has to know which
    files it read without compiling again — so the path is written as a string literal, not
    computed: embed("logo.bin")

The reference says why (arrays.md, "A file's bytes, embedded": "The path is a string literal and
nothing else. A build that is replayed has to know which files it read without being compiled
again"), and the rule is sound. What is missing is any other way in: no manifest key, flag or
feature names a directory `embed` reads against, and a package cannot depend on another package's
built image (a `workspace = true` dependency is a library), so nothing orders the two builds either.

Workaround (used): the boot test builds every program in `apps/` into `build/apps/`, a directory in
the tree that git ignores, before it builds the kernel; `kernel/main.sysl` embeds
`../build/apps/hello.elf` and `../build/apps/fault.elf`. `VOS_OUT` moves the kernel and its boot log
but not the programs.

Clean form: a manifest entry that names a directory for `embed` to read a prefix against, recorded
in the build's key as the files are (`embeds { programs = "../build/apps" }`, read as
`embed("programs:hello.elf")`); or a dependency on another member's built image, which the build
orders and rebuilds.

## 4. A user address becomes a kernel pointer through `ptr_cast` like any integer, and no access can recover from a fault (gap)

Checked on sysl 0.21.2.

A system call's pointer argument is an address in the calling process's space. VOS takes it as the
`u64` in the saved frame (`task.debug_write`) and never loads through it: `mm.user_range` walks the
process's own tables for every page the range touches, and `mm.user_byte` reads each byte through the
kernel's linear map of the physical address the walk found (`kernel/com/vinctus/vos/kernel/mm/space.sysl`).

sysl spells a typed user address: `type UserPtr[T] = new u64` is accepted, its parameter phantom
(declarations.md, "A `new` type may take parameters"). It does not keep that address out of the
kernel's own pointers:

    module com.probe

    import sysl.raw.ptr_cast

    struct Message
        label: u64
        words: [9]u64

    type UserPtr[T] = new u64

    @export("probe")
    probe(p: UserPtr[Message]) -> u64
        val message: *Message = ptr_cast(usize(p))
        message.label

compiles with no diagnostic. One conversion makes the process's address a kernel `*Message`, and the
read is an EL1 load from an address the process chose. memory.md, "Reinterpreting storage", lists
`ptr_cast(n)` as "a number as a pointer" in the unsafe tier, and the reference has no other kind of
pointer: nothing marks a pointer as belonging to another address space. Nor does any form let a load
that faults resume at a recovery point the trap handler can find (Linux's exception-table fixups), so
a copy from user memory cannot try the access and answer an error; it has to prove the access safe
first.

Workaround (used): the table walk before any byte is read, and every byte read through `to_virt` of
the physical address it found, so the kernel never loads from a user address.

Clean form: a pointer qualifier for another address space (or a library type) from which `ptr_cast`
refuses to make a `*T` without a named conversion; and a fault-tolerant copy, a load whose fault
resumes at a recovery the exception handler can look up.
