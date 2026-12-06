#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# macOS 26 (Tahoe) VM under QEMU/KVM: engine 1 of the roadmap.
#
# Usage:
#   tahoe.sh create            create the raw base disk and a writable copy of the UEFI variables
#   tahoe.sh install           boot the base disk with the Tahoe recovery image attached
#   tahoe.sh run [overlay]     boot the base disk, or a qcow2 overlay on top of it (see `overlay`)
#   tahoe.sh overlay <name>    create <name>.qcow2 on top of the base disk (experiments; delete it to roll back)
#
# Files live in $VM_DIR (default ~/vms/rootstock); the recovery image is expected at $VM_DIR/install/BaseSystem.img
# (downloaded with upstream/OSX-KVM/fetch-macOS-v2.py, verified against its chunklist, converted with dmg2img).
#
# Control while running: QMP socket $VM_DIR/qmp.sock (see qmp.sh), VNC on 127.0.0.1:5901, serial log
# $VM_DIR/serial.log, SSH forwarded from host port 2222.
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
	local args=(
		-name rootstock-tahoe
		-enable-kvm -m "$RAM" "${SMP[@]}"
		# From OSX-KVM's Tahoe line. vendor=GenuineIntel because macOS only runs on Intel CPUs and this is an AMD host;
		# -pcid because KVM on this Zen 3 host does not offer PCID (QEMU warns otherwise).
		-cpu Skylake-Client,-hle,-rtm,-pcid,kvm=on,vendor=GenuineIntel,+invtsc,vmware-cpuid-freq=on,+ssse3,+sse4.2,+popcnt,+avx,+aes,+xsave,+xsaveopt,check
		-machine q35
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
		-device vmware-svga
		-display none
		-vnc 127.0.0.1:1
		-qmp unix:"$VM_DIR/qmp.sock",server=on,wait=off
		-serial file:"$VM_DIR/serial.log"
		"$@"
	)
	trap 'rm -f "$VM_DIR/qmp.sock"' EXIT
	qemu-system-x86_64 "${args[@]}"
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
	if [[ -n ${2:-} ]]; then
		boot "$VM_DIR/$2.qcow2" qcow2
	else
		boot "$BASE" raw
	fi
	;;
overlay)
	[[ -n ${2:-} ]] || die "usage: tahoe.sh overlay <name>"
	need "$BASE"
	[[ -e $VM_DIR/$2.qcow2 ]] && die "$VM_DIR/$2.qcow2 already exists"
	qemu-img create -q -f qcow2 -b "$BASE" -F raw "$VM_DIR/$2.qcow2"
	echo "created $VM_DIR/$2.qcow2 on top of $BASE; never boot the base itself while an overlay depends on it (that corrupts the overlay)"
	;;
*)
	sed -n '4,12p' "$0" >&2
	exit 2
	;;
esac
