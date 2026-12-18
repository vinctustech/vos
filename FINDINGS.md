# VOS — findings against sysl

Places where sysl could not cleanly express what VOS needs. Each finding records what was written,
the shortest input that shows it, the exact diagnostic, what the reference says, and the workaround.

None yet.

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
