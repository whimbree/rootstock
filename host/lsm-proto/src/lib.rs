// SPDX-License-Identifier: GPL-2.0-or-later
//! The LSM wire protocol (proto/spec.md): frames, handshake, pixels, goodbye, and the generated control messages.

use std::fmt;
use std::io::{self, Read, Write};

pub mod fixtures;
pub mod keymap;

/// Control messages generated from proto/lsm.proto.
pub mod pb {
    include!(concat!(env!("OUT_DIR"), "/lsm.v0.rs"));
}

pub const MAGIC: &[u8; 4] = b"LSM0";
pub const MAJOR: u16 = 0;
pub const MINOR: u16 = 1;
/// spec.md, "Frame": payload limit.
pub const MAX_PAYLOAD: u32 = 64 << 20;
pub const MAX_SECRET: usize = 256;
pub const MAX_BUILD: usize = 256;
/// spec.md, "Transport".
pub const AGENT_PORT: u32 = 6100;

const HEADER: usize = 8;
const TYPE_HELLO: u16 = 1;
const TYPE_CONTROL: u16 = 2;
const TYPE_PIXELS: u16 = 3;
const TYPE_GOODBYE: u16 = 4;

#[derive(Debug)]
pub enum Error {
    Io(io::Error),
    /// The peer sent something the spec doesn't allow; the text says what.
    Protocol(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Io(e) => write!(f, "I/O: {e}"),
            Error::Protocol(s) => write!(f, "protocol: {s}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

fn bad<T>(what: impl Into<String>) -> Result<T, Error> {
    Err(Error::Protocol(what.into()))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    Agent = 1,
    Bridge = 2,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Hello {
    pub major: u16,
    pub minor: u16,
    pub role: Role,
    pub secret: Vec<u8>,
    pub build: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Encoding {
    Raw = 0,
    Lz4 = 1,
}

/// One rectangle of a PIXELS update; `data` is as sent (encoded).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PixelRect {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
    pub encoding: Encoding,
    pub data: Vec<u8>,
}

impl PixelRect {
    /// The rectangle's BGRA bytes, `w * h * 4` of them.
    pub fn decode(&self) -> Result<Vec<u8>, Error> {
        let size = self.w as usize * self.h as usize * 4;
        let out = match self.encoding {
            Encoding::Raw => self.data.clone(),
            Encoding::Lz4 => lz4_flex::block::decompress(&self.data, size)
                .map_err(|e| Error::Protocol(format!("LZ4 rectangle: {e}")))?,
        };
        if out.len() != size {
            return bad(format!("rectangle decodes to {} bytes, expected {size}", out.len()));
        }
        Ok(out)
    }
}

pub const FORMAT_BGRA8: u16 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pixels {
    pub window_id: u32,
    pub sequence: u32,
    pub width: u32,
    pub height: u32,
    pub scale_x100: u16,
    pub format: u16,
    pub rects: Vec<PixelRect>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoodbyeCode {
    ProtocolError = 1,
    VersionMismatch = 2,
    BadSecret = 3,
    Busy = 4,
    ShuttingDown = 5,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Goodbye {
    pub code: GoodbyeCode,
    pub reason: String,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Message {
    Hello(Hello),
    Control(pb::Control),
    Pixels(Pixels),
    Goodbye(Goodbye),
}

// ---- encoding ----

fn put16(b: &mut Vec<u8>, v: u16) {
    b.extend_from_slice(&v.to_le_bytes());
}
fn put32(b: &mut Vec<u8>, v: u32) {
    b.extend_from_slice(&v.to_le_bytes());
}

/// The whole frame (header + payload) for `m`.
pub fn encode(m: &Message) -> Vec<u8> {
    let mut p = Vec::new();
    let ty = match m {
        Message::Hello(h) => {
            p.extend_from_slice(MAGIC);
            put16(&mut p, h.major);
            put16(&mut p, h.minor);
            put16(&mut p, h.role as u16);
            assert!(h.secret.len() <= MAX_SECRET && h.build.len() <= MAX_BUILD);
            put16(&mut p, h.secret.len() as u16);
            p.extend_from_slice(&h.secret);
            put16(&mut p, h.build.len() as u16);
            p.extend_from_slice(h.build.as_bytes());
            TYPE_HELLO
        }
        Message::Control(c) => {
            prost::Message::encode(c, &mut p).expect("Vec grows");
            TYPE_CONTROL
        }
        Message::Pixels(px) => {
            put32(&mut p, px.window_id);
            put32(&mut p, px.sequence);
            put32(&mut p, px.width);
            put32(&mut p, px.height);
            put16(&mut p, px.scale_x100);
            put16(&mut p, px.format);
            put16(&mut p, px.rects.len() as u16);
            put16(&mut p, 0);
            for r in &px.rects {
                put32(&mut p, r.x);
                put32(&mut p, r.y);
                put32(&mut p, r.w);
                put32(&mut p, r.h);
                put16(&mut p, r.encoding as u16);
                put16(&mut p, 0);
                put32(&mut p, r.data.len() as u32);
                p.extend_from_slice(&r.data);
            }
            TYPE_PIXELS
        }
        Message::Goodbye(g) => {
            put16(&mut p, g.code as u16);
            put16(&mut p, g.reason.len() as u16);
            p.extend_from_slice(g.reason.as_bytes());
            TYPE_GOODBYE
        }
    };
    assert!(p.len() <= MAX_PAYLOAD as usize, "frame over the 64 MiB limit");
    let mut f = Vec::with_capacity(HEADER + p.len());
    put32(&mut f, p.len() as u32);
    put16(&mut f, ty);
    put16(&mut f, 0);
    f.extend_from_slice(&p);
    f
}

pub fn write_message(w: &mut impl Write, m: &Message) -> io::Result<()> {
    w.write_all(&encode(m))
}

// ---- decoding ----

struct Cursor<'a> {
    b: &'a [u8],
    what: &'static str,
}

impl<'a> Cursor<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], Error> {
        if self.b.len() < n {
            return bad(format!("{} payload ends early", self.what));
        }
        let (a, rest) = self.b.split_at(n);
        self.b = rest;
        Ok(a)
    }
    fn u16(&mut self) -> Result<u16, Error> {
        Ok(u16::from_le_bytes(self.take(2)?.try_into().unwrap()))
    }
    fn u32(&mut self) -> Result<u32, Error> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    fn end(&self) -> Result<(), Error> {
        if !self.b.is_empty() {
            return bad(format!("{} payload has {} trailing bytes", self.what, self.b.len()));
        }
        Ok(())
    }
}

fn utf8(b: &[u8], what: &str) -> Result<String, Error> {
    String::from_utf8(b.to_vec()).map_err(|_| Error::Protocol(format!("{what} is not UTF-8")))
}

/// Decodes one payload of the given frame type.
pub fn decode_payload(ty: u16, payload: &[u8]) -> Result<Message, Error> {
    match ty {
        TYPE_HELLO => {
            let mut c = Cursor { b: payload, what: "HELLO" };
            if c.take(4)? != MAGIC {
                return bad("HELLO magic is not LSM0");
            }
            let major = c.u16()?;
            let minor = c.u16()?;
            let role = match c.u16()? {
                1 => Role::Agent,
                2 => Role::Bridge,
                r => return bad(format!("HELLO role {r}")),
            };
            let n = c.u16()? as usize;
            if n > MAX_SECRET {
                return bad(format!("HELLO secret of {n} bytes (limit {MAX_SECRET})"));
            }
            let secret = c.take(n)?.to_vec();
            let n = c.u16()? as usize;
            if n > MAX_BUILD {
                return bad(format!("HELLO build of {n} bytes (limit {MAX_BUILD})"));
            }
            let build = utf8(c.take(n)?, "HELLO build")?;
            c.end()?;
            Ok(Message::Hello(Hello { major, minor, role, secret, build }))
        }
        TYPE_CONTROL => prost::Message::decode(payload)
            .map(Message::Control)
            .map_err(|e| Error::Protocol(format!("CONTROL: {e}"))),
        TYPE_PIXELS => {
            let mut c = Cursor { b: payload, what: "PIXELS" };
            let window_id = c.u32()?;
            let sequence = c.u32()?;
            let width = c.u32()?;
            let height = c.u32()?;
            let scale_x100 = c.u16()?;
            let format = c.u16()?;
            if format != FORMAT_BGRA8 {
                return bad(format!("PIXELS format {format}"));
            }
            let count = c.u16()?;
            if count == 0 {
                return bad("PIXELS without rectangles");
            }
            if c.u16()? != 0 {
                return bad("PIXELS reserved field is not 0");
            }
            let mut rects = Vec::with_capacity(count as usize);
            for _ in 0..count {
                let (x, y, w, h) = (c.u32()?, c.u32()?, c.u32()?, c.u32()?);
                if w == 0 || h == 0 || x.checked_add(w).is_none_or(|e| e > width) || y.checked_add(h).is_none_or(|e| e > height) {
                    return bad(format!("PIXELS rectangle {x},{y} {w}x{h} outside {width}x{height}"));
                }
                let encoding = match c.u16()? {
                    0 => Encoding::Raw,
                    1 => Encoding::Lz4,
                    e => return bad(format!("PIXELS encoding {e}")),
                };
                if c.u16()? != 0 {
                    return bad("PIXELS rectangle reserved field is not 0");
                }
                let n = c.u32()? as usize;
                let data = c.take(n)?.to_vec();
                if encoding == Encoding::Raw && n != w as usize * h as usize * 4 {
                    return bad(format!("PIXELS raw rectangle of {n} bytes for {w}x{h}"));
                }
                rects.push(PixelRect { x, y, w, h, encoding, data });
            }
            c.end()?;
            Ok(Message::Pixels(Pixels { window_id, sequence, width, height, scale_x100, format, rects }))
        }
        TYPE_GOODBYE => {
            let mut c = Cursor { b: payload, what: "GOODBYE" };
            let code = match c.u16()? {
                1 => GoodbyeCode::ProtocolError,
                2 => GoodbyeCode::VersionMismatch,
                3 => GoodbyeCode::BadSecret,
                4 => GoodbyeCode::Busy,
                5 => GoodbyeCode::ShuttingDown,
                n => return bad(format!("GOODBYE code {n}")),
            };
            let n = c.u16()? as usize;
            let reason = utf8(c.take(n)?, "GOODBYE reason")?;
            c.end()?;
            Ok(Message::Goodbye(Goodbye { code, reason }))
        }
        t => bad(format!("unknown frame type {t}")),
    }
}

/// Reads and decodes one frame.
pub fn read_message(r: &mut impl Read) -> Result<Message, Error> {
    let mut h = [0u8; HEADER];
    r.read_exact(&mut h)?;
    let len = u32::from_le_bytes(h[0..4].try_into().unwrap());
    let ty = u16::from_le_bytes(h[4..6].try_into().unwrap());
    let flags = u16::from_le_bytes(h[6..8].try_into().unwrap());
    if len > MAX_PAYLOAD {
        return bad(format!("frame of {len} bytes (limit {MAX_PAYLOAD})"));
    }
    if flags != 0 {
        return bad(format!("frame flags {flags:#x}"));
    }
    let mut p = vec![0u8; len as usize];
    r.read_exact(&mut p)?;
    decode_payload(ty, &p)
}

/// Decodes a whole frame held in memory (fixtures); the bytes must be exactly one frame.
pub fn decode_frame(bytes: &[u8]) -> Result<Message, Error> {
    let mut r = bytes;
    let m = read_message(&mut r)?;
    if !r.is_empty() {
        return bad(format!("{} bytes after the frame", r.len()));
    }
    Ok(m)
}
