#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Builds $VM_DIR/OpenCore.qcow2: upstream/OSX-KVM's OpenCore image with our changes. The upstream image stays
# untouched; nothing is mounted (qemu-img + mtools only).
#
# Changes to EFI/OC/config.plist (edited by opencore-config.py):
#   - Misc/Security/ScanPolicy 0 → 0x301 (OC_SCAN_FILE_SYSTEM_LOCK | OC_SCAN_ALLOW_FS_APFS | OC_SCAN_ALLOW_FS_HFS,
#     OpenCore Configuration.pdf, "ScanPolicy"). With 0 the picker also listed the macOS disk's empty EFI partition
#     as its first, default entry, so every cold boot stopped in the picker; now "Macintosh" (APFS) is the default
#     and the 2-second Timeout boots it. HFS stays allowed so the recovery image ("macOS Base System") still appears.
#   - reims-vgpu's guest kexts (upstream/reims-vgpu/guest/prebuilt, built by that project from its own sources)
#     copied into EFI/OC/Kexts and appended to Kernel/Add in the order its set.toml lists them. They drive the
#     reims-graphics-pci device (PCI 1234:5247) and stay idle on a VM without one.
#
# BOOT_ARGS="..." replaces the kernel's boot-args (upstream's: keepsyms=1), e.g. BOOT_ARGS="keepsyms=1 -v serial=3"
# for a verbose boot with the kernel's console on the serial port (serial.log), to read a panic.
#
# Needs: qemu-img, sfdisk, mtools, python3. Usage: [BOOT_ARGS=...] opencore.sh

set -euo pipefail

VM_DIR=${VM_DIR:-$HOME/vms/rootstock}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
SRC=$REPO/upstream/OSX-KVM/OpenCore/OpenCore.qcow2
KEXTS=$REPO/upstream/reims-vgpu/guest/prebuilt
OUT=$VM_DIR/OpenCore.qcow2

[[ -e $SRC ]] || { echo "opencore.sh: missing $SRC (run: git submodule update --init upstream/OSX-KVM)" >&2; exit 1; }
[[ -e $KEXTS/set.toml ]] || { echo "opencore.sh: missing $KEXTS/set.toml (run: git submodule update --init upstream/reims-vgpu)" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

qemu-img convert -O raw "$SRC" "$work/oc.raw"

# The EFI system partition is the first GPT partition; mtools addresses it by byte offset.
start=$(sfdisk -d "$work/oc.raw" | awk -F'[=,]' '/oc.raw1 :/ {gsub(/ /, "", $2); print $2}')
[[ $start =~ ^[0-9]+$ ]] || { echo "opencore.sh: cannot find the EFI partition in $SRC" >&2; exit 1; }
img="$work/oc.raw@@$((start * 512))"

mcopy -n -i "$img" ::/EFI/OC/config.plist "$work/config.plist"
python3 -I "$HERE/opencore-config.py" "$work/config.plist" "$KEXTS/set.toml" "$work/config.new" ${BOOT_ARGS+"$BOOT_ARGS"} \
	>"$work/bundles"
mcopy -o -i "$img" "$work/config.new" ::/EFI/OC/config.plist
while read -r bundle; do
	mcopy -s -n -i "$img" "$KEXTS/$bundle" ::/EFI/OC/Kexts/ || { echo "opencore.sh: copying $bundle failed" >&2; exit 1; }
done <"$work/bundles"

mkdir -p "$VM_DIR"
qemu-img convert -O qcow2 "$work/oc.raw" "$OUT"
echo "built $OUT (ScanPolicy 0x301; reims-vgpu kexts: $(paste -sd' ' "$work/bundles"); boot-args: ${BOOT_ARGS-upstream})"
