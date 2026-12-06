# 0002 — D1: which virtio drivers we must write ourselves

Date: 2026-12-06. Status: decided.

## Context

LSM needs disk, network, a host↔guest channel and (later) file sharing inside the macOS 26 VM, and possibly in a VM
without QEMU or under engine 3. The virtio survey (lab notes `docs/notebook/2026-12-06.md`, "Virtio survey") read the
IOKit matching of the virtio drivers macOS 26.7.3 ships for x86-64 and booted the VM with each virtio device, one at a
time, legacy-only and modern-only where QEMU offers both.

## What macOS 26 ships (x86-64)

`AppleVirtIO.kext` (248.160.1): one PCI transport, `AppleVirtIOPCITransport`, matching vendor `0x1AF4` with any
device ID, and drivers matched by virtio device type: net 1, blk 2, console 3, entropy 4, balloon 5, 9P 9, input 18
(keyboard, mouse, trackpad), vsock 19, IOMMU 23, sound 25, fs 26. No virtio-gpu driver. Apple-specific devices
(`0x106B:0x1A0x`: storage, neural engine, biometrics, private vsock) are matched by separate kexts.

## Verdicts (QEMU 11.1 from reims-vgpu's tree, KVM, macOS 26.7.3)

| Device | Modern (virtio 1.x) | Legacy only | Tested beyond attaching |
|---|---|---|---|
| virtio-blk | supported | **broken**: kernel panic, divide error in `AppleVirtIOBlockStorageDevice::start` | raw I/O with `fio` (below) |
| virtio-net | supported | attaches but reads config 4 bytes off (MAC `00:4c:01:00:ff:ff` for `52:54:00:00:00:4c`) | DHCP lease on both |
| vsock | supported (`vhost-vsock-pci`) | — (modern-only device) | host `socat` ↔ guest `AF_VSOCK` echo works |
| virtio-fs | supported (`vhost-user-fs-pci`, `mount_virtiofs TAG DIR`) | — | mount + read work; writes failed with our unprivileged virtiofsd (host-side setup, open) |
| 9P | supported (`mount_9p TAG` → `/Volumes/TAG`) | — | read + write work |
| input (keyboard, tablet) | supported (drivers attach) | — | not exercised |
| console, entropy, balloon, sound | supported (drivers attach) | — | not exercised |
| virtio-gpu | **absent** | — | boots, no driver |

Transitional devices (QEMU's default) work: the driver takes the modern interface. The legacy failures look like one
transport bug: device config read at the wrong offset in the legacy layout.

Network volumes (virtio-fs, 9P) are under TCC: a process gets "Operation not permitted" until the user allows
"access files on a network volume" for its app (Terminal asked once; over SSH there is no prompt and it stays denied).

`fio` baseline, raw disks inside the guest (posixaio, direct, 4 GiB raw files with `cache=none,aio=io_uring` on the
host's ZFS; single runs; reads hit unwritten sparse files, so they mostly measure the transport):

| | AHCI | virtio-blk modern | virtio-blk transitional |
|---|---|---|---|
| 4k randread QD32 | 15.5k IOPS | 103k IOPS | 120k IOPS |
| 4k randwrite QD32 | 10.0k IOPS | 14.3k IOPS | 17.7k IOPS |
| 1M read QD8 | 5.4 GB/s | 4.6 GB/s | 4.6 GB/s |
| 1M write QD8 | 765 MB/s | 480 MB/s | 546 MB/s |

## Options

Per device: write our own driver, or use Apple's.

## Choice

**Write none for now.** blk, net, vsock, fs, 9P and input all have working Apple drivers on the modern interface,
which QEMU, Cloud Hypervisor and crosvm all offer. M5 (virtio kexts) stays gated: it opens only if engine 3 (D4) or a
VMM that offers legacy-only devices needs one. Our VMs give virtio devices modern-only or transitional, never legacy-only.

## Why

The drivers exist and work; writing kexts would cost weeks for nothing LSM needs. The one gap, virtio-gpu, doesn't
matter on engine 1, where reims-vgpu is the GPU (D5 covers GPU strategy without QEMU).

## Consequences for M4

- Channel: vsock works out of the box (guest `AF_VSOCK`, host `vhost-vsock`), so the agent↔bridge channel can use it
  instead of TCP on the user network.
- Files: virtio-fs or 9P instead of SMB/NFS. Both need the network-volume TCC grant for the app that touches them.
- The system disk can move from AHCI to virtio-blk (modern) for ~7× small random reads; large sequential writes were
  slower on virtio here (single runs, to repeat before switching).
