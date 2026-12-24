# Dual-running and native performance: research

This document records what stands between the current product and two
ambitions: running two guests at once, and making guest userspace feel
native. It states the current contracts it relies on and links their
owners; it does not change any contract. Current behaviour lives in
[`architecture.md`](architecture.md), attempted performance work in
[`optimization-history.md`](optimization-history.md), and measurement
rules in [`../tests/perf/README.md`](../tests/perf/README.md).

## Verdict first

- **Two live kernels in one process is a research project, not a
  feature.** Five independent process-wide assumptions each block it
  alone (below). None is a small patch; together they are a runtime
  redesign with a kernel-ABI component.
- **Most of what dual-running would feel like is reachable sooner:**
  containers inside one guest (already possible), and a suspended
  second guest swapped in seconds (quiesce/hibernation already exist).
  Those two cover "Android and Linux side by side" for everything
  except literally simultaneous execution.
- **"Native performance" is already partly true and partly
  impossible.** The kernel, GPU and video paths run natively today.
  Guest userspace cannot execute directly on iOS (below); the ceiling
  is a good JIT/AOT, and the largest remaining wins are (1) making
  sure the JIT is actually on, (2) extending AOT rewriting from the
  Android image to Linux guests, and (3) memory-transfer cost in the
  gadget engine, which the optimization history identifies as the
  largest share of fast-path cost.

## Where the speed already is

```text
guest userspace (arm64/x86-64 ELF)
  -> gadget interpreter  OR  JIT native blocks  OR  AOT rewritten code
  -> software MMU (128 TiB task range, 4 KiB guest pages on 16 KiB host)
guest kernel (UML, native arm64, linked into the runtime framework)
  -> virtio devices (vhost-user, in-process)
  -> KosmicKrisp Vulkan->Metal / Zink GL / VideoToolbox / libslirp
```

- The UML kernel is compiled to native arm64 and runs unemulated
  ([`../README.md`](../README.md)); syscalls, scheduling, filesystems,
  namespaces and SELinux are real kernel work at native speed.
- GPU work reaches Metal through KosmicKrisp (Vulkan 1.4) and Zink
  (OpenGL 4.6 / GLES 3.2); video decode/encode is VideoToolbox
  ([`graphics.md`](graphics.md)). A guest game is therefore mostly
  bounded by its CPU code and by translation layers, not by a software
  rasterizer.
- Userspace is the emulated part, by design: an iSH-style threaded
  gadget interpreter with SMP, a native-block JIT where executable
  memory is available, and AOT-rewritten libraries for the Android
  image ([`architecture.md`](architecture.md#cpu-execution-and-scheduling),
  [`architecture.md`](architecture.md#ahead-of-time-code)).

## Dual-running

### What "dual" can mean, in increasing difficulty

| Tier | Meaning | State |
| --- | --- | --- |
| 0 | Fast switch: power one guest off, boot another in the same process | Implemented (same flavour; cross-flavour needs relaunch) |
| 1 | Many systems at once inside one guest: Docker/LXC/systemd-nspawn containers, namespaces | Possible today; the kernel carries namespaces/SELinux |
| 2 | Two guests resident, one live, one quiesced/hibernated; swap without reboot | Measurement step implemented (below); resident RAM remains |
| 3 | Two live kernels, same flavour (Linux + Linux) | Blocked by the five assumptions below |
| 4 | Two live kernels, cross-flavour (Android + Linux) | Tier 3 plus the loader flavour latch |
| 5 | Two processes | Not available to an iOS app; do not plan on it |

Tier 1 deserves emphasis: a second *distribution* rarely needs a
second kernel. Docker and LXC guests already convert and boot, and
inside one booted guest, containers give separate root filesystems,
network namespaces and init systems at native kernel speed, sharing
one RAM budget instead of splitting it. The honest limit is one
kernel version and one display/input focus.

Tier 2 is the best effort-to-feel ratio after Tier 1. Quiesce,
hibernation to a temporary image, resume, and guest hand-back after
clean power-off already exist
([`architecture.md`](architecture.md#guest-lifecycle),
[`architecture.md`](architecture.md#hibernation)). A resident-but-held
second guest still needs its RAM and kernel window held while the
first runs, which is the same address-space problem as Tier 3 in
miniature; a hibernated-to-disk second guest avoids that and swaps at
disk speed. Measure swap time before promising it.

The measurement step is implemented as Hibernate & switch in the boot
menu: quiesce the running guest, switch only when its storage is
confirmed settled, resume it to power off cleanly, boot the chosen
guest, and record the hibernate, shutdown and total legs with a
swap-back offer. The hibernated RAM image belongs to the live run, so
disk state survives the swap and RAM does not; the recorded legs are
the evidence for whether holding RAM across a swap is worth the
runtime work.

### The five blockers for two live kernels

1. **Process admission serializes runs.** Each `uml_emulator` handle
   admits one run, and runs across handles serialize through a
   process address-space gate because an embedded kernel's fixed host
   mappings cannot be shared
   ([`architecture.md`](architecture.md#runtime-ownership),
   `darwin/emulator/src/emulator.cpp`). The public contract says it
   plainly: "A process runs one guest"
   (`darwin/api/include/uml/emulator.h`). Two live guests need this
   gate, the guest-RAM claim/hand-back state machine, and the
   one-JIT-budget/one-vCPU-count rule all made per-guest.
2. **The native kernel window is fixed and process-lifetime.** The
   kernel window is reserved once, guest pages map with `MAP_FIXED`
   and release back to protectionless reservations, never `munmap`
   ([`architecture.md`](architecture.md#memory-and-executable-code),
   `darwin/runtime/native_kernel_layout.hpp`). On a device the window
   packs against the signed iOS envelope, so two windows must split
   an envelope that one guest already sizes against: each guest's
   maximum RAM roughly halves before any other cost, and the
   auxiliary/vmalloc allowance is per-kernel overhead paid twice.
   Address space, not RAM, is the first wall on a 128 GB iPad-class
   device with a jetsam limit.
3. **Process-wide kernel state.** A run installs signal dispositions,
   masks, an alternate signal stack and `ITIMER_REAL`, and restores
   them at the end (`darwin/runtime/kernel_signal_scope.cpp`,
   `darwin/api/include/uml/emulator.h`). `SIGALRM` ticks one kernel;
   carrier threads, the RTC helper and Darwin-signal wakeups assume
   one kernel's thread set. Two kernels need per-guest signal routing
   or a move to per-thread timers, which is a kernel-series change,
   not app code.
4. **One executable-memory region.** On a physical device the
   debugger-prepared JIT region is sized once per process, capped,
   and shared by the arm64 JIT arena and FEXCore
   ([`architecture.md`](architecture.md#executable-code),
   `darwin/cpu/jit_memory/executable_memory.cpp`). Two guests split
   it, and every run must currently agree on one translation-cache
   budget and vCPU count. Gadget-only dual-running avoids this
   blocker at interpreter speed, which is a useful first milestone.
5. **Singleton devices and budgets.** The guest is vsock CID 3 and
   the host CID 2 (`darwin/device/vsock/README.md`); libslirp guests
   share one MAC/subnet/port-forward space; the GPU budget `B` is
   derived from one launch's planning limit
   ([`architecture.md`](architecture.md#memory-and-executable-code));
   the management console binds one per-run directory; disk locks,
   the session record, memory-pressure response and hibernation all
   assume one guest. Each is individually small; together they are
   the long tail that decides whether Tier 3 ships.

Cross-flavour (Tier 4) adds the loader latch: one runtime framework
is selected per process for its lifetime, because each framework's
kernel is fixed in its signed carrier
(`GuestHost/Sources/KernariumRuntimeLoader.h`,
`Kernarium/Kernarium/ContentView.swift`). Loading two frameworks is
not itself impossible — each carries its own runtime copy — but both
want the same kernel-window envelope, the same JIT region and the
same device singletons, so Tier 4 is Tier 3 with worse constants,
not a shortcut around it. Android also brings its own disk layout
(exactly two disks) and boot-status reporting.

### A credible path, with kill criteria

1. **Tier 1 product polish (days).** Make containers first-class:
   documented Docker/LXC/systemd-nspawn recipes, a second rootfs
   mounted inside the running guest, port-forward and vsock recipes
   for reaching it. Kill criterion: none; this is useful regardless.
2. **Tier 2 swap (weeks).** Hibernate guest A to disk, boot guest B,
   swap back; measure end-to-end swap time and footprint on device.
   Kill criterion: swap slower than a cold boot of the smaller guest,
   or hibernation image size makes it a storage problem.
3. **Tier 3 spike, gadget-only, Linux + Linux (a research branch).**
   Two windows at half envelope, per-guest admission/hand-back,
   per-guest signal/timer routing, CID/MAC/subnet allocation, split
   GPU budget, one display focus with the other guest headless or
   frame-tapped. Success is two shells answering at once, not a
   product. Kill criteria: address space cannot hold two useful
   guests on the target device, or signal/timer routing needs kernel
   changes that destabilize the single-guest path.
4. **Tier 4 only if Tier 3 survives**, and only with a named user
   need that Tier 1/2 cannot meet, because Android + Linux doubles
   the device and budget work for the same envelope.

## Native performance

### Why userspace cannot simply run natively

- **Code signing / W^X.** iOS executes only signed code from the app
  bundle, plus the one debugger-prepared JIT region. A downloaded
  Linux ELF cannot be mapped executable and jumped to; that is the
  whole reason gadgets, JIT and AOT exist.
- **ABI.** Guest code expects Linux syscalls, signals, TLS layout,
  `x18` as a platform register the host reserves, and 4 KiB pages
  with per-page permissions on a 16 KiB-page host. Direct execution
  would fault into the wrong kernel with the wrong semantics; the
  software MMU is what makes guest page semantics exact.
- **Self-modifying and dynamically generated code** (browsers, ART,
  Wine) must be invalidated and retranslated; a native jump has no
  hook for that.

So the target is not "native" but "native-feeling": JIT/AOT code
with a thin MMU probe, native kernel, native GPU.

### Ranked paths

1. **Ensure the JIT is actually on, and visible.** On device, JIT
   needs the debugger-prepared region (StikDebug universal script);
   without it every guest silently runs gadgets. Product work:
   surface engine state in the UI, warn when a launch falls back,
   size the prepared region for the guests actually booted
   (`jit_matches_prepared`), and keep the 5-minute build/check habit
   for engine regressions (`tests/perf/check_jit_zero_gate.py`).
   This is likely the largest single speed difference available to
   a user today, and it is packaging/UX, not compiler work.
2. **Extend AOT rewriting to Linux guests.** `tools/aot` already
   rewrites Android system libraries into a signed, read-only blob
   that runs at native speed with SHA-256 page verification and
   immutable-mapping rules
   ([`architecture.md`](architecture.md#ahead-of-time-code),
   [`../tools/aot/README.md`](../tools/aot/README.md)). The same
   treatment for a pinned Linux guest's hot libraries (libc, Mesa,
   browser/engine libraries) is the closest legal thing to native
   userspace without a debugger. Costs: blob size, per-distro
   pinning, immutable (EROFS) rootfs requirement, and the study
   line's lessons — coverage chosen by exclusive samples, not by
   library count ([`optimization-history.md`](optimization-history.md#ahead-of-time-code-study-line)).
3. **Gadget memory-transfer cost.** Host-instructions-per-guest-
   instruction measurement puts memory transfers as the largest
   share of gadget fast-path cost, with a few hundred hot entries
   covering nearly every execution
   ([`optimization-history.md`](optimization-history.md#host-instructions-per-guest-instruction)).
   Any new gadget work should start from the execution histogram
   and a ceiling probe (`tests/perf` gadget ceilings), and must
   clear the history's bar: several plausible wins were rejected
   because instruction count fell while cycles did not.
4. **Syscall and MMU boundaries.** Persistent per-vCPU state already
   cut syscall-boundary copying; remaining candidates are measured,
   not guessed: guest-entry lifecycle contention was a shared cache
   line, not the syscall itself (history, G302). Multicore scaling
   trials repeatedly found shared lines and MMU metadata, not raw
   engine cost; profile at the vCPU count the device actually runs
   (four was the iPad sweet spot in the recorded sweep) before
   adding vCPUs.
5. **GPU/display path.** Prefer the Venus Vulkan route where the
   guest supports it, keep shader caches warm across boots, present
   at display-link rate, and avoid CPU readback scanouts
   ([`graphics.md`](graphics.md)). For games, guest CPU translation
   and shader compilation usually dominate; measure with the
   whole-submit timing domain, not render-only queries.
6. **Storage and network.** UBD discard batching and dirty-page
   expiry are already tuned; the remaining user-visible cost is
   usually guest page-cache behaviour under a small RAM budget.
   Sizing guest RAM and vCPUs per device class, and trimming page
   cache under pressure instead of jetsam, beats micro-tuning here.
7. **x86-64 guests** are a separate budget: gadgets by default,
   FEXCore JIT only in the x86-64 runtime with prepared executable
   memory. Expect translation-layer speed, not native; Steam-class
   workloads should be judged on the Deckarium/x86-64 path, not
   promised from the arm64 numbers.

### Measurement rules for any of the above

Follow [`../tests/perf/README.md`](../tests/perf/README.md): matched
builds, one vCPU count per series, ABBA alternation, one guest per
measurement, device settle time between runs, and a brief entry in
[`optimization-history.md`](optimization-history.md) for every
accepted or rejected attempt. A change that removes instructions,
probes or steps has not won until wall time moves outside run-to-run
spread on the device; the history is full of exact, well-built
changes that did not.

## Recommended order

1. JIT-on visibility and fallback warning (product, days).
2. Tier 1 containers polish; Tier 2 hibernate-swap measurement.
3. AOT-for-Linux study on one pinned guest image, sample-chosen
   libraries, blob-size budget stated up front.
4. Gadget memory-transfer work only behind a ceiling probe.
5. Tier 3 dual-kernel spike only after 1–3, gadget-only, with the
   kill criteria above written into the branch from day one.
