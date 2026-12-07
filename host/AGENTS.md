# host

Rust workspace: `lsm-proto` (codec for `proto/spec.md`) and `lsm-bridge` (Wayland side).

- Build and test inside `host/shell.nix`: it provides `protoc` (prost-build needs `$PROTOC`), Wayland and xkbcommon.
  Rust itself comes from rustup. `nix-shell host/shell.nix --run 'cargo test --manifest-path host/Cargo.toml'`.
- `proto/fixtures/*.bin` are checked by tests on both sides; regenerate them only when the spec changes
  (`cargo run -p lsm-proto --example write-fixtures`) and review the byte diff.
- SCTK's `SlotPool` rounds buffers up (to 64 bytes): copy into `canvas[..len]`, never assume the canvas length.
- SCTK calls `SeatHandler::new_seat` only for seats announced after start-up, not for the seat that exists when the
  bridge starts: take the seat from `new_capability` too, or `xdg_toplevel.move`/`resize` have no seat.
- After a configure with a size, commit buffers of that size (old pixels inside) until the guest's pixels catch up:
  KWin misplaces a maximized window whose buffer has another size.
- `xdg_positioner.set_anchor_rect` must lie inside the parent's window geometry (a protocol error otherwise): clamp the
  anchor into it and put the rest in `set_offset`; a macOS context menu can open past its window's edge.
- Never send Escape to the guest unless a menu popup is shown: in a text view it opens the completion list.
