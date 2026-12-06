# 0004 — D7: protocol encoding between guest agent and host bridge (draft)

Date: 2026-12-06. Status: **proposed** — options and a recommendation; the human chooses before M4 code starts.

## Context

`proto/` defines what the guest agent (Swift/Objective-C, macOS, universal binary) and the host bridge (Rust, Linux)
say to each other: window lists and roles (D6), pixels (dirty rectangles, large), input, focus, clipboard, menus,
launching. The roadmap fixes some of it: a written spec plus golden byte fixtures both sides test against; versioned;
length-prefixed. The channel is vsock (D1, `0002`). Two languages implement it, so the encoding decides how much code
is written twice.

Traffic shape: a few hundred small control messages per second at most (input, focus, window changes), and bulk pixel
data (kilobytes to megabytes per frame).

## Options

**A. Hand-written binary.** Every message is a fixed little-endian layout described in `proto/spec.md`: a frame header
(`u32 length`, `u16 type`, `u16 flags`) and per-type fields; strings and arrays length-prefixed. Swift and Rust codecs
written by hand; fixtures are `.bin` files with a readable dump beside them.
- For: no dependencies; pixel payloads read in place; fixtures are trivially exact; the spec *is* the format.
- Against: every message coded twice by hand; evolution (new fields, old peers) is manual discipline; ~40 message
  types by the end of M4.

**B. Schema-generated (Protocol Buffers).** A `.proto` schema in `proto/`; generated code from SwiftProtobuf (Apple,
Apache-2.0) and prost (Apache-2.0).
- For: one schema, generated on both sides; unknown fields are skipped, so adding fields doesn't break old peers; both
  libraries are mature.
- Against: a dependency in the guest agent (SwiftProtobuf, pure Swift, builds universal); `bytes` fields are copied
  when decoded; golden fixtures need deterministic encoding (both encoders write fields in field-number order; avoid
  `map` fields, whose order isn't fixed).
- Alternatives in this family: FlatBuffers (zero-copy reads, Swift and Rust supported, clumsier API); Cap'n Proto
  (Swift support is third-party); CBOR/MessagePack with serde + Codable (no schema file, so the spec drifts from the
  code).

**C. Hybrid: hand-written framing and bulk lane, schema-generated control messages.** The frame header and the pixel
message (`window id, frame seq, scale, rect list, compressed bytes`) are hand-specified and read in place; every other
message is a Protocol Buffers message inside a frame.
- For: generated code for the many small messages that change often; no copy and no schema overhead on the one large
  message that matters for speed; fixtures cover both.
- Against: two encodings to understand; the pixel message evolves by hand (it is the one that should change least).

**Licensing:** our code is GPL-2.0-or-later; Apache-2.0 libraries are compatible with GPLv3, so a combined binary is
distributed under GPLv3 terms. Fine for us; noted because GPLv2-only would not allow it.

## Recommendation

**C.** The control messages are where the churn is during M4 (roles, menus, focus rules will change as the spike
answers D6's open questions), and generated code with forward-compatible fields saves the most there. Pixels are the
only throughput-critical message and stay simple, hand-specified and zero-copy.

If avoiding a Swift dependency matters more than writing codecs twice, **A** is the fallback; the frame header and
pixel message are the same in both, so moving from C to A later only rewrites the control messages.

## Common to every option

- **Handshake:** first frame each way: magic `LSM0`, protocol version (major.minor; major mismatch = refuse with a
  message), the shared secret (D6 §8), agent/bridge build IDs.
- **Fixtures:** `proto/fixtures/NAME.bin` + `NAME.txt` (field-by-field dump); a test on each side encodes the fixture's
  values and compares bytes, and decodes the bytes and compares values.
- **Limits:** maximum frame size stated in the spec (e.g. 64 MiB); a frame over it ends the connection with an error.
- **No silent fallbacks:** unknown message types are logged and skipped only within the same major version; anything
  else closes the connection with the reason.
