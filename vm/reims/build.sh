#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Builds upstream/reims-vgpu's library and its QEMU (upstream/reims-vgpu/build/qemu/qemu-system-x86_64, with the
# library's reims-vgpu-compile helper beside it) in the Nix environment of shell.nix. reims-vgpu's own installer
# (scripts/install-ctl.sh) knows apt, dnf and pacman only; this is its build step, without the install.
#
# The first run downloads the pinned nightly Rust (rust-toolchain.toml) into ~/.rustup and reims-vgpu's vendor/qemu
# submodule (not QEMU's own submodules, which reims-vgpu's README says are not needed).

set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REIMS=$(cd "$HERE/../../upstream/reims-vgpu" && pwd)
git -C "$REIMS" submodule update --init vendor/qemu

# reims-vgpu's Makefile runs QEMU's configure with PKG_CONFIG_PATH set to its dist tree alone, which would hide the
# Nix shell's packages (glib, pixman, ...). pkg-config searches PKG_CONFIG_PATH first and then PKG_CONFIG_LIBDIR,
# which replaces its built-in directories (pkg-config(1), ENVIRONMENT VARIABLES), so the shell's search path goes
# there, where the Makefile leaves it alone.
exec nix-shell "$HERE/shell.nix" --run '
	set -euo pipefail
	export PKG_CONFIG_LIBDIR=$PKG_CONFIG_PATH
	make -C "'"$REIMS"'" qemu -j"$(nproc)"
'
