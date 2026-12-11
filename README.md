<h1 align="center">moonletter</h1>

<p align="center"><img src="assets/logo.svg" width="220" alt="moonletter logo: a moon rising over a gridded sea, its reflection narrowing to one red cell"></p>

<p align="center"><strong>Deterministic Linux within 4× of native speed, with no hardware virtualization.</strong></p>

moonletter runs an Alpine Linux userland from a snapshot. Two runs with the
same seeds produce the same console output, the same clock reads and the same
guest memory, bit for bit. It runs ARM64 guests on ARM64 hosts. Guest compute
takes about 4× native time, and system calls 1.3–3.3×.

It builds one binary, `bin/ndrun`, from
[unkernel](https://github.com/pithings/unkernel)'s Linux kernel, a host
written in Zig and a JIT for guest code.

## How it works

<p align="center"><img src="assets/architecture.svg" width="900" alt="Call stack: the Zig host runs the translated Linux kernel; the kernel calls kwemu and njit to run unmodified ARM64 programs, and calls the host for clock, random bytes, disk I/O, interrupts and console, each fixed by the run's inputs, so the same snapshot, command and seeds give the same run bit for bit"></p>

unkernel compiles Linux to WebAssembly. moonletter translates that
`unkernel.wasm` to C with wabt's `wasm2c` and compiles the C natively with
`zig cc -O2`. The kernel is unkernel's own build.

The host (`host/`, Zig) restores a snapshot and answers every call the kernel
makes to it:

- the clock advances a fixed step on every read (5 µs by default);
- random bytes come from a seeded SplitMix64 stream;
- disks are held in memory, and writes and flushes complete after seeded
  latencies;
- the command is typed at the console at a fixed virtual time.

Interrupts are raised only inside these calls, so the guest's own execution
decides where they land. The host runs on one thread and never gives the
guest the real time.

Guest programs are unmodified ARM64 binaries. unkernel runs them in kwemu,
its ARM64 emulator inside the kernel. moonletter builds kwemu natively from
its Zig source and routes the kernel's calls to it (`tools/splice.py`).
`patches/kwemu-native-jit.patch` adds njit, which translates frequently run
guest blocks to host ARM64 code. The generated code does the TLB lookup and
counts the instruction budget inline, so interrupts arrive at the same
instruction counts as under kwemu's interpreter.

## Exactness

njit does not change what a guest can observe. With njit on or off, at any
compile threshold and with each of its features disabled in turn, a run gives
the same console hash, the same number of clock reads and the same digest of
guest memory. `./test.sh` includes kwemu's lockstep fuzz, which runs random
instruction sequences on njit and on the reference interpreter and compares
registers, memory and instruction counts after every slice.

`--kwemu wasm` runs the kwemu compiled into the translated kernel, and
`--kwemu native` the native one. Both give the same console output and clock
reads.

For the same snapshot, seeds and command, `ndrun` produces the same console
bytes, clock reads and disk operations as unkernel's wasm kernel running in
V8 under a deterministic JavaScript host. This was checked on the benchmark
below, and on a multi-process workload with disk writes across 12 scheduler
seeds.

Every run prints a JSON report on stderr with `consoleSha256` and
`memoryDigest`. Two runs with the same seeds print the same values.

## Speed

<p align="center"><img src="assets/benchmarks.svg" width="900" alt="Benchmark: compute slowdown against native, geomean of 7 workloads: moonletter 4.1x, QEMU TCG fixed icount 10.7x, Renode 1.17.1 60.0x; 1 million getpid calls: moonletter 46 ms, QEMU 2,578 ms, Renode 7,208 ms; native macOS 14 ms"></p>

Slowdown against the same program run natively on macOS. Apple M1 Pro,
macOS 26.2, one guest CPU, December 2026.

| Workload | moonletter | unkernel, deterministic JS host | QEMU TCG, fixed icount shift | Renode 1.17.1 |
|---|---|---|---|---|
| **Compute, geomean of 7 workloads** | **4.1×** | 16.1× | 10.7× | 60× |
| getpid, 1M calls | 3.3× | 6.4× | 172× | 515× |
| pipe write and read, 200k round trips | 1.3× | 3.5× | 15× | 75× |
| fork, exit and wait, 2000 processes | 0.04× | 0.06× | 1.5× | 5.6× |

- The compute workloads come from a Go benchmark (`GOMAXPROCS=1`): sha256 of
  32 MB, gzip of 4 MB, JSON over 20k records, sorting 1M integers, a 1M-entry
  map, a 20M-iteration float loop and 200k channel round trips. Each is timed
  on the host between the two console lines the guest prints around it. The
  float loop runs at 1.0× and sha256 at 1.3×. JSON and channels are the
  slowest, at 11×.
- moonletter and Renode are medians of 10 interleaved rounds, each round
  running native, moonletter and Renode once. moonletter's compute geomean
  ranged from 3.6× to 4.5× across rounds.
- The unkernel column is the median of 7 runs earlier the same day, on the
  same machine with the same workloads.
- QEMU and Renode booted Alpine's own 7.3.7 kernel with the same workload
  binaries.
- QEMU ran TCG with a fixed instruction count
  (`-icount shift=0,sleep=off -seed 1`). Its column is the median of 3 runs
  on a quiet machine, outside the interleaved rounds. With the emulated clock
  also on virtual time (`-rtc base=…,clock=vm`), this configuration printed
  identical output in 13 of 13 runs. QEMU's adaptive mode (`shift=auto`) and
  plain TCG are not deterministic, and they are no faster: in 10 later
  interleaved rounds they took 1.2× and 1.06× the fixed shift's time on
  compute.
- Renode used the fastest deterministic configuration we found: a
  Cortex-A53 at 3000 MIPS, a 10 ms quantum and idle time skipped.
- The fork row compares a Linux fork inside the guest with a native macOS
  fork, which is much slower.
- Other work was running on the machine during the interleaved rounds.

These deterministic systems are not in the table.

| System | Why it isn't a like-for-like baseline |
|---|---|
| Meta's Hermit | x86-64 Linux only. It runs programs under ptrace and seccomp on the host's Linux kernel, with no guest kernel or block devices |
| Antithesis | Commercial and closed source. Its deterministic hypervisor uses hardware virtualization, not software CPU emulation |
| Intel Simics, Arm Fast Models | Proprietary, licensed commercial virtual platforms |
| Bloodhound | A patched QEMU running TCG for x86-64 guests. On macOS its real-VM mode is experimental. The QEMU TCG column already covers this approach |
| gem5 | A microarchitecture simulator for hardware research. Its detailed CPU models run orders of magnitude slower |

## Quick start

Needs an Apple silicon Mac with `curl`, `tar`, `shasum`, `patch` and
`python3` (3.9 or later; the one in Xcode's command line tools works).

```bash
./setup.sh                                    # fetch the pinned tools, build bin/ndrun
./snapshot.sh examples/hello snapshots/hello  # boot Alpine once and save it
./run.sh snapshots/hello                      # one deterministic run
./run.sh snapshots/hello --seed 2             # other random bytes, same everything else
./test.sh                                     # unit tests and njit's lockstep fuzz
```

`setup.sh` takes a few minutes, most of it compiling the translated kernel.
Everything it fetches goes into `.toolchain/`, `node_modules/` and `build/`.
Nothing is installed system-wide.

## What setup.sh fetches and builds

Each download is pinned and checked against its SHA-256 before use.

| Input | Version | Source |
|---|---|---|
| Zig | 0.16.0 | ziglang.org |
| wabt (`wasm2c`) | 1.0.42 | github.com/WebAssembly/wabt releases |
| Node.js | 24.23.0 | nodejs.org |
| unkernel source (kwemu) | commit `3ef745b` | github.com/pithings/unkernel |
| unkernel npm package (SDK and `unkernel.wasm`) | 0.3.0-261130-3ef745b | registry.npmjs.org, locked in `package-lock.json` |
| Alpine image (`alpine.erofs`) | release v0.3.0-261130-3ef745b | github.com/pithings/unkernel releases |

Then it:

1. copies kwemu's source out of the unkernel commit into `kwemu/`, applies
   `patches/kwemu-native-jit.patch` and translates kwemu's C header for Zig.
2. checks that the npm package's `unkernel.wasm` is the pinned one.
3. translates it to C (`wasm2c --num-outputs 16`), renames kwemu's entry
   points so the host can route them (`tools/splice.py`), stubs the devices
   the host does not offer (`tools/gen_stubs.py`), and checks both against
   `host/kwcpu.zig` and `host/stubs.zig`.
4. compiles the 16 kernel files in parallel (`build-kernel.sh`), kwemu
   (`build-kwemu.sh`) and the host (`build-host.sh`) into `bin/ndrun`.

## Running

`snapshot.sh PAYLOAD_DIR OUT` packs a directory into `OUT.tar`, which the
guest sees as its second disk (`/dev/wdb`, 64 MiB). It boots Alpine with
unkernel's SDK (`snapshot/make-snapshot.mjs`) until the shell answers, syncs,
and writes `OUT.snap`. The boot runs on real time, so two snapshots of the
same payload differ. Runs from one snapshot are deterministic.

`run.sh OUT [OPTION...]` restores `OUT.snap`, unpacks the payload in the
guest, runs its `run.sh` and powers off. Options after `OUT` go to `ndrun`:

| Option | Effect |
|---|---|
| `--seed N` | seed of the guest's random bytes (default 1) |
| `--sched-seed N` | seed of the disk latencies (default: `--seed`) |
| `--step-us US` | virtual time per clock read (default 5) |
| `--at-ms MS` | virtual time at which the command is typed (default 200) |
| `--jit-threshold N`, `--jit-off fp,chain,fill` | when njit compiles a block, and which of its features are off |
| `--out FILE` | full report, with the console lines and their virtual times |
| `--dump FILE` | guest memory at exit |
| `--quiet` | no console echo |

`run.sh` uses native kwemu with njit on. To compare a run against kwemu's
interpreter, call `bin/ndrun` with the same `--snap`, `--distro`, `--disk`
and `--cmd` as `run.sh`, plus `--kwemu native` alone. `--kwemu wasm` runs the
kwemu compiled into the kernel. `bin/ndrun` with no arguments prints every
option.

## Changing the JIT

`setup.sh` generates `kwemu/` from the unkernel commit and the patch. After
editing files under `kwemu/`, rebuild with `./build-kwemu.sh &&
./build-host.sh`, test with `./test.sh`, and run `./make-patch.sh` to write
the edits back into `patches/kwemu-native-jit.patch` before running
`setup.sh` again. To build a copy with assertions checked:

```bash
OPTIMIZE=ReleaseSafe KWEMU_OBJECT=build/kwemu-safe.o ./build-kwemu.sh
OPTIMIZE=ReleaseSafe KWEMU_OBJECT=build/kwemu-safe.o ./build-host.sh ndrun-safe
```

## Limits

- ARM64 hosts only, since njit emits ARM64 code.
- Tested only on macOS on Apple silicon. njit uses macOS's JIT memory calls
  (`pthread_jit_write_protect_np`, `sys_icache_invalidate`), and `setup.sh`
  fetches macOS builds of its tools. Linux on ARM64 needs those two pieces
  ported.
- One guest CPU. The host runs unkernel's uniprocessor kernel.
- The guest has a console and block devices, and no network.
- `ndrun` restores only snapshots of the unkernel build it was compiled from.
  The snapshot's kernel banner identifies the build.
- njit runs guest floating point natively only while the guest's FPCR is
  zero. Other blocks run in kwemu's interpreter.

## Credits

- [unkernel](https://github.com/pithings/unkernel) by Pooya Parsa, which runs
  Linux on WebAssembly. moonletter uses its kernel, its ARM64 emulator kwemu
  (extended here with njit), its SDK for snapshots and its Alpine image.
- [wabt](https://github.com/WebAssembly/wabt)'s `wasm2c`, which translates
  the kernel to C.
- [Zig](https://ziglang.org), which compiles all of it.

## License

GPL-2.0-or-later ([LICENSE](LICENSE)). kwemu, which the patch modifies, is
GPL-2.0-or-later as part of unkernel. The Linux kernel that `setup.sh`
translates into `bin/ndrun` is GPL-2.0-only. unkernel's SDK, which the
snapshot tool uses, is MIT.
