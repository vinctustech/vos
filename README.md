# VOS

VOS (Vinctus Operating System) is a small microkernel operating system for aarch64, written in
[sysl](https://sysl.sh). The kernel handles address spaces, threads, scheduling, IPC and interrupt
delivery; drivers, filesystems and the display run as user-space servers.

VOS's native interface is handles and IPC. POSIX is provided as a layer in user space (the
[yalibc](https://github.com/edadma/yalibc) C library over VOS's servers, and a `posix` server), so
existing C programs can be ported, and `/bin/sh` is a port of dash. The interactive shell is
[vsh](https://github.com/vinctustech/vsh).

It targets QEMU's `virt` machine, running under HVF on Apple silicon.

VOS is at the design stage. See [ROADMAP.md](ROADMAP.md) for the design and milestones, and
[FINDINGS.md](FINDINGS.md) for what building it has taught us about sysl.

## License

ISC. See [LICENSE](LICENSE).
