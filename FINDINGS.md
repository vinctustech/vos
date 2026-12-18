# VOS — findings against sysl

Places where sysl could not cleanly express what VOS needs. Each finding records what was written,
the shortest input that shows it, the exact diagnostic, what the reference says, and the workaround.

## Milestone 2: kernel objects and a first user task

On sysl 0.21.1.

## 1. `embed` cannot be pointed at a build's output directory (minor)

Milestone 2, carrying the first user programs. The kernel takes each program's ELF file into its
image with `embed`, and the file is the output of another package's build. Where that output goes is
the build's business: `scripts/boot-test.sh` puts the kernel in `VOS_OUT` (default `scratch/`), and
the programs belong beside it. But the path is a string literal, read against the source file:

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

## What worked in milestone 2

- **The kernel in the high half, from keel's milestone 2.** The tables, `TCR_EL1`, `SCTLR_EL1`,
  `TTBRn_EL1` and `PAR_EL1` are `@packed` bitfield structs, and keel's trip through memory
  (keel 8) is gone: a descriptor is written with `.bits` and read with `TableDesc::Bits(word)`, and
  `SCTLR_EL1` is changed with `Sctlr::Bits(read_sysreg("sctlr_el1")) with { m = 1, c = 1, i = 1 }`.
  The boot path before the MMU is on is ordinary sysl that compiles to PC-relative code, at -O1 and
  -O0, under HVF and TCG.
- **A type's alignment reaches storage** (keel 12): `@align(4096) struct Table` in a module `var`
  array puts the array on a page boundary, with no `@align` on the binding.
- **Module `val`s of enum variants fold** (keel 15): the kernel's protections, `Prot(Normal,
  KernelRo, true)` and the rest, are module `val`s again.
- **`Atomic` works once the MMU is on.** The tick counter is `Atomic[u64]`; the interrupt handler's
  `add` is an `ldxr`/`stxr` pair on Normal memory, which would fault on the Device memory of
  milestone 1.
- **A generic pool over raw storage.** `Pool[T]` holds `*T`, `*u32` free-list and generation arrays
  in frames from the page allocator, with methods declared in the struct; a module `var` of it,
  `Pool(null, null, null, 0, 0, 0)`, folds into `.bss`.
- **`heap = false` makes "no allocation" a compile-time fact.** With `capabilities { heap = false }`
  in the kernel's manifest, an interpolated string in `kmain` is refused: "the string a value
  renders as needs an allocator, and 'aarch64-freestanding' provides no allocator".
- **`embed` carries the programs** (keel 33): `embed("../build/apps/hello.elf")` is a `[]const u8`
  in `.rodata`, read against the source file, 16-byte aligned, with the file in the build's key;
  keel's `.incbin` labels and working-directory dependence are not needed.
- **A runtime calls `main` through an `extern`** (keel 35): `lib/rt`'s `_start` is two instructions,
  and `start` is `exit(program_main(0, null))`.
- **The ABI is a workspace package.** `abi/` (module `com.vinctus.vos.abi`) is a dependency of the
  kernel and of `lib/rt`, and each app depends on `lib/rt` alone; imports name the module, not the
  package.
- **`u64.wrap(value)`** gives a negative error answer its two's complement for x0 in every build,
  where `u64(value)` would stop a debug build.
- **An exported `memmove` is checked against the standard library's declaration of it**: written
  with `source: *u8`, it was refused for disagreeing with `sysl.sys.sysl_memmove`'s `*const byte`.

## What worked in milestone 1

On sysl 0.21.0. keel recorded gaps against earlier releases for the same code, and each is
gone:

- **`volatile` module storage** (keel 6): `var ticks: volatile u64` is accepted, so the tick count the
  IRQ handler writes and the boot path polls needs no wrapper struct and no reliance on an `asm`
  block's memory clobber. `Atomic` still cannot be used before the MMU is on, which is the
  architecture's rule, not sysl's.
- **Constants in assembly** (keel 7): the vector code takes `{FRAME}`, `{X30}` and `{SPSR}` from
  `sizeof` and `offsetof`, and `breakpoint` writes `brk #{RESUMABLE_BRK}`, so the immediate the
  handler resumes after is stated once.
- **Bitfield conversion** (keel 8): `Syndrome::Bits(raw)` decodes `ESR_EL1` with no trip through
  memory.
- **Fallible enum conversion** (keel 9): `ExceptionClass.try(syndrome.ec)` answers `None` for a
  class VOS does not name, so no search over the variants.
- **System registers and barriers** (keel 10, 14): `read_sysreg`, `write_sysreg`, `write_pstate`
  (DAIFSet and DAIFClr, which the compiler refuses through `write_sysreg` with advice naming
  `write_pstate`) and `isb()`. The only `asm` inside functions is `wfi`, `brk` and `hvc`.
- **Device accesses under HVF** (keel 83): every `volatile` access is one plain `ldr` or `str`. The
  linked image's writeback instructions are all stack pushes and pops and the `.bss` clear, none at
  a device, and the boot passes under HVF at the default level.
