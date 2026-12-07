# Golden fixtures

<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

Byte-exact examples of `../spec.md`. Both implementations test against these files: the host's
`host/lsm-proto/tests/fixtures.rs` and the agent's `guest/agent/Tests/LSMProtoTests/FixtureTests.swift`. Each side holds
the same values in its own code and checks that decoding the bytes gives the values, and (where marked exact) that
encoding the values gives the bytes.

| file | what | encoding exact |
|---|---|---|
| `hello-bridge` | bridge HELLO, secret `s3cret` | yes |
| `hello-agent` | agent HELLO, no secret | yes |
| `control-window-state` | CONTROL with a `WindowState` (TextEdit's `doc.txt`) | yes |
| `control-window-closed` | CONTROL with a `WindowClosed` | yes |
| `control-key` | CONTROL with a `KeyInput` (Command+Shift+C, down) | yes |
| `control-pointer` | CONTROL with a `PointerInput` (left press at 120.5, 14) | yes |
| `control-resize` | CONTROL with a `Resize` (2560×1410) | yes |
| `pixels-raw` | PIXELS, one raw 2×2 rectangle in a 4×3 surface at 2× | yes |
| `pixels-lz4` | PIXELS, one LZ4 8×4 rectangle (written by `lz4_flex`) | no: LZ4 encoders may differ |
| `goodbye-bad-secret` | GOODBYE, code 3 | yes |
| `lz4-apple-blue-64x64` | a bare LZ4 block (not a frame) from Apple's `COMPRESSION_LZ4_RAW`, 64×64 opaque blue | — |

`NAME.txt` beside each frame is a hex dump with the values, for reading.

The frames are written by `cargo run -p lsm-proto --example write-fixtures` (in `host/shell.nix`) when a fixture is
added or the spec changes; review the diff, since the tests check the committed files. `lz4-apple-blue-64x64.bin` was
written in the macOS 26.7.3 guest by the same call `PixelRect.compressing` makes; the agent's test checks its own
output still equals it, the host's test decodes it.
