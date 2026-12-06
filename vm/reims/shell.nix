# SPDX-License-Identifier: GPL-2.0-or-later
#
# Build environment for upstream/reims-vgpu's library and QEMU on NixOS: the packages its
# scripts/install-ctl.sh installs on Debian/Fedora/Arch (its apt_pkgs list), by their nixpkgs names.
# Plus liburing, which our VM script's disk options (aio=io_uring) need.
# Rust comes from rustup, which follows the submodule's rust-toolchain.toml (a dated nightly);
# nixpkgs' rustup patches the toolchains it downloads to run on NixOS.
{ pkgs ? import <nixpkgs> { } }:

pkgs.mkShell {
  nativeBuildInputs = with pkgs; [
    rustup git curl pkg-config python3 ninja meson flex bison bzip2 cmake binutils clang
    wayland-scanner
  ];
  buildInputs = with pkgs; [
    liburing glib pixman libslirp zlib dtc pipewire libpulseaudio alsa-lib libusb1 spice gnutls
    vulkan-loader vulkan-headers vulkan-tools
    libx11 libxext libxrandr libxcursor libxi libxfixes
    libxscrnsaver libxtst libxkbcommon wayland libdecor
    libGL libdrm mesa dbus udev gtk3
  ];
  # The library dlopens these at run time (Vulkan loader; SDL3's X11/Wayland backends).
  LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath (with pkgs; [
    vulkan-loader libGL wayland libxkbcommon libdecor libx11 libxext libxcursor
    libxi libxrandr libxfixes libxscrnsaver
  ]);
}
