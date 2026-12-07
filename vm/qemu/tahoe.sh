#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# macOS 26 (Tahoe) VM under QEMU/KVM: engine 1 of the roadmap.
#
# Usage:
#   tahoe.sh create            create the raw base disk and a writable copy of the UEFI variables
#   tahoe.sh install           boot the base disk with the Tahoe recovery image attached
#   tahoe.sh run [overlay] [-- QEMU args]
#                              boot the base disk, or a qcow2 overlay on top of it (see `overlay`), with extra devices
#   tahoe.sh overlay <name>    create <name>.qcow2 on top of the base disk (experiments; delete it to roll back)
#
# Files live in $VM_DIR (default ~/vms/rootstock); the recovery image is expected at $VM_DIR/install/BaseSystem.img
# (downloaded with upstream/OSX-KVM/fetch-macOS-v2.py, verified against its chunklist, converted with dmg2img).
#
# Control while running: QMP socket $VM_DIR/qmp.sock (see qmp.sh), VNC on 127.0.0.1:5901, serial log
# $VM_DIR/serial.log, SSH forwarded from host port 2222.
#
# Graphics (GRAPHICS=...):
#   svga   QEMU's vmware-svga, no acceleration, the system qemu-system-x86_64.
#   reims  reims-vgpu's reims-graphics-pci, Metal on a host GPU through Vulkan (default); runs the QEMU that
#          vm/reims/build.sh builds. GPU=vendor:device (hex, as lspci -nn) picks the host GPU; default 1002:731f,
#          the Radeon RX 5700 XT. The device is headless here (REIMS_VGPU_WINDOW=0): VNC and QMP screendump show it.
#          RESOLUTION=WxH is the mode its displays offer the guest (reims-graphics-pci's resolution property; width a
#          multiple of 16, height even; default 1920x1080). LSM wants room for several windows maximized on the
#          host's largest monitor (docs/decisions/0003-window-model.md, section 2), e.g. 5120x2880 for 2560x1440.
#
# The device set follows upstream/OSX-KVM/OpenCore-Boot.sh (its "Support for macOS Tahoe" commit), with these
# deliberate differences:
#   - no isa-applesmc: OpenCore's VirtualSMC.kext provides the SMC, so no OSK key is needed anywhere;
#   - raw base disk with cache=none,aio=io_uring (ROADMAP.md, macOS 26 VM), qcow2 overlays for snapshots;
#   - no sound device; QMP + VNC instead of a local window;
#   - OpenCore image patched by opencore.sh (boots macOS without stopping in the picker).

set -euo pipefail

VM_DIR=${VM_DIR:-$HOME/vms/rootstock}
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
OSX_KVM=$REPO/upstream/OSX-KVM

BASE=$VM_DIR/base.raw
BASE_SIZE=256G
VARS=$VM_DIR/OVMF_VARS.fd
INSTALL_IMG=$VM_DIR/install/BaseSystem.img

RAM=16G   # ROADMAP.md §2 RAM budget: macOS 26 VM 16 GB / 8 vCPU
SMP=(-smp 8,sockets=1,cores=8,threads=1)

GRAPHICS=${GRAPHICS:-reims}
GPU=${GPU:-1002:731f}
RESOLUTION=${RESOLUTION:-1920x1080}
REIMS=$REPO/upstream/reims-vgpu

die() {
	echo "tahoe.sh: $*" >&2
	exit 1
}

need() {
	[[ -e $1 ]] || die "missing $1${2:+ ($2)}"
}

boot() {
	local disk=$1 disk_format=$2
	shift 2
	need "$OSX_KVM/OVMF_CODE_4M.fd" "run: git submodule update --init upstream/OSX-KVM"
	need "$VM_DIR/OpenCore.qcow2" "run: vm/qemu/opencore.sh"
	need "$VARS" "run: tahoe.sh create"
	need "$disk"
	[[ -e $VM_DIR/qmp.sock ]] && die "$VM_DIR/qmp.sock exists: is the VM already running? (remove it if not)"

	local disk_opts=cache=none,aio=io_uring
	local qemu=qemu-system-x86_64 machine=q35 gfx
	case $GRAPHICS in
	svga)
		gfx=(-device vmware-svga)
		;;
	reims)
		# What reims-ctl gives a VM on this device (upstream/reims-vgpu/crates/reims-ctl/src/qemu.rs, module doc):
		# guest RAM a shared memfd the library maps (required on Linux), allocated up front so no RAM fault stalls a
		# vCPU; 1 GiB of RAM below 4 GiB, leaving room for the device's 1 GiB BAR 2 (with more, the guest kext finds
		# no region); the option ROM the device has no default for; four displays, the first plugged in
		# (connected is a bit mask).
		qemu=$REIMS/build/qemu/qemu-system-x86_64
		need "$qemu" "run: vm/reims/build.sh"
		[[ $GPU =~ ^[0-9a-f]{4}:[0-9a-f]{4}$ ]] || die "GPU must be vendor:device in lowercase hex, not $GPU"
		[[ $RESOLUTION =~ ^[0-9]+x[0-9]+$ ]] || die "RESOLUTION must be <width>x<height>, not $RESOLUTION"
		machine=q35,memory-backend=ram,max-ram-below-4g=1G,dump-guest-core=off
		gfx=(
			# QEMU's data files (VNC's keymaps among them) are only generated at install, which reims-vgpu's
			# make qemu skips; the source tree has the same files, and -L adds it to QEMU's search path.
			-L "$REIMS/vendor/qemu/pc-bios"
			-object memory-backend-memfd,id=ram,size="$RAM",share=on,prealloc=on,prealloc-threads=8
			-vga none
			-device reims-graphics-pci,id=gfx,bus=pcie.0,addr=0x4,romfile="$REIMS/firmware/prebuilt/ReimsGraphics.rom",displays=4,connected=1,resolution=$RESOLUTION
		)
		# The host GPU, as reims-ctl names it (upstream/reims-vgpu/crates/reims-ctl/src/gpu.rs): Mesa's
		# device-select layer and the Vulkan loader each list it first, and the library opens the first.
		export MESA_VK_DEVICE_SELECT=$GPU VK_LOADER_DEVICE_SELECT=0x${GPU/:/:0x} REIMS_VGPU_WINDOW=0
		# The library dlopens the Vulkan loader; vm/reims/shell.nix holds its path.
		LD_LIBRARY_PATH=$(nix eval --raw --impure --file "$REPO/vm/reims/shell.nix" LD_LIBRARY_PATH) \
			|| die "cannot read LD_LIBRARY_PATH from vm/reims/shell.nix"
		export LD_LIBRARY_PATH
		;;
	*) die "GRAPHICS must be svga or reims, not $GRAPHICS" ;;
	esac
	local args=(
		-name rootstock-tahoe
		-enable-kvm -m "$RAM" "${SMP[@]}"
		# From OSX-KVM's Tahoe line. vendor=GenuineIntel because macOS only runs on Intel CPUs and this is an AMD host;
		# -pcid because KVM on this Zen 3 host does not offer PCID (QEMU warns otherwise).
		-cpu Skylake-Client,-hle,-rtm,-pcid,kvm=on,vendor=GenuineIntel,+invtsc,vmware-cpuid-freq=on,+ssse3,+sse4.2,+popcnt,+avx,+aes,+xsave,+xsaveopt,check
		-machine "$machine"
		-smbios type=2
		-drive if=pflash,format=raw,readonly=on,file="$OSX_KVM/OVMF_CODE_4M.fd"
		-drive if=pflash,format=raw,file="$VARS"
		-device qemu-xhci,id=xhci
		-device usb-kbd,bus=xhci.0
		-device usb-tablet,bus=xhci.0
		-device ich9-ahci,id=sata
		# OpenCore: our patched copy (opencore.sh); snapshot=on keeps it unmodified.
		-drive id=OpenCoreBoot,if=none,snapshot=on,format=qcow2,file="$VM_DIR/OpenCore.qcow2"
		-device ide-hd,bus=sata.2,drive=OpenCoreBoot
		-drive id=MacHDD,if=none,format="$disk_format",file="$disk",$disk_opts
		-device ide-hd,bus=sata.4,drive=MacHDD
		-netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22
		-device virtio-net-pci,netdev=net0,id=net0,mac=52:54:00:c9:18:27
		"${gfx[@]}"
		-display none
		-vnc 127.0.0.1:1
		-qmp unix:"$VM_DIR/qmp.sock",server=on,wait=off
		-serial file:"$VM_DIR/serial.log"
		"$@"
	)
	trap 'rm -f "$VM_DIR/qmp.sock"' EXIT
	"$qemu" "${args[@]}"
}

case "${1:-}" in
create)
	[[ -e $BASE ]] && die "$BASE already exists"
	need "$OSX_KVM/OVMF_VARS-1920x1080.fd" "run: git submodule update --init upstream/OSX-KVM"
	mkdir -p "$VM_DIR"
	qemu-img create -q -f raw "$BASE" "$BASE_SIZE"
	cp "$OSX_KVM/OVMF_VARS-1920x1080.fd" "$VARS"
	echo "created $BASE ($BASE_SIZE, sparse) and $VARS"
	;;
install)
	need "$INSTALL_IMG" "see the header of this script"
	boot "$BASE" raw \
		-drive id=InstallMedia,if=none,format=raw,snapshot=on,file="$INSTALL_IMG" \
		-device ide-hd,bus=sata.3,drive=InstallMedia
	;;
run)
	shift
	disk=("$BASE" raw)
	if [[ -n ${1:-} && $1 != -- ]]; then
		disk=("$VM_DIR/$1.qcow2" qcow2)
		shift
	fi
	if [[ -n ${1:-} ]]; then
		[[ $1 == -- ]] || die "usage: tahoe.sh run [overlay] [-- extra QEMU arguments]"
		shift
	fi
	boot "${disk[@]}" "$@"
	;;
overlay)
	[[ -n ${2:-} ]] || die "usage: tahoe.sh overlay <name>"
	need "$BASE"
	[[ -e $VM_DIR/$2.qcow2 ]] && die "$VM_DIR/$2.qcow2 already exists"
	qemu-img create -q -f qcow2 -b "$BASE" -F raw "$VM_DIR/$2.qcow2"
	echo "created $VM_DIR/$2.qcow2 on top of $BASE; never boot the base itself while an overlay depends on it (that corrupts the overlay)"
	;;
*)
	sed -n '4,25p' "$0" >&2
	exit 2
	;;
esac
