#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Builds $VM_DIR/OpenCore.qcow2: upstream/OSX-KVM's OpenCore image with our config changes. The upstream image stays
# untouched; nothing is mounted (qemu-img + mtools only).
#
# Changes to EFI/OC/config.plist:
#   Misc/Security/ScanPolicy 0 → 0x301 (OC_SCAN_FILE_SYSTEM_LOCK | OC_SCAN_ALLOW_FS_APFS | OC_SCAN_ALLOW_FS_HFS,
#   OpenCore Configuration.pdf, "ScanPolicy"). With 0 the picker also listed the macOS disk's empty EFI partition as
#   its first, default entry, so every cold boot stopped in the picker; now "Macintosh" (APFS) is the default and
#   the 2-second Timeout boots it. HFS stays allowed so the recovery image ("macOS Base System") still appears.
#
# Needs: qemu-img, mtools (mcopy). Usage: opencore.sh

set -euo pipefail

VM_DIR=${VM_DIR:-$HOME/vms/rootstock}
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SRC=$REPO/upstream/OSX-KVM/OpenCore/OpenCore.qcow2
OUT=$VM_DIR/OpenCore.qcow2

[[ -e $SRC ]] || { echo "opencore.sh: missing $SRC (run: git submodule update --init upstream/OSX-KVM)" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

qemu-img convert -O raw "$SRC" "$work/oc.raw"

# The EFI system partition is the first GPT partition; mtools addresses it by byte offset.
start=$(sfdisk -d "$work/oc.raw" | awk -F'[=,]' '/oc.raw1 :/ {gsub(/ /, "", $2); print $2}')
[[ $start =~ ^[0-9]+$ ]] || { echo "opencore.sh: cannot find the EFI partition in $SRC" >&2; exit 1; }
img="$work/oc.raw@@$((start * 512))"

mcopy -n -i "$img" ::/EFI/OC/config.plist "$work/config.plist"

# Replace exactly one <integer> following <key>ScanPolicy</key>; fail if the file doesn't have that shape.
awk '
	found == 1 { if ($0 ~ /<integer>0<\/integer>/) { sub(/<integer>0<\/integer>/, "<integer>769</integer>"); done++ } found = 0 }
	/<key>ScanPolicy<\/key>/ { found = 1 }
	{ print }
	END { if (done != 1) exit 1 }
' "$work/config.plist" >"$work/config.new" || { echo "opencore.sh: ScanPolicy 0 not found exactly once" >&2; exit 1; }

mcopy -o -i "$img" "$work/config.new" ::/EFI/OC/config.plist
mkdir -p "$VM_DIR"
qemu-img convert -O qcow2 "$work/oc.raw" "$OUT"
echo "built $OUT (ScanPolicy 0x301)"
