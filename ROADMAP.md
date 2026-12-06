# LSM — Linux Subsystem for macOS (working name)

Current macOS apps running as ordinary windows on a Linux desktop, on an x86 PC. This file is the plan: where we are
going, in what order, what "done" means for each step, and what we already know. `AGENTS.md` has the working rules.

> **Status:** S0 (repository setup), M2 (macOS 26 VM under QEMU, with Metal via reims) and M3 (virtio survey; D1:
> write no virtio drivers) done 2026-12-06. Current step: M4 (LSM v0); D6 and D7 decided, window spike done. *(Update this line whenever a milestone starts or finishes.)*

> Name note: "LSM" collides with the kernel's Linux Security Modules. Fine as a working name; rename before publishing.

---

## 1. The destination

LSM is a layer that shows macOS apps as individual Linux windows (with clipboard, files and app launching shared)
on top of an interchangeable **engine** that actually runs macOS. The engine changes over time; the LSM layer must not
care which one it is on:

| Engine | What runs | macOS version | Speed | Role |
|---|---|---|---|---|
| **1. macOS 26 VM** | x86_64 macOS Tahoe in KVM (QEMU; maybe our own Rust VMM later) | 26, frozen forever (last Intel release) | Near native | The product now |
| **2. Hosted Stambha** (option B) | Stambha's engine as a Linux process: real arm64 macOS, whole system translated to x86 | 27 and later | Slow today | Likely long-term destination |
| **3. Native-kernel hybrid** (option C) | x86 XNU built from source in our own VMM; arm64 apps translated; Apple's arm64e kexts statically recompiled | 27 and later | Fastest possible for current macOS | Only if D4 says go |

The work splits into **one product and one research track**:
- **Product: LSM on engine 1.** macOS 26 apps as Linux windows. Needs S0, M2, M3, M4 and nothing else. This is the
  critical path.
- **Research: the future engines.** M1, R1, M7, then the quests. Runs alongside the product, and its decisions (D1–D5)
  decide whether the gated milestones (M5, M6) and engine 3 happen at all.

```
             ┌──────────── LSM layer: guest agent + Linux window bridge + clipboard/files/launcher ────────────┐
             │                                  (engine-agnostic)                                              │
   Engine 1: macOS 26 VM             Engine 2: hosted Stambha (B)          Engine 3: native kernel (C)
   QEMU (→ own Rust VMM if D5)       Stambha engine as a Linux process      own Rust VMM + x86 XNU
                                                                            + virtio kexts
                                                                            + user-mode arm64→x86 translator
                                                                            + kext static recompiler
```

No time estimates: work in the order of §5 and §11, judge progress by the **Done when** conditions.

---

## 2. The lab

**Workstation (all main work):** Ryzen 9 5950X (16C/32T, Zen 3: AVX2, *no* AVX-512, no iGPU), 128 GB DDR4.

| GPU | Role |
|---|---|
| **RX 5700 XT** | Bound to the Linux host desktop (never passed through: Navi 10 has a VFIO reset bug). Also renders reims-vgpu for the macOS 26 VM via RADV/Vulkan (needs host Linux ≥ 7.2; the host runs 7.3 with ZFS 2.4.5). |
| **RTX 3090** | Passthrough card (`vfio-pci`, libvirt managed rebinding; NVIDIA resets cleanly). Used by the Stambha VM, and by Linux test VMs (Q7 N0). Later used directly from Linux by hosted Stambha. Takes turns with any host CUDA work. **Setting up its VFIO binding the first time is a host change: needs the human's OK.** |

Suggested RAM budget: host ~16 GB, macOS 26 VM 16 GB / 8 vCPU, Stambha VM 24 GB / 8 vCPU (when running), the rest for
builds (LLVM/Mesa/Linux/XNU builds love the 16 cores).

**No Mac, no ARM box.** Not needed. Stand-ins:
- ARM ground truth for translator tests: QEMU `-cpu max`; for edge cases (FP/NaN/FPCR) Arm's free FVP "AEM" reference
  model; a cloud ARM VM by the hour if ever needed (Graviton3+, Google Axion, Azure Cobalt have PAC; Ampere Altra —
  Hetzner CAX, Oracle A1 — does **not**; check `paca pacg` in `/proc/cpuinfo`).
- A real arm64 macOS to compare against: Stambha itself (macOS 27 with Apple's original kexts, translated).
- Xcode: inside the macOS 26 VM (can still build arm64e).

---

## 3. Ground rules (legal and safety)

- **No Apple binaries in the repo or any release** — no kexts, kernelcaches, disk images, trust caches, firmware, SMC
  OSK keys. Apple parts come from the user's own installs at runtime (xnulinux and Stambha both work this way). Running macOS on non-Apple hardware is the user's call under
  Apple's license; we don't interpret it.
- **Recompiled Apple code** (kext recompiler, Q4) is derived from Apple binaries: it is produced on the user's machine
  by a pipeline, never shipped.
- **Reverse engineering Apple binaries** (APFS, kexts, driver interfaces) is allowed when published sources and
  observed behavior run out, as a two-team clean room: one agent decompiles and writes a behavior description; a
  separate agent that never sees the decompiled output implements from that description. No code is copied directly.
- **Licenses of what we build on:** Stambha GPL-2.0-or-later; xnulinux APSL-2.0 (XNU side) / GPL-2.0-only (Linux side) /
  BSD-2-Clause-Patent (kexts from macOS-DroidVM); reims-vgpu GPL-2.0-or-later OR LGPL-3.0-or-later; WSM Apache-2.0;
  NVIDIA Open RM MIT/GPL dual (verify); NullMoth **PolyForm Noncommercial** (reimplement parts if needed; never paste its code into ours).
  Our own code: **GPL-2.0-or-later** (D0). The LSM layer still talks to engines only through `proto/` (architecture,
  not licensing).
- **The workstation is a daily machine.** Risky things happen in VMs. Anything that touches host disks, partitions,
  LVM, VFIO binding, host kernel modules **or their parameters** (`kvm.ignore_msrs`, `apfs`, `nouveau`, `nvidia`),
  firmware settings or system-wide packages needs an explicit human OK. Snapshot VMs before risky changes (method: M2).

---

## 4. Reference projects (read these first)

| Project | What it is | What we take from it |
|---|---|---|
| [AFK-surf/xnulinux](https://github.com/AFK-surf/xnulinux) | macOS 27 running inside arm64 Linux: XNU (xnu-12377.121.6 + 22 patches) loaded as a kernel module | Proof the idea works. Kext templates (`kexts/XnuDisk`, `XnuDisplay`, `XnuInput`, `XnuEthernet`, `XnuChan`). `scripts/kclink` (kernel collection linker; maps every Apple-kext→kernel pointer to a symbol). `scripts/apple-kc/keep.txt` (which Apple kexts macOS 27 needs) and `rebind.txt`. `kexts/free/corecrypto` (Mbed TLS corecrypto). `docs/free-kc.md` (PureDarwin route, no Apple bits). Its GPU stack (`gpu/xnu-cpu-metal`, `gpu/xnu-drm/darwin`, `gpu/venus`). Its `AGENTS.md` conventions. arm64-only: needs PAC, 4K pages, Linux at EL1. |
| [garvitsurana271/stambha](https://github.com/garvitsurana271/stambha) (fork of [tylertms/Stela](https://github.com/tylertms/Stela)) | Unmodified Apple-silicon macOS on x86 PCs, bare metal from USB; whole-system arm64→x86-64 translation; register-level Apple M2 (T8112) device models | Engine 2. `stela-boot` is a **UEFI program** (`stela.efi`) that installs its own page tables; `stela-linux` embeds Linux kernel code as a **driver runtime inside it** (checked Dec 2026: not a Linux kernel with the engine in userspace). `stela-compiler` (AOT arm64→x86-64, no interpreter fallback), `stela-engine` (system-mode execution; x86 mechanisms behind a `Host` trait; tests already run on Linux), `stela-runtime` (board mounting, restore, host I/O adapters), persistent translation store keyed by SHA-256 of code pages, software PAC (QARMA5), AMX on FMA3, HLE native `memmove`/`memset`/…, `stela-driver-gpu` (Metal device over Vulkan, NVK route). |
| [mxhm11cr/WSM](https://github.com/mxhm11cr/WSM) | "Windows Subsystem for macOS": x86 macOS Tahoe in QEMU+WHPX+OpenCore with per-app windows | The product shape (window streaming, app library, clipboard, drives). A **QEMU device set targeting Tahoe 26, including reims** (`src/wsm-core/src/vm_manager.cpp`). Its arm64 translation README is aspirational: the code labels arm64-only apps "Apple silicon only". |
| [steelbrain/reims-vgpu](https://github.com/steelbrain/reims-vgpu) + [qemu-reims-vgpu](https://github.com/steelbrain/qemu-reims-vgpu) | Paravirtual GPU: Metal in an x86 macOS guest, rendered via Vulkan on the host | GPU for engine 1. QEMU-only device today. Same author as metal2vulkan (used by xnulinux). |
| [NVIDIA/open-gpu-kernel-modules](https://github.com/NVIDIA/open-gpu-kernel-modules) ("Open RM") | NVIDIA's own open kernel driver, Turing+, GSP firmware required | Kernel base for Q7. `src/` is OS-agnostic, `kernel-open/` is the Linux layer; includes `nvidia-modeset`. |
| [nullmoth/nvidia-macos-driver](https://newreleases.io/project/github/nullmoth/nvidia-macos-driver/release/v3.0) | NVIDIA Metal driver for x86 macOS (Hackintosh) | Optional experiment only (tested on Sequoia 15.7, no Tahoe claim; needs ReBAR; PolyForm NC). |
| [linux-apfs/linux-apfs-rw](https://github.com/linux-apfs/linux-apfs-rw) + [eafer/apfsprogs](https://github.com/eafer/apfsprogs) | Linux APFS driver: read OK, write experimental ("may corrupt your container"), no encryption | Target of the APFS test harness (Q3). Contribute upstream, don't fork. |
| [apple-oss-distributions/xnu](https://github.com/apple-oss-distributions/xnu) | Apple's XNU source | Newest tag `xnu-12377.121.6` (macOS 26) still has `osfmk/i386` + `x86_64`. macOS 27 source not published yet. PowerPC code was removed in xnu-1699 (10.7, when Rosetta 1 died); expect x86 to go after Rosetta 2 (macOS 28/29). `bsd/kern/mach_loader.c` `load_rosetta` = model for loading a translator at exec. |
| [kholia/OSX-KVM](https://github.com/kholia/OSX-KVM), quickemu | x86 macOS on KVM | Engine 1 bootstrap; AMD host notes (Ryzen works). |
| RDP RemoteApp (RAIL) spec, [Xpra](https://github.com/Xpra-org/xpra) | Remote per-window app display | Prior art for M4's window model (popups, parents, focus, stacking). |
| [Apple File System Reference (PDF)](https://developer.apple.com/support/apple-file-system/Apple-File-System-Reference.pdf) | Official on-disk format | APFS ground truth. |

---

## 5. The plan

Each milestone lists **Done when**, what it **builds on** and what it **feeds**. Order of work: §11.

### Setup

#### S0. Repository
- Create the repository with this layout (§10), `ROADMAP.md`, `AGENTS.md`, `CLAUDE.md`.
- **D0: project license** for LSM's own code — **decided: GPL-2.0-or-later**
  (`docs/decisions/0001-project-license.md`). Code derived from other projects keeps their license.
- `.gitignore` for VM images and build output.
- **Done when:** repository on GitHub; D0 recorded.

### Product track (critical path)

#### M2. macOS 26 VM (engine 1, QEMU)
- Start from OSX-KVM or quickemu; port WSM's Tahoe device set to Linux/KVM:
  `q35`, `-cpu Skylake-Client-noTSX-IBRS,kvm=on,vendor=GenuineIntel,+invtsc,...` (vendor spoof needed on the AMD host),
  OVMF pflash + OpenCore disk, `ich9-ahci` + `ide-hd` disks, `qemu-xhci` + `usb-kbd` + `usb-tablet`,
  `virtio-net-pci`, serial log.
- **SMBIOS model:** Tahoe supports only a few Intel Macs; set one in OpenCore, e.g. `MacPro7,1` or `iMac20,1`
  (verify against Apple's Tahoe compatibility list).
- **SMC: OpenCore's VirtualSMC kext only.** Not `isa-applesmc`: it needs the OSK string, which must never be in the repo.
- **AMD host quirk:** OSX-KVM on AMD usually needs `kvm.ignore_msrs=1` (often with `report_ignored_msrs=0`). That is a
  host kernel module parameter → **ask the human first**.
- **Disk:** a raw base image with `cache=none,aio=io_uring` and an iothread. **Snapshot method (decide and record):**
  - default: a **qcow2 overlay on the raw base** for experiments (`qemu-img create -f qcow2 -b base.raw -F raw
    exp.qcow2`); discard or commit it; benchmarks run on the raw base;
  - or `cp --reflink` if the image lives on btrfs/XFS;
  - LVM thin snapshots touch host disks → human OK.
- **GPU:** reims-vgpu (`reims-graphics-pci`) rendering on the 5700 XT. WSM targets Tahoe with reims, so it should work,
  but check reims's guest-driver support for 26 first. **If reims doesn't work on Tahoe:** record M2 as "done without
  Metal" in the notebook and open a decision; never fall back silently.
- **Done when:** Tahoe desktop (with Metal via reims, or a recorded "without Metal" decision); SSH into it works; a
  snapshot taken with the recorded method.
- **Result (2026-12-06, done):** macOS 26.7.3 boots unattended to an auto-logged-in desktop (`vm/qemu/tahoe.sh run
  work`; SSH on host port 2222 ~30 s after start). SMBIOS `iMac19,1` (OSX-KVM's image) works. Metal 3 through reims on
  the 5700 XT (RADV), 1920×1080; reims's kexts go into our OpenCore image (`vm/qemu/opencore.sh`), its QEMU is built by
  `vm/reims/build.sh`. reims needs **host Linux ≥ 7.2** (older kernels map udmabuf pages wrong; reims refuses to
  start). Disks are `ide-hd` on AHCI, so no iothread. Snapshot method: `base.raw` is the read-only clean install, work
  happens on qcow2 overlays (`tahoe.sh overlay NAME`); roll back by deleting the overlay. Notes:
  `docs/notebook/2026-12-06.md`.
- **Feeds:** M3, M4, and everything tested inside the VM.

#### M3. Virtio survey (decides which drivers we must write)
1. **Read Tahoe's own virtio kexts** on the user's install (observing, allowed): find the kexts (presumably
   `AppleVirtIO*.kext` — unverified for x86) and read the `IOKitPersonalities` matching in their `Info.plist`
   (PCI device IDs, modern `0x104x` vs legacy `0x100x`). Answers in one step: virtio-blk, virtio-net, **vsock**,
   **virtio-fs**, virtio-input, virtio-gpu.
2. Then test what the plists suggest: `-device virtio-blk-pci,drive=X,disable-legacy=on,disable-modern=off`, the same
   for `virtio-net-pci`, and vsock/virtio-fs if present.
3. `fio` numbers: AHCI vs virtio-blk (transitional) vs virtio-blk (modern, if it works).
- **Done when:** a written verdict per device type (supported modern / legacy only / absent) plus the `fio` baseline.
- **Feeds:** D1, M4 (channel and file-sharing choices).

#### M4. LSM v0: guest agent + Linux window bridge
**Before any code: write the window-model design as a decision (D6)**, covering everything below.

Architecture (do not compromise):
- **Guest agent is a universal binary** (x86_64 + arm64), Swift or Objective-C. The arm64 slice can be built in the
  macOS 26 VM but **is not "working" until it has run** under M1/Q1.
- **Capture and input happen inside the guest:** ScreenCaptureKit capture of the whole guest display, cut into windows
  (a single-window `SCStream` makes macOS 26 draw its sharing indicator over the window's buttons; covered parts come
  from one-shot window snapshots; use `SCStreamFrameInfo` dirty rectangles — full 1080p60 BGRA is ~500 MB/s), `CGEvent` injection,
  `NSWorkspace`/`open` to launch apps, `NSPasteboard` (`changeCount` polling) for clipboard.
- **Protocol (`proto/`): a written spec plus golden byte fixtures** that both the Swift side and the Rust side test
  against (D7: hand-written vs schema-generated encoding). Versioned, length-prefixed, carried over TCP now and vsock
  later if M3 finds a driver.
- Linux side in Rust: Wayland (e.g. smithay-client-toolkit + wgpu/softbuffer), clipboard via the data-device protocol,
  `.desktop` files to launch macOS apps.

The window model (the hard part):
- **Menus.** macOS menus live in the global menu bar, not in windows. Choose (D6): stream the menu bar as its own strip,
  or read menus via the Accessibility API and rebuild them natively. Shapes the protocol, so decide first.
- **Roles and parents.** Popups, context menus, tooltips and sheets are separate windows in macOS. Every window message
  carries a role/level and a parent link; Wayland side maps them to `xdg_popup` (menus, tooltips) or `xdg_toplevel` with
  a parent (dialogs, sheets). Otherwise they appear in random places.
- **Focus and stacking.** `CGEvent` mouse events hit whatever is topmost *in the guest*. ScreenCaptureKit may capture
  covered windows (unverified), so this only shows up when clicking. The agent raises and activates the target before
  injecting; focus syncs both ways.
- **Keyboard.** Linux keycode → macOS virtual keycode table, a Cmd/Ctrl policy, and an input-method (IME) plan — its own
  subsection of D6.
- **HiDPI.** Match the guest's display scale to each Linux output's scale.
- **TCC.** Screen Recording and Accessibility grants are tied to the code signature: sign the agent with **one stable
  self-signed certificate** from day one (ad-hoc signing resets the grants each build). Check whether Tahoe still
  re-prompts periodically for screen capture (Sequoia added this). Auto-login so nothing waits at the login window.
- **Security.** The agent sees the screen and injects input: bind it to the host-only network and require a shared
  secret, from v0.
- File sharing: virtio-fs or 9P (M3 found both; `docs/decisions/0002-virtio-drivers.md`); both need the TCC
  network-volume grant. Channel: vsock works out of the box.
- Order: (1) one window visible, (2) input with focus sync, (3) clipboard, (4) launcher + several windows with
  popups/dialogs placed right, (5) menus, (6) files.
- **Done when:** TextEdit as its own Linux window — typing, clipboard both ways, its Format menu usable, its Save sheet
  attached to it.
- **Builds on:** M2, M3. **Feeds:** every engine.

### Research track (alongside the product)

#### M1. Stambha boots macOS 27 on the workstation
- Build: `cargo xtask dist` (needs Rust, git, Python ≥ 3.10, LLVM 21–23 with Clang, LLD and libclang; the first build
  fetches and compiles Linux, Mesa and LLVM — long). Output: `target/release/stela`.
- **First try a VM** (unsupported by the project — an experiment): KVM + OVMF (Secure Boot off), AHCI SATA disk with
  ≥ 60 GB, emulated Intel NIC (e1000e), `-cpu host` (so AVX2/FMA3 are visible), RTX 3090 via VFIO (human OK if its VFIO
  binding isn't set up yet), serial log to a file. Plug the 3090's output into a second monitor input.
- If the VM route fails, bare metal from a **spare disk** (human OK; its installer uses only unallocated space, but
  never the daily disk).
- Try its speed knobs: `--hle`, `--amx-native`; note what `--profile` produces.
- **Done when:** macOS 27 desktop reached with boot and app-launch times in the notebook — **or** the VM attempt's
  failure recorded with the exact error and the last serial-log lines, before moving to bare metal.
- **Feeds:** M7, Q1, Q3, Q4.

#### R1. Read Stambha's source; talk to its maintainer
- Map how the pieces fit: `stela-boot` (UEFI program), `stela-linux` (Linux kernel code as an embedded driver
  runtime), `stela-runtime` (host I/O adapters), `stela-engine`'s `Host` trait and its Linux test hosts, `xtask`.
- Answer: what exactly would a hosted mode replace? (Firmware services, page tables, device drivers, console, display.)
  How much of `stela-engine` assumes it owns the machine?
- Contact the maintainer (Discord): is a hosted mode welcome upstream?
- **Done when:** a written map and a "hosted mode: what changes" estimate in `docs/decisions/`.
- **Feeds:** Q1, D3/D4 context.

#### M7. The deciding measurement: where does Stambha spend time?
- **Before measuring, record the threshold (pre-registration).** Making the kernel native while app code stays as slow
  gives at most `1 / (1 − kernel share)` overall speed-up (Amdahl). Rule (chosen 2026-12-06): engine 3 is only worth
  considering if kernel + memory-check time is **≥ 40%** on the chosen workloads (≥ 1.67× ceiling, which ignores the
  native kernel's own cost and the remaining PAC work). Do not change the number after seeing results.
- `--profile` attributes host samples to guest code blocks; `xtask` has a `symbolize` command. Categories: guest kernel
  (EL1), apps (EL0), pointer authentication (QARMA5), memory-access checks, device models, translation, **GPU, I/O and
  idle/waiting** (or idle-desktop numbers mislead).
- Workloads: cold boot, Safari page loads, an Xcode build, idle desktop, a Terminal compile loop.
- Floor/ceiling experiment: the same Linux programs (7-zip, dav1d, a JS engine in interpreter mode) native x86_64 vs
  arm64 under `qemu-user`.
- **Decision rules:** PAC dominates → cheap-PAC mode for a hosted fork (guest loses PAC security). Kernel + memory checks
  over the threshold → input to D4. App code dominates → translator speed work, useful to B and C.
- **Done when:** a one-page report in `docs/decisions/` with numbers, the pre-registered threshold and D3.

### Gated milestones (only when a decision calls for them)

#### M5. Virtio kexts — gated on D1 (and D4 for engine 3)
- Write only the drivers M3 found missing **and** something needs: block/net for a non-QEMU VMM (D5) or engine 3 (D4);
  vsock if M3 found none and the LSM channel wants it.
- **virtio-blk:**
  1. Match PCI vendor `0x1AF4`, device `0x1042` (modern block).
  2. Modern transport: walk PCI capabilities for common cfg / notify / ISR / device cfg; map from BARs.
  3. Split virtqueue in DMA memory (`IOBufferMemoryDescriptor`); `IODMACommand` for scatter-gather into descriptor
     chains.
  4. MSI-X via `IOInterruptEventSource`.
  5. Subclass `IOBlockStorageDevice`: async read/write, block size, capacity, flush (`VIRTIO_BLK_F_FLUSH`), unmap
     (`VIRTIO_BLK_F_DISCARD`). **Report the medium as Solid State** so APFS issues TRIM.
  6. Later: multiqueue (`VIRTIO_BLK_F_MQ`).
- Boot path: OVMF's own virtio-blk driver → OpenCore + `boot.efi` read the disk → **OpenCore injects our kext** → macOS
  mounts root through it.
- **virtio-input:** decide kext vs **HIDDriverKit** (user-space, needs developer mode). Kexts transfer to engine 3;
  DriverKit may not. Record the choice.
- References: OASIS VIRTIO spec (primary), FreeBSD `virtio_blk` + modern PCI transport (BSD-licensed), xnulinux
  `kexts/XnuDisk`, pmj/virtio-net-osx (license unknown — read only). Verify with `fio --verify` and `fsck_apfs`.
- **Done when:** each written driver passes its device's tests in the VM; virtio-blk boots root and beats AHCI in `fio`.

#### M6. Engine 1 without QEMU — gated on D5
- Honest goal: **"macOS 26 boots on our VMM"** — without GPU acceleration unless D5 chose a GPU route. Without a GPU,
  Tahoe renders in software: a step back from QEMU + reims for daily use.
- Candidates: **Cloud Hypervisor** (UEFI via edk2 `OvmfPkg/CloudHv` — confirmed; VFIO; virtio-blk/net/vsock; **no USB, no
  display device**) or **crosvm** (virtio-gpu/input/snd, xHCI for real-USB passthrough; UEFI — verify), or our own on
  rust-vmm crates.
- Gaps: disk (M3/M5); CPU vendor patch (`GenuineIntel` on AMD); no USB → **OpenCore must boot automatically** (no boot
  menu keyboard) and input comes from virtio-input (M5) or the agent after login; NVRAM persistence; the ACPI tables
  macOS and OpenCore expect; display per D5.
- **Done when:** LSM v0 runs unchanged on macOS 26 booted by our VMM, with the GPU state stated in the goal text.
- **Builds on:** M4, M5, D5. **Feeds:** engine 3.

### Quests (pick by decisions and by what's fun)

#### Q1. Hosted Stambha (engine 2) → LSM v2 — first quest after R1
- Starts from R1's map. Steps: (1) the engine on Linux using its existing test hosts (`Host` trait;
  `tests/support/store_host.rs`); (2) Linux backends for `stela-runtime`'s host I/O adapters in place of the UEFI
  program and its embedded Linux driver runtime: console on stdio, disk as a file, framebuffer into a Wayland window,
  then input; (3) GPU through Linux's own DRM/Vulkan (the 3090; maybe the 5700 XT via RADV — untested); (4) the M4 agent's
  arm64 slice, over `proto/` only (no engine code linked into LSM).
- **Done when:** macOS 27 apps as Linux windows via LSM, running as a plain Linux process. **The realistic destination.**

#### Q2. User-mode translator spike (input to D4)
- A user-mode output profile for `stela-compiler` (GPL-2.0-or-later): guest addresses accessed directly, `svc` → exit
  to a syscall shim. Run **arm64 Linux programs on x86 Linux** first — no XNU needed. Benchmark vs `qemu-user` and native.
- **JIT:** Stambha is ahead-of-time only, but JITs (JavaScriptCore, etc.) write code at runtime. Define how newly written
  or modified code pages are detected (W^X transitions, `MAP_JIT`, icache-flush calls) and translated; check how Stambha's
  page-hash-keyed store already handles it (unverified). Include a JIT test (e.g. a JS engine with its JIT enabled).
- **Done when:** 7-zip, dav1d and the JIT test run correctly; speed recorded against M7's floor/ceiling.

#### Q3. APFS test harness (independent; high value to the world)
- Apple's APFS + `fsck_apfs` (Stambha's macOS 27; the 26 VM's Tahoe APFS) judge linux-apfs-rw's writes: differential
  tests, Apple `fsck_apfs` on every image Linux writes, crash-consistency (stop either side mid-write, check the other
  mounts it), fuzzing (compression, snapshots, sealed volume hash tree).
- **The Linux side runs in a VM** (loading `apfs` on the workstation would be a host kernel module; a VM also makes
  crash tests safe). Images move between VMs as **attached disks**, never shared mounts. Never mount one APFS container
  read-write from two kernels at once.
- **Done when:** a harness contributed to linux-apfs-rw that found or confirmed real bugs.

#### Q4. Kext static recompiler (arm64e → x86_64) (input to D4)
- **First: a layout comparison of every shared type.** Build XNU's kernel types for both architectures from source
  and compare sizes/offsets of everything kexts embed or touch (e.g. lock types such as `lck_mtx_t`, which may differ in
  size between arm64 and x86 — unverified for these versions). A wrong size corrupts memory silently.
- **IOKit vtable slot maps** for both architectures, generated from source (`#ifdef`-ed members, reserved slots), and
  compared.
- **Page size:** arm64 macOS uses 16K pages, x86 4K. Constants compiled into kexts break (xnulinux's AMFI `PAGE_SHIFT`
  rebind is one example; expect more).
- Start on **open-source** kexts built for both architectures (`pthread`, `hfs`): lift the arm64e build, compare with the
  native x86_64 build.
- Integration map: xnulinux's `kclink` resolves every kext→kernel pointer to a symbol; signatures from XNU source
  (clang AST → generated thunks).
- Calls kext→kernel: a generic thunk covers most (x0–x5 → rdi, rsi, rdx, rcx, r8, r9; v0–v7 → xmm0–7; returns x0/x1 →
  rax/rdx). Real prototypes for 7–8 integer args, by-value structs, and **varargs — Apple's arm64 ABI passes all variadic
  arguments on the stack**, unlike standard AAPCS64.
- Calls kernel→kext: every code pointer stored in data via the chained fixups (vtables, MAC policy ops, VNOP tables,
  IOCommandGate actions, `thread_call`, sysctl handlers) plus `ADRP`/`ADD` materialisations → x86-convention entry points.
- Rewrite inlined arch code (TPIDR_EL1, DAIF, per-CPU/preemption counters, inlined lock fast paths, `kalloc_type`,
  CNTVCT ticks vs x86 ns). Strip PAC. Barriers → nothing/`mfence`.
- Then the closed kexts from xnulinux's `keep.txt` (APFS, IOSurface, IOMobileGraphicsFamily/IOAVFamily,
  AppleVPKeyStore/AppleVPCredentialManager, DiskImages), compared against the originals under Stambha.
- Runs on the user's machine from their own kernelcache; nothing derived from Apple binaries is distributed.

#### Q5. Engine 3 integration — only after D4 says go
1. x86_64 XNU (`xnu-12377.121.6`) in our Rust VMM with our virtio kexts and a minimal platform expert, booting
   PureDarwin's x86_64 userland.
2. arm64 personality in the x86 kernel: arm64 syscall ABI (`x16`, `svc #0x80`), arm64 thread/exception/signal state,
   arm64 commpage and shared-region addresses, per-process PAC keys for the translator, `hw.cputype` = arm64; load the
   Q2 translator at exec (mirror `load_rosetta`).
3. **Milestone:** PureDarwin's arm64 `zsh` on x86 XNU.
4. macOS 27 command-line userland with stubs/open-source families/recompiled kexts (HFS+ root first), then the desktop.
- **Deciding risks (inputs to D4):** *version skew* — macOS 27+ userland on a kernel built from macOS 26 source (system
  calls, Mach traps, kernel interfaces, sandbox and AMFI expectations change between versions); and if Apple's 27 XNU
  source drops x86, **forward-porting x86 support ourselves every release, permanently**.

#### Q6. Make Stambha faster (contribute upstream)
- Driven by M7's profile: cheap PAC mode, more HLE routines (`objc_msgSend`, `memcpy` family), AVX-512 paths for newer
  CPUs. Everything learned transfers to Q2/Q5.

#### Q7. FOSS NVIDIA Metal driver for x86 macOS — stretch quest (must not pull effort from M4)
- **N(-1) first: check the x86 Metal driver interface.** xnulinux's plugin targets arm64's IOGPU (`IOGPUMetalDevice`);
  Intel-era GPU bundles on Tahoe may use a different interface. If it's not workable, stop here and record why.
- Pieces (checked Dec 2026):
  - **Kernel: NVIDIA's Open RM** (MIT/GPL dual — verify `COPYING`). Production-quality, Turing+, GSP firmware from the
    *exactly matching* NVIDIA release (user-provided, never in the repo). `src/` OS-agnostic, `kernel-open/` Linux layer;
    includes `nvidia-modeset` for display. Not the nouveau kernel driver.
  - **Userspace: NVK** (Mesa, MIT), the only open NVIDIA Vulkan driver; trails NVIDIA's driver (Phoronix, Mar 2026: about
    half in Superposition, about a quarter in yquake2 at 5K, near parity in some older games). Needs an Open RM backend
    (check whether NVK has an internal kernel-backend layer — unverified).
  - **Watch, don't build on: Nova** (Rust, upstream Linux, GPL-2.0): planned to replace Open RM upstream and nouveau for
    Turing+; as of Oct 2026 only boots the GSP.
```
Metal API → Metal plugin (xnulinux gpu/xnu-cpu-metal pattern; AdrenoMetal shim, BSD)
          → metal2vulkan (GPL-2.0-or-later) → Vulkan loader
          → NVK built for Darwin, with an Open RM backend  (as xnulinux gpu/venus/build-darwin.sh builds Venus)
          → IOKit user client                              (xnulinux gpu/xnu-drm/darwin pattern, MIT)
          → NEW kext: Open RM's src/ core + a macOS OS layer (GSP, memory, channels) + nvidia-modeset as an IOFramebuffer
```
- Read Stambha's `crates/stela-driver-gpu` for understanding (GPL; keep our kext's code licence-clean).
- Steps:
  - **N0** Linux baseline **in a Linux VM with the 3090 passed through** (never load `nvidia`/`nouveau` on the host):
    Open RM with NVIDIA's userspace, and nouveau + NVK; vkcube and a Vulkan CTS subset; RM/GSP call traces.
  - **N1** Kext with Open RM's `src/` and our macOS OS layer: matches `10de:2204` (RTX 3090 / GA102), maps BARs, boots the
    GSP, logs chip info.
  - **N2** `nvidia-modeset` behind an `IOFramebuffer`; desktop at native resolution, no acceleration.
  - **N3** Memory, channels, fences through RM; NVK on Darwin runs a compute shader correctly (adapt xnulinux's
    `gpu/venus/test/compute.c`).
  - **N4** Metal plugin on NVK: Metal compute test, then WindowServer compositing (IOSurface import/export).
- If it works, it is one D5 option: GPU for engine 1 without QEMU (VFIO works in Cloud Hypervisor).

#### M-opt. xnulinux under QEMU emulation (optional; first to drop)
- `qemu-system-aarch64 -M virt -cpu max,pauth-impdef=on`, Linux guest at EL1 with 4K pages, then the PureDarwin route
  (`docs/free-kc.md`). Expect a crawl; the console is realistic.
- **Done when:** PureDarwin's zsh prompt from hosted XNU.

---

## 6. Decision points

| ID | Question | Decided by | Options |
|---|---|---|---|
| D0 | License for LSM's own code | S0 | **Decided: GPL-2.0-or-later** (0001) |
| D1 | Which virtio drivers must we write ourselves? | M3 | Per device: none / blk / net / input / vsock / fs. **Decided: none** (`0002`) |
| D2 | Which Rust VMM (if D5 leaves QEMU)? | M6 spike | Cloud Hypervisor / crosvm / own on rust-vmm |
| D3 | Where does translated macOS lose time? | M7 | PAC / kernel+memory checks / app code / GPU / I/O |
| D4 | Go for engine 3? | D3 (vs the pre-registered threshold) + Q2 + Q4 + Q5 risks | Go / no-go |
| D5 | GPU strategy for engine 1 without QEMU | After M4 | Stay on QEMU+reims / port reims device / Q7 / no acceleration |
| D6 | Window model (menus, roles/parents, focus, keyboard/IME, HiDPI) | Before M4 code | e.g. menu strip vs Accessibility-rebuilt menus. **Decided:** AX-rebuilt menus, Ctrl→Cmd, raise before input (`0003`) |
| D7 | Protocol encoding | Before M4 code | Hand-written spec / schema-generated. **Decided:** hand-written framing + pixels, protobuf control (`0004`) |

Record every decision as a short file in `docs/decisions/NNNN-title.md` (context, options, choice, why).

---

## 7. Goals checklist

- [x] **G0** Repository on GitHub and D0. *(S0)*
- [x] **G1** macOS 26 VM: Tahoe desktop, SSH, recorded snapshot method, Metal via reims or a recorded no-Metal decision. *(M2)*
- [x] **G2** Virtio survey verdicts + `fio` baseline → D1. *(M3)*
- [ ] **G3** D6 and D7 written. *(M4)*
- [ ] **G4** One macOS window as a Linux window, with input and focus sync. *(M4)*
- [ ] **G5** LSM v0: TextEdit with typing, clipboard, menus and an attached Save sheet; launcher; files. *(M4)*
- [ ] **G6** Stambha boots macOS 27 (VM or spare disk), or the failure recorded. *(M1)*
- [ ] **G7** Stambha source map + hosted-mode estimate; maintainer contacted. *(R1)*
- [ ] **G8** Profiling report with pre-registered threshold → D3. *(M7)*
- [ ] **G9** Stambha engine runs as a Linux process to a console. *(Q1)*
- [ ] **G10** macOS 27 apps as Linux windows via LSM → **LSM v2**. *(Q1)*
- [ ] Gated: **G11** needed virtio kexts pass *(M5)*; **G12** macOS 26 on our VMM, GPU state stated *(M6)*.
- [ ] Stretch: **G13** arm64 Linux programs incl. JIT test on our translator *(Q2)*; **G14** APFS harness upstream *(Q3)*;
  **G15** shared-type layout report + an open-source kext recompiled and passing *(Q4)*; **G16** arm64 `zsh` on x86 XNU
  *(Q5)*; **G17** macOS 26 desktop on the 3090 via our FOSS stack *(Q7)*.

---

## 8. Tips

**Working with AI agents**
- AI writes plausible-but-wrong low-level code. Every milestone has something real to check against — native runs,
  QEMU/FVP, the original kexts under Stambha, `fsck_apfs`, a native build of the same source, golden protocol fixtures.
  Nothing ABI-, memory-order-, interrupt- or page-table-related is "done" until it passes against that reference **and**
  a human can explain it.
- Feed primary sources, not memory: VIRTIO spec, Intel SDM, Arm ARM / Arm's machine-readable A64 spec, XNU source, APFS
  Reference. Cite the section in code comments.
- Keep `AGENTS.md` rules short and true; put a pitfall once, in the narrowest directory's `AGENTS.md`, with *why*.
- Lab notebook (`docs/notebook/YYYY-MM-DD.md`): what was tried, exact commands, numbers, conclusion.
- Small reviewable steps; one task → one commit; deterministic tests.

**Testing reality**
- Linux CI covers `proto/` and `host/`. The guest agent and kexts can only be tested inside the VM. Golden protocol
  fixtures let the two sides be developed and tested independently.

**Debugging**
- Serial console logs for every VM, always on. QEMU's gdbstub (`-s`) for early boot. Apple's Kernel Debug Kit for the
  matching x86 macOS build for kext symbols (check availability for Tahoe).
- Snapshot before every risky change; panics are cheap in a VM. Keep full panic logs + kext load addresses.

**Performance work**
- Measure first, every time (`fio`, `--profile`, `perf`). Baseline before changing anything.
- No AVX-512 on the 5950X: translation numbers understate newer CPUs. Note the CPU next to every number.
- Reference points (translated vs native): Rosetta 2 ≈ 78% (Geekbench) / 71% (7-zip); Box64 ≈ 53% (7-zip); FEX ≈ 26%;
  QEMU user ≈ 16% (7-zip) / 5–6% (dav1d); GPU-bound under Box64 ≈ 98%.

**Momentum**
- One visible win per weekend. If something stalls two weekends in a row, switch to the other track.
- Share progress (Stambha and WSM Discords, a devlog).

---

## 9. Open questions to verify (don't assume)

Engine 1 / product:
- ~~Does reims's guest driver support Tahoe 26? (M2)~~ Yes: macOS 26.4 and later, Metal 3 on 26.7.3 (2026-12-06).
- Which SMBIOS models does Tahoe accept; which works best in a VM? (M2) `iMac19,1` works; others untested.
- ~~What do Tahoe's own virtio kexts match?~~ All common types on the modern interface; legacy blk panics, legacy
  net misreads its config; no virtio-gpu (`docs/decisions/0002-virtio-drivers.md`).
- virtio-fs writes from macOS: failed with an unprivileged virtiofsd (EPERM, then EINVAL on Mkdir with a user
  namespace). Which host setup makes them work? (M4)
- Does ScreenCaptureKit capture covered windows, and work well with reims / a plain framebuffer? (M4)
- Does Tahoe still periodically re-prompt for screen capture permission? (M4)
- crosvm UEFI boot on x86 with OVMF? (M6)

Research:
- Does Stambha boot in a KVM VM with a passed-through 3090? (M1)
- How much of `stela-engine`/`stela-runtime` assumes it owns the machine? (R1)
- Can the hosted Stambha GPU path use the 5700 XT (RADV) or only NVIDIA? (Q1)
- How does Stambha handle runtime-generated (JIT) code pages? (Q2)
- Which share of Stambha's time is PAC vs kernel vs app code vs GPU/I/O? (M7)
- Do lock types and other shared kernel types differ in size between arm64 and x86 XNU 12377? (Q4)
- How likely is it that macOS 27's XNU source drops x86? (Q5/D4)
- Does xnulinux run under QEMU TCG with `pauth-impdef=on`? (M-opt)
- Q7: the x86 Metal driver interface; Open RM's exact license and OS assumptions in `src/`; whether NVK has a
  kernel-backend layer; NVK on Ampere completeness for metal2vulkan.

---

## 10. Repository layout

```
lsm/
  ROADMAP.md  AGENTS.md  CLAUDE.md  .gitignore
  docs/notebook/          dated lab notes
  docs/decisions/         one file per decision (D0–D7 and later)
  proto/                  protocol spec + golden byte fixtures (+ lsm.proto for control messages)
  guest/agent/            macOS agent, SwiftPM (universal x86_64+arm64, stable self-signed cert)
  guest/spike/            throwaway probes that answered design questions
  host/lsm-proto/         Rust codec for proto/ (Cargo workspace in host/, build env host/shell.nix)
  host/lsm-bridge/        Linux side: windows, input, clipboard, launcher (Rust)
  kexts/virtio/           only the drivers D1 says we need
  vm/qemu/                engine 1 scripts (QEMU)
  vm/reims/               build of reims-vgpu's library and QEMU (Nix shell)
  vm/vmm/                 Rust VMM (only if D5)
  bench/                  fio jobs, workloads, result files
  upstream/<name>/        upstream projects as Git submodules pinned to a commit
```

---

## 11. Order of work

1. **S0:** repository, D0, status line.
2. **M2 → M3** (product). **R1** (read Stambha) in parallel.
3. **M4**, starting with D6/D7 written before any code.
4. **M1 → M7** alongside M4 (research) → D3.
5. **M5 / M6** only as D1, D4 and D5 call for them.
6. Quests: **Q1** first (probably the real destination), **Q3** any time (independent, high value). **Q2** and **Q4**
   only feed D4. **Q5** only after D4. **Q6** driven by M7. **Q7** is a stretch goal. **M-opt** is the first to drop.
