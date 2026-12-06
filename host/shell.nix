# SPDX-License-Identifier: GPL-2.0-or-later
#
# Build environment for the host side: protoc for prost-build, Wayland/xkbcommon for the bridge.
#   nix-shell host/shell.nix --run 'cargo test --manifest-path host/Cargo.toml'
{ pkgs ? import <nixpkgs> { } }:
pkgs.mkShell {
  # Rust itself comes from rustup.
  nativeBuildInputs = [ pkgs.pkg-config pkgs.protobuf ];
  buildInputs = [ pkgs.wayland pkgs.libxkbcommon ];
  PROTOC = "${pkgs.protobuf}/bin/protoc";
  # Reference for proto/keymap.tsv (lsm-proto/tests/keymap.rs).
  LINUX_INPUT_EVENT_CODES = "${pkgs.linuxHeaders}/include/linux/input-event-codes.h";
}
