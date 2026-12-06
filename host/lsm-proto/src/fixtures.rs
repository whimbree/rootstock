// SPDX-License-Identifier: GPL-2.0-or-later
//! The golden fixtures (proto/fixtures/README.md): each name, its values, and whether encoding must reproduce the
//! bytes exactly (false only where two correct encoders may differ: LZ4 output).

use crate::pb::{self, control};
use crate::*;

pub struct Fixture {
    pub name: &'static str,
    pub message: Message,
    pub exact_encoding: bool,
}

fn window_state() -> pb::WindowState {
    pb::WindowState {
        id: 82,
        role: pb::Role::Toplevel as i32,
        parent: 0,
        title: "doc.txt".into(),
        frame: Some(pb::Rect { x: 242, y: 106, width: 673, height: 439 }),
        pid: 820,
        bundle_id: "com.apple.TextEdit".into(),
    }
}

/// 2×2 BGRA: bytes 0..16.
fn raw_2x2() -> Vec<u8> {
    (0u8..16).collect()
}

/// 8×4 BGRA, every pixel opaque blue (B=255, G=0, R=0, A=255): compresses well.
pub fn blue_8x4() -> Vec<u8> {
    [255u8, 0, 0, 255].repeat(32)
}

pub fn all() -> Vec<Fixture> {
    vec![
        Fixture {
            name: "hello-bridge",
            message: Message::Hello(Hello {
                major: 0,
                minor: 1,
                role: Role::Bridge,
                secret: b"s3cret".to_vec(),
                build: "bridge-test".into(),
            }),
            exact_encoding: true,
        },
        Fixture {
            name: "hello-agent",
            message: Message::Hello(Hello {
                major: 0,
                minor: 1,
                role: Role::Agent,
                secret: vec![],
                build: "agent-test".into(),
            }),
            exact_encoding: true,
        },
        Fixture {
            name: "control-window-state",
            message: Message::Control(pb::Control { msg: Some(control::Msg::WindowState(window_state())) }),
            exact_encoding: true,
        },
        Fixture {
            name: "control-window-closed",
            message: Message::Control(pb::Control { msg: Some(control::Msg::WindowClosed(pb::WindowClosed { id: 82 })) }),
            exact_encoding: true,
        },
        Fixture {
            name: "pixels-raw",
            message: Message::Pixels(Pixels {
                window_id: 82,
                sequence: 7,
                width: 4,
                height: 3,
                scale_x100: 200,
                format: FORMAT_BGRA8,
                rects: vec![PixelRect { x: 1, y: 1, w: 2, h: 2, encoding: Encoding::Raw, data: raw_2x2() }],
            }),
            exact_encoding: true,
        },
        Fixture {
            name: "pixels-lz4",
            message: Message::Pixels(Pixels {
                window_id: 82,
                sequence: 0,
                width: 8,
                height: 4,
                scale_x100: 100,
                format: FORMAT_BGRA8,
                rects: vec![PixelRect {
                    x: 0,
                    y: 0,
                    w: 8,
                    h: 4,
                    encoding: Encoding::Lz4,
                    data: lz4_flex::block::compress(&blue_8x4()),
                }],
            }),
            exact_encoding: false,
        },
        Fixture {
            name: "goodbye-bad-secret",
            message: Message::Goodbye(Goodbye { code: GoodbyeCode::BadSecret, reason: "bad secret".into() }),
            exact_encoding: true,
        },
    ]
}
