# host

Rust workspace: `lsm-proto` (codec for `proto/spec.md`) and `lsm-bridge` (Wayland side).

- Build and test inside `host/shell.nix`: it provides `protoc` (prost-build needs `$PROTOC`), Wayland and xkbcommon.
  Rust itself comes from rustup. `nix-shell host/shell.nix --run 'cargo test --manifest-path host/Cargo.toml'`.
- `proto/fixtures/*.bin` are checked by tests on both sides; regenerate them only when the spec changes
  (`cargo run -p lsm-proto --example write-fixtures`) and review the byte diff.
- SCTK's `SlotPool` rounds buffers up (to 64 bytes): copy into `canvas[..len]`, never assume the canvas length.
