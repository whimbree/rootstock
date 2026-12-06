#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Boots the macOS 26 VM (overlay $OVERLAY, default "work") with extra QEMU arguments and reports what macOS's own
# virtio stack (AppleVirtIO.kext) made of each virtio PCI function: the IORegistry subtree under every
# AppleVirtIOPCITransport, plus the PCI device IDs. Then shuts the guest down.
#
# A boot that doesn't reach SSH within $TIMEOUT seconds (default 120) is reported as FAILED and the VM is powered
# off; the serial log and a screenshot are kept as $VM_DIR/probe-<label>.{serial,png}.
#
# Usage: virtio-probe.sh <label> <QEMU args...>
#   e.g. virtio-probe.sh blk-modern -drive id=t,if=none,format=raw,file=scratch.raw \
#          -device virtio-blk-pci,drive=t,disable-legacy=on,disable-modern=off

set -euo pipefail

VM_DIR=${VM_DIR:-$HOME/vms/rootstock}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
OVERLAY=${OVERLAY:-work}
TIMEOUT=${TIMEOUT:-120}
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
	-o LogLevel=ERROR -p 2222 rootstock@127.0.0.1)

[[ $# -ge 2 ]] || { sed -n '3,14p' "$0" >&2; exit 2; }
label=$1
shift
[[ -e $VM_DIR/qmp.sock ]] && { echo "virtio-probe.sh: the VM is running ($VM_DIR/qmp.sock exists)" >&2; exit 1; }

"$HERE/tahoe.sh" run "$OVERLAY" -- "$@" >"$VM_DIR/probe-$label.qemu.log" 2>&1 &
qemu_job=$!

stop_vm() {
	"$HERE/qmp.sh" raw '{"execute":"quit"}' >/dev/null 2>&1 || true
	wait "$qemu_job" || true
}

start=$SECONDS
until "${SSH[@]}" true 2>/dev/null; do
	if ! kill -0 "$qemu_job" 2>/dev/null; then
		echo "== $label: QEMU exited"
		tail -5 "$VM_DIR/probe-$label.qemu.log"
		exit 1
	fi
	if ((SECONDS - start > TIMEOUT)); then
		echo "== $label: FAILED (no SSH after ${TIMEOUT}s)"
		SCREEN=1920x1080 "$HERE/qmp.sh" shot "$VM_DIR/probe-$label.png" >/dev/null || true
		cp "$VM_DIR/serial.log" "$VM_DIR/probe-$label.serial"
		stop_vm
		exit 1
	fi
	sleep 2
done
echo "== $label: booted (SSH after $((SECONDS - start))s)"
# Drivers attach shortly after boot; give the registry a moment to settle before reading it.
sleep 10
"${SSH[@]}" 'ioreg -r -c AppleVirtIOPCITransport -w0 -l -d 2 |
	grep -E "^\+-o|^  \+-o|\"(device-id|subsystem-id)\" =" | sed -E "s/<class ([A-Za-z0-9]+).*/\1/"'
"${SSH[@]}" 'echo rootstock | sudo -S -p "" shutdown -h now' >/dev/null 2>&1 || true
wait "$qemu_job" || true
