# LSM wire protocol, version 0.1

<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

The guest agent (macOS) and the host bridge (Linux) talk over one stream connection. The encoding follows
`docs/decisions/0004-protocol-encoding.md`: hand-written framing, handshake and pixel messages; every other message is
a Protocol Buffers message (`lsm.proto`). Golden fixtures in `fixtures/` pin the bytes; both implementations test
against them (`fixtures/README.md`).

All integers are **little-endian**, unsigned unless stated. Sizes are in bytes.

## Transport

- vsock (`docs/decisions/0002-virtio-drivers.md`): the agent listens on guest port **6100**; the bridge connects to
  the guest's CID. One bridge at a time; the agent refuses a second connection while one is active.
- No TCP listener.

## Frame

Every message is one frame:

| offset | size | field | |
|---|---|---|---|
| 0 | 4 | `length` | payload size, not counting this 8-byte header; at most 64 MiB (67108864) |
| 4 | 2 | `type` | see below |
| 6 | 2 | `flags` | reserved, must be 0 |
| 8 | `length` | payload | |

A frame whose `length` exceeds 64 MiB, or whose `flags` are not 0, ends the connection (send `GOODBYE` with the reason
if possible, then close).

| type | name | direction | payload |
|---|---|---|---|
| 1 | `HELLO` | both, first frame | hand-written, below |
| 2 | `CONTROL` | both | one `lsm.v0.Control` Protocol Buffers message |
| 3 | `PIXELS` | agent → bridge | hand-written, below |
| 4 | `GOODBYE` | both, last frame | hand-written, below |

Unknown `type` values end the connection: within major version 0 every type is listed here.

## Handshake

The bridge sends `HELLO` first; the agent checks it and answers with its own `HELLO`, or with `GOODBYE` and closes.
Nothing else is sent before both `HELLO`s.

`HELLO` payload:

| size | field | |
|---|---|---|
| 4 | `magic` | ASCII `LSM0` |
| 2 | `major` | 0 — a different major ends the connection |
| 2 | `minor` | 1 — informational |
| 2 | `role` | 1 = agent, 2 = bridge |
| 2 | `secret_length` | at most 256 |
| `secret_length` | `secret` | the shared secret; the agent compares it in constant time, the bridge sends it, the agent's `HELLO` carries `secret_length` 0 |
| 2 | `build_length` | at most 256 |
| `build_length` | `build` | UTF-8 build identifier, for logs |

The payload must be exactly this long; trailing bytes end the connection.

The shared secret is written into the VM at setup (agent: `~/.config/lsm/secret`) and kept on the host (bridge:
`--secret-file`). It is compared as bytes; a trailing newline in the file is not part of it.

## Pixels

`PIXELS` payload: one update of one window's contents.

| size | field | |
|---|---|---|
| 4 | `window_id` | the macOS window number (`CGWindowID`), as in `WindowState.id` |
| 4 | `sequence` | per window, +1 per update, starting at 0 when the window's stream starts |
| 4 | `width` | full surface width in pixels |
| 4 | `height` | full surface height in pixels |
| 2 | `scale_x100` | pixels per point × 100 (100 = 1×, 200 = 2×) |
| 2 | `format` | 1 = BGRA8, alpha premultiplied (byte order B, G, R, A — Wayland's `ARGB8888`) |
| 2 | `rect_count` | number of rectangles that follow, at least 1 |
| 2 | `reserved` | 0 |

Then `rect_count` times:

| size | field | |
|---|---|---|
| 4 | `x` | |
| 4 | `y` | |
| 4 | `w` | at least 1; `x + w <= width` |
| 4 | `h` | at least 1; `y + h <= height` |
| 2 | `encoding` | 0 = raw, 1 = LZ4 block (raw block format, no frame header) |
| 2 | `reserved` | 0 |
| 4 | `data_length` | |
| `data_length` | `data` | after decoding: `w × h × 4` bytes, rows top to bottom, no padding |

Rules:
- The surface has the given size from this update on. When `width`/`height` change, the bridge reallocates; contents
  outside the rectangles are undefined until covered, so the agent sends the whole surface as one rectangle on the
  first update of a stream and after every size change.
- A rectangle whose decoded size isn't `w × h × 4`, or that lies outside the surface, ends the connection.
- The payload must be exactly as long as its rectangles; trailing bytes end the connection.

## Goodbye

| size | field | |
|---|---|---|
| 2 | `code` | 1 = protocol error, 2 = version mismatch, 3 = bad secret, 4 = busy (another bridge is connected), 5 = shutting down |
| 2 | `reason_length` | |
| `reason_length` | `reason` | UTF-8, for logs |

The sender closes the connection after it.

## Control messages

`lsm.proto` defines them; see its comments. Rules both sides follow so the fixtures stay byte-exact:
- proto3, no `map` fields (their order isn't fixed), fields written in field-number order (both prost and
  SwiftProtobuf do), default values omitted.
- A field or `oneof` case one side doesn't know is skipped (that is how minor versions add things).
- Direction: `WindowState` and `WindowClosed` go agent → bridge; `PointerInput`, `KeyInput`, `Focus`,
  `PressTitleButton`, `Resize` and `HostOutputs` go bridge → agent. A known case in the wrong direction is a protocol error.
- Key codes are macOS virtual key codes; `keymap.tsv` maps Linux key codes to them, checked against both platforms'
  headers (host: `lsm-proto/tests/keymap.rs`; guest: `KeymapTests.swift`, generated by `generate-keymap-check.sh`).
