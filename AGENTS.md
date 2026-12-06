# Working on LSM (for agents)

Read `ROADMAP.md` first: it holds the goal, the milestone you are on, and what is already known. These rules apply to
the whole repository; a directory with its own `AGENTS.md` adds rules for that directory.

## What this project is

LSM shows macOS apps as ordinary Linux windows on an x86 PC, on top of an interchangeable engine that runs macOS
(a macOS 26 VM now; hosted Stambha later; possibly a native-kernel hybrid). Code in `guest/`, `host/` and `proto/` must
never depend on which engine is underneath.

## Hard rules

- **No Apple binaries, ever,** in the repository, its history or its releases: no kexts, kernelcaches, disk images,
  trust caches, firmware, SMC/OSK keys, or anything recompiled from Apple binaries. Apple parts come from the user's own
  installs at runtime.
- **Upstream projects are Git submodules** under `upstream/<name>`, pinned to a commit (XNU, Stambha, QEMU,
  reims-vgpu, Cloud Hypervisor/crosvm, Mesa, LLVM); never copy their trees into ours. Our changes to them live as patch
  files next to the build scripts that apply them, so moving to a newer upstream means reapplying a few patches.
- **Licenses:** every source file carries an `SPDX-License-Identifier`. Our own code is `GPL-2.0-or-later`
  (`docs/decisions/0001-project-license.md`). Code derived from another project keeps that project's license
  (xnulinux kexts: APSL-2.0 or BSD-2-Clause-Patent; Stambha: GPL-2.0-or-later).
- **NullMoth (PolyForm Noncommercial): reimplement, don't copy.** Reading and learning from it is fine, and we may
  reimplement parts of it in our own code. Never paste its code into ours: GPL lets anyone use our code commercially,
  which NullMoth's license forbids.
- **Reverse engineering Apple binaries is allowed** when published sources and observed behavior aren't enough, but
  never copy code from them directly. Use a two-agent clean room: one subagent decompiles and writes a plain
  description of the behavior; a separate subagent, which never sees the decompiled output, builds from that
  description.
- **The workstation is a daily machine.** Ask the human before anything that touches host disks, partitions or LVM,
  binds or unbinds devices (VFIO), loads host kernel modules or changes their parameters (e.g. `kvm.ignore_msrs`,
  `apfs`, `nouveau`, `nvidia`), changes firmware/boot settings, or installs system-wide packages. Risky experiments run
  in VMs (driver work on the 3090 runs in a Linux VM with the card passed through); snapshot the VM first, using the
  method recorded for M2.
- **Engines stay behind the protocol.** Code in `guest/`, `host/` and `proto/` talks to any engine only through
  `proto/`; never link engine code (Stambha, QEMU) into it, so swapping the engine never touches the LSM layer.
- **No silent fallbacks.** A failure says what failed and stops. No speculative parameters, shims or scripts for cases
  nothing uses yet.

## Verifying low-level work

- Anything touching calling conventions, memory ordering, interrupts/locks, DMA, page tables, pointer authentication
  or on-disk formats is not done until it passes against a reference (native build, QEMU/Arm FVP, the original under
  Stambha, Apple's `fsck_apfs`, `fio --verify`) **and** the reasoning is written down.
- Use primary sources (VIRTIO spec, Intel SDM, Arm ARM, XNU source, Apple File System Reference) and cite the section
  in a comment next to the code that depends on it. If you cannot find a source for a fact, say so instead of guessing.
- Tests are deterministic: fixed inputs and stand-in commands; never sleeps, retries or longer timeouts to hide a race.

## Notes, decisions, commits

- After each working session, add or extend `docs/notebook/YYYY-MM-DD.md`: what was tried, exact commands, numbers
  (with the CPU/GPU/engine they were measured on), and the conclusion. Failed attempts are recorded too.
- Decisions go in `docs/decisions/NNNN-title.md`: context, options, choice, why.
- A change that makes `ROADMAP.md`, an `AGENTS.md` or a doc untrue updates it in the same commit. Tick goals in
  `ROADMAP.md` §7 only when their "Done when" is met.
- Put a rule or pitfall once, in the narrowest directory's `AGENTS.md`, with the reason it holds. Pair every new
  `AGENTS.md` with a one-line `CLAUDE.md` containing `@AGENTS.md`.
- Commits: `{type}({scope}): {description}` in English (`feat(kexts/virtio): match modern virtio-blk`); one task per
  commit. Messages must be readable by an outsider: **never** use roadmap shorthand (milestone, goal or decision IDs
  such as M2, G2, D0, S0); say what the thing is instead.
- When talking to the human, never use a roadmap ID on its own either: always say what it is (e.g. "M2 (macOS 26 VM)").
  They don't keep the roadmap open to cross-reference.
- Force-pushing `main` is allowed when needed, but **only after a local backup** of the current state (a `git bundle`
  of all refs, or a backup branch), and say where the backup is.
