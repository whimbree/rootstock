// SPDX-License-Identifier: GPL-2.0-or-later
//! Every committed fixture decodes to its values, and (where exact) encoding the values gives its bytes.
use lsm_proto::*;
use std::path::Path;

fn bytes(name: &str) -> Vec<u8> {
    let p = Path::new(env!("CARGO_MANIFEST_DIR")).join(format!("../../proto/fixtures/{name}.bin"));
    std::fs::read(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()))
}

#[test]
fn fixtures_round_trip() {
    for f in fixtures::all() {
        let b = bytes(f.name);
        assert_eq!(decode_frame(&b).unwrap(), f.message, "{}: decode", f.name);
        if f.exact_encoding {
            assert_eq!(encode(&f.message), b, "{}: encode", f.name);
        }
    }
}

#[test]
fn lz4_fixture_decodes_to_pixels() {
    let Message::Pixels(p) = decode_frame(&bytes("pixels-lz4")).unwrap() else { panic!("not PIXELS") };
    assert_eq!(p.rects[0].decode().unwrap(), fixtures::blue_8x4());
}

#[test]
fn rejects_bad_frames() {
    let good = bytes("hello-bridge");
    let mut flags = good.clone();
    flags[6] = 1;
    assert!(matches!(decode_frame(&flags), Err(Error::Protocol(_))));
    let mut trailing = good.clone();
    trailing.push(0);
    trailing[0] += 1;
    assert!(matches!(decode_frame(&trailing), Err(Error::Protocol(_))));
    let mut huge = good.clone();
    huge[0..4].copy_from_slice(&(MAX_PAYLOAD + 1).to_le_bytes());
    assert!(matches!(decode_frame(&huge), Err(Error::Protocol(_))));
    let mut outside = bytes("pixels-raw");
    outside[8 + 24..8 + 28].copy_from_slice(&3u32.to_le_bytes()); // rect x = 3, w = 2 > width 4
    assert!(matches!(decode_frame(&outside), Err(Error::Protocol(_))));
}

/// An LZ4 block written by Apple's COMPRESSION_LZ4_RAW (macOS 26.7.3, by guest/agent's compressor) decodes here:
/// the agent's encoding 1 is the block format lz4_flex reads.
#[test]
fn apple_lz4_block_decodes() {
    let block = bytes("lz4-apple-blue-64x64");
    let r = PixelRect { x: 0, y: 0, w: 64, h: 64, encoding: Encoding::Lz4, data: block };
    assert_eq!(r.decode().unwrap(), [255u8, 0, 0, 255].repeat(64 * 64));
}
