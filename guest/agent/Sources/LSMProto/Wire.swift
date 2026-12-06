// SPDX-License-Identifier: GPL-2.0-or-later
//
// The LSM wire protocol (proto/spec.md): frames, handshake, pixels, goodbye. Mirrors host/lsm-proto/src/lib.rs; both
// test against proto/fixtures.

import Compression
import Foundation
import SwiftProtobuf

public enum Wire {
	public static let magic: [UInt8] = Array("LSM0".utf8)
	public static let major: UInt16 = 0
	public static let minor: UInt16 = 1
	/// spec.md, "Frame".
	public static let maxPayload: UInt32 = 64 << 20
	public static let maxSecret = 256
	public static let maxBuild = 256
	/// spec.md, "Transport".
	public static let agentPort: UInt32 = 6100
	public static let headerSize = 8
	public static let formatBGRA8: UInt16 = 1
}

public struct ProtocolError: Error, CustomStringConvertible {
	public let description: String
	public init(_ d: String) { description = d }
}

public enum PeerRole: UInt16 { case agent = 1, bridge = 2 }

public struct Hello: Equatable {
	public var major: UInt16, minor: UInt16, role: PeerRole, secret: [UInt8], build: String
	public init(major: UInt16 = Wire.major, minor: UInt16 = Wire.minor, role: PeerRole, secret: [UInt8], build: String) {
		self.major = major; self.minor = minor; self.role = role; self.secret = secret; self.build = build
	}
}

public enum PixelEncoding: UInt16 { case raw = 0, lz4 = 1 }

public struct PixelRect: Equatable {
	public var x: UInt32, y: UInt32, w: UInt32, h: UInt32, encoding: PixelEncoding, data: [UInt8]
	public init(x: UInt32, y: UInt32, w: UInt32, h: UInt32, encoding: PixelEncoding, data: [UInt8]) {
		self.x = x; self.y = y; self.w = w; self.h = h; self.encoding = encoding; self.data = data
	}

	/// Raw BGRA bytes for a rectangle, LZ4-compressed when that is smaller (spec.md, "Pixels": encoding 1 is the LZ4
	/// block format, which Apple's COMPRESSION_LZ4_RAW reads and writes — compression.h).
	public static func compressing(x: UInt32, y: UInt32, w: UInt32, h: UInt32, raw: [UInt8]) -> PixelRect {
		// Apple's encoder returns 0 (failure) unless the destination has room well beyond the output it writes: on
		// macOS 26.7.3, 128 identical bytes compress to 130 but need a 1152-byte buffer; 256 need more than 256 + 64.
		// Hence input + 1 KiB, and raw whenever LZ4 isn't smaller.
		var out = [UInt8](repeating: 0, count: raw.count + 1024)
		let n = raw.withUnsafeBufferPointer { src in
			out.withUnsafeMutableBufferPointer { dst in
				compression_encode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil, COMPRESSION_LZ4_RAW)
			}
		}
		if n == 0 || n >= raw.count { return PixelRect(x: x, y: y, w: w, h: h, encoding: .raw, data: raw) }
		return PixelRect(x: x, y: y, w: w, h: h, encoding: .lz4, data: Array(out[..<n]))
	}

	/// The rectangle's BGRA bytes, w × h × 4 of them.
	public func decode() throws -> [UInt8] {
		let size = Int(w) * Int(h) * 4
		switch encoding {
		case .raw:
			guard data.count == size else { throw ProtocolError("raw rectangle of \(data.count) bytes for \(w)x\(h)") }
			return data
		case .lz4:
			var out = [UInt8](repeating: 0, count: size)
			let n = data.withUnsafeBufferPointer { src in
				out.withUnsafeMutableBufferPointer { dst in
					compression_decode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil, COMPRESSION_LZ4_RAW)
				}
			}
			guard n == size else { throw ProtocolError("LZ4 rectangle decodes to \(n) bytes, expected \(size)") }
			return out
		}
	}
}

public struct Pixels: Equatable {
	public var windowID: UInt32, sequence: UInt32, width: UInt32, height: UInt32, scaleX100: UInt16, format: UInt16
	public var rects: [PixelRect]
	public init(windowID: UInt32, sequence: UInt32, width: UInt32, height: UInt32, scaleX100: UInt16,
		format: UInt16 = Wire.formatBGRA8, rects: [PixelRect])
	{
		self.windowID = windowID; self.sequence = sequence; self.width = width; self.height = height
		self.scaleX100 = scaleX100; self.format = format; self.rects = rects
	}
}

public enum GoodbyeCode: UInt16 {
	case protocolError = 1, versionMismatch = 2, badSecret = 3, busy = 4, shuttingDown = 5
}

public struct Goodbye: Equatable {
	public var code: GoodbyeCode, reason: String
	public init(code: GoodbyeCode, reason: String) { self.code = code; self.reason = reason }
}

public enum Message: Equatable {
	case hello(Hello)
	case control(Lsm_V0_Control)
	case pixels(Pixels)
	case goodbye(Goodbye)
}

private enum FrameType: UInt16 { case hello = 1, control = 2, pixels = 3, goodbye = 4 }

// MARK: encoding

private extension Array where Element == UInt8 {
	mutating func put16(_ v: UInt16) { append(contentsOf: [UInt8(v & 0xff), UInt8(v >> 8)]) }
	mutating func put32(_ v: UInt32) { for s in stride(from: 0, to: 32, by: 8) { append(UInt8((v >> UInt32(s)) & 0xff)) } }
}

extension Message {
	/// The whole frame (header + payload).
	public func encoded() throws -> [UInt8] {
		var p: [UInt8] = []
		let type: FrameType
		switch self {
		case .hello(let h):
			precondition(h.secret.count <= Wire.maxSecret && h.build.utf8.count <= Wire.maxBuild)
			p += Wire.magic
			p.put16(h.major); p.put16(h.minor); p.put16(h.role.rawValue)
			p.put16(UInt16(h.secret.count)); p += h.secret
			p.put16(UInt16(h.build.utf8.count)); p += Array(h.build.utf8)
			type = .hello
		case .control(let c):
			p = try Array(c.serializedBytes() as [UInt8])
			type = .control
		case .pixels(let px):
			p.put32(px.windowID); p.put32(px.sequence); p.put32(px.width); p.put32(px.height)
			p.put16(px.scaleX100); p.put16(px.format); p.put16(UInt16(px.rects.count)); p.put16(0)
			for r in px.rects {
				p.put32(r.x); p.put32(r.y); p.put32(r.w); p.put32(r.h)
				p.put16(r.encoding.rawValue); p.put16(0); p.put32(UInt32(r.data.count)); p += r.data
			}
			type = .pixels
		case .goodbye(let g):
			p.put16(g.code.rawValue); p.put16(UInt16(g.reason.utf8.count)); p += Array(g.reason.utf8)
			type = .goodbye
		}
		precondition(p.count <= Int(Wire.maxPayload), "frame over the 64 MiB limit")
		var f: [UInt8] = []
		f.reserveCapacity(Wire.headerSize + p.count)
		f.put32(UInt32(p.count)); f.put16(type.rawValue); f.put16(0)
		return f + p
	}
}

// MARK: decoding

private struct Reader {
	var b: ArraySlice<UInt8>
	let what: String
	mutating func take(_ n: Int) throws -> [UInt8] {
		guard b.count >= n else { throw ProtocolError("\(what) payload ends early") }
		defer { b = b.dropFirst(n) }
		return Array(b.prefix(n))
	}
	mutating func u16() throws -> UInt16 { let t = try take(2); return UInt16(t[0]) | UInt16(t[1]) << 8 }
	mutating func u32() throws -> UInt32 { try take(4).reversed().reduce(0) { $0 << 8 | UInt32($1) } }
	func end() throws { if !b.isEmpty { throw ProtocolError("\(what) payload has \(b.count) trailing bytes") } }
}

private func utf8(_ b: [UInt8], _ what: String) throws -> String {
	guard let s = String(bytes: b, encoding: .utf8) else { throw ProtocolError("\(what) is not UTF-8") }
	return s
}

/// The 8-byte frame header: payload length and type. Checks the limits of spec.md, "Frame".
public func decodeHeader(_ h: [UInt8]) throws -> (length: Int, type: UInt16) {
	var r = Reader(b: h[...], what: "header")
	let len = try r.u32(), type = try r.u16(), flags = try r.u16()
	guard len <= Wire.maxPayload else { throw ProtocolError("frame of \(len) bytes (limit \(Wire.maxPayload))") }
	guard flags == 0 else { throw ProtocolError("frame flags \(flags)") }
	return (Int(len), type)
}

public func decodePayload(type: UInt16, _ payload: [UInt8]) throws -> Message {
	guard let t = FrameType(rawValue: type) else { throw ProtocolError("unknown frame type \(type)") }
	switch t {
	case .hello:
		var r = Reader(b: payload[...], what: "HELLO")
		guard try r.take(4) == Wire.magic else { throw ProtocolError("HELLO magic is not LSM0") }
		let major = try r.u16(), minor = try r.u16(), roleRaw = try r.u16()
		guard let role = PeerRole(rawValue: roleRaw) else { throw ProtocolError("HELLO role \(roleRaw)") }
		let ns = Int(try r.u16())
		guard ns <= Wire.maxSecret else { throw ProtocolError("HELLO secret of \(ns) bytes") }
		let secret = try r.take(ns)
		let nb = Int(try r.u16())
		guard nb <= Wire.maxBuild else { throw ProtocolError("HELLO build of \(nb) bytes") }
		let build = try utf8(try r.take(nb), "HELLO build")
		try r.end()
		return .hello(Hello(major: major, minor: minor, role: role, secret: secret, build: build))
	case .control:
		do { return .control(try Lsm_V0_Control(serializedBytes: payload)) } catch {
			throw ProtocolError("CONTROL: \(error)")
		}
	case .pixels:
		var r = Reader(b: payload[...], what: "PIXELS")
		let id = try r.u32(), seq = try r.u32(), width = try r.u32(), height = try r.u32()
		let scale = try r.u16(), format = try r.u16(), count = try r.u16()
		guard format == Wire.formatBGRA8 else { throw ProtocolError("PIXELS format \(format)") }
		guard count > 0 else { throw ProtocolError("PIXELS without rectangles") }
		guard try r.u16() == 0 else { throw ProtocolError("PIXELS reserved field is not 0") }
		var rects: [PixelRect] = []
		for _ in 0..<count {
			let x = try r.u32(), y = try r.u32(), w = try r.u32(), h = try r.u32()
			guard w > 0, h > 0, UInt64(x) + UInt64(w) <= UInt64(width), UInt64(y) + UInt64(h) <= UInt64(height) else {
				throw ProtocolError("PIXELS rectangle \(x),\(y) \(w)x\(h) outside \(width)x\(height)")
			}
			let encRaw = try r.u16()
			guard let enc = PixelEncoding(rawValue: encRaw) else { throw ProtocolError("PIXELS encoding \(encRaw)") }
			guard try r.u16() == 0 else { throw ProtocolError("PIXELS rectangle reserved field is not 0") }
			let n = Int(try r.u32())
			let data = try r.take(n)
			if enc == .raw && n != Int(w) * Int(h) * 4 {
				throw ProtocolError("PIXELS raw rectangle of \(n) bytes for \(w)x\(h)")
			}
			rects.append(PixelRect(x: x, y: y, w: w, h: h, encoding: enc, data: data))
		}
		try r.end()
		return .pixels(Pixels(windowID: id, sequence: seq, width: width, height: height, scaleX100: scale,
			format: format, rects: rects))
	case .goodbye:
		var r = Reader(b: payload[...], what: "GOODBYE")
		let raw = try r.u16()
		guard let code = GoodbyeCode(rawValue: raw) else { throw ProtocolError("GOODBYE code \(raw)") }
		let n = Int(try r.u16())
		let reason = try utf8(try r.take(n), "GOODBYE reason")
		try r.end()
		return .goodbye(Goodbye(code: code, reason: reason))
	}
}

/// Decodes a whole frame held in memory (fixtures); the bytes must be exactly one frame.
public func decodeFrame(_ bytes: [UInt8]) throws -> Message {
	guard bytes.count >= Wire.headerSize else { throw ProtocolError("frame shorter than its header") }
	let (len, type) = try decodeHeader(Array(bytes[..<Wire.headerSize]))
	guard bytes.count == Wire.headerSize + len else {
		throw ProtocolError("frame of \(bytes.count) bytes, header says \(Wire.headerSize + len)")
	}
	return try decodePayload(type: type, Array(bytes[Wire.headerSize...]))
}
