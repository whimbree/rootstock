// SPDX-License-Identifier: GPL-2.0-or-later
//
// The golden fixtures (proto/fixtures/README.md), with the same values as host/lsm-proto/src/fixtures.rs.

import Foundation
import LSMProto
import Testing

private let fixtureDir = URL(fileURLWithPath: #filePath)
	.deletingLastPathComponent().appendingPathComponent("../../../../proto/fixtures").standardized

private func bytes(_ name: String) throws -> [UInt8] {
	[UInt8](try Data(contentsOf: fixtureDir.appendingPathComponent("\(name).bin")))
}

private let blue8x4: [UInt8] = Array([[UInt8]](repeating: [255, 0, 0, 255], count: 32).joined())

/// (name, values, whether encoding must reproduce the bytes: not for LZ4, where encoders may differ)
private func fixtures() -> [(String, Message, Bool)] {
	var ws = Lsm_V0_WindowState()
	ws.id = 82
	ws.role = .toplevel
	ws.title = "doc.txt"
	ws.frame = .with { $0.x = 242; $0.y = 106; $0.width = 673; $0.height = 439 }
	ws.pid = 820
	ws.bundleID = "com.apple.TextEdit"
	var closed = Lsm_V0_WindowClosed()
	closed.id = 82
	return [
		("hello-bridge", .hello(Hello(role: .bridge, secret: Array("s3cret".utf8), build: "bridge-test")), true),
		("hello-agent", .hello(Hello(role: .agent, secret: [], build: "agent-test")), true),
		("control-window-state", .control(.with { $0.windowState = ws }), true),
		("control-window-closed", .control(.with { $0.windowClosed = closed }), true),
		("control-key", .control(.with {
			$0.key = .with {
				$0.window = 82
				$0.keyCode = 0x08
				$0.down = true
				$0.modifiers = UInt32(Lsm_V0_Modifier.command.rawValue | Lsm_V0_Modifier.shift.rawValue)
			}
		}), true),
		("control-resize", .control(.with {
			$0.resize = .with {
				$0.window = 82
				$0.width = 2560
				$0.height = 1410
			}
		}), true),
		("control-pointer", .control(.with {
			$0.pointer = .with {
				$0.window = 82
				$0.kind = .press
				$0.x = 120.5
				$0.y = 14
			}
		}), true),
		("pixels-raw", .pixels(Pixels(windowID: 82, sequence: 7, width: 4, height: 3, scaleX100: 200,
			rects: [PixelRect(x: 1, y: 1, w: 2, h: 2, encoding: .raw, data: Array(0..<16))])), true),
		("goodbye-bad-secret", .goodbye(Goodbye(code: .badSecret, reason: "bad secret")), true),
	]
}

// Swift Testing, not XCTest: the Command Line Tools ship Testing.framework but no XCTest.
@Suite struct FixtureTests {
	@Test func fixturesRoundTrip() throws {
		for (name, message, exact) in fixtures() {
			let b = try bytes(name)
			#expect(try decodeFrame(b) == message, "\(name): decode")
			if exact { #expect(try message.encoded() == b, "\(name): encode") }
		}
	}

	/// LZ4 from lz4_flex (host) decodes with Apple's COMPRESSION_LZ4_RAW: the two agree on the block format.
	@Test func lz4FixtureDecodes() throws {
		guard case .pixels(let p) = try decodeFrame(try bytes("pixels-lz4")) else { Issue.record("not PIXELS"); return }
		#expect(p.rects[0].encoding == .lz4)
		#expect(try p.rects[0].decode() == blue8x4)
	}

	/// Apple's LZ4 output decodes back to the input; proto/fixtures/lz4-apple-blue-64x64.bin is the same block, which
	/// the host decodes (host/lsm-proto/tests/fixtures.rs).
	@Test func compressRoundTrip() throws {
		let blue = Array([[UInt8]](repeating: [255, 0, 0, 255], count: 64 * 64).joined())
		let r = PixelRect.compressing(x: 0, y: 0, w: 64, h: 64, raw: blue)
		#expect(r.encoding == .lz4)
		#expect(try r.decode() == blue)
		#expect(r.data == [UInt8](try Data(contentsOf: fixtureDir.appendingPathComponent("lz4-apple-blue-64x64.bin"))))
	}

	/// Tiny rectangles stay raw: Apple's LZ4 makes them bigger.
	@Test func tinyRectStaysRaw() {
		#expect(PixelRect.compressing(x: 0, y: 0, w: 8, h: 4, raw: blue8x4).encoding == .raw)
	}

	@Test func rejectsBadFrames() throws {
		var flags = try bytes("hello-bridge")
		flags[6] = 1
		#expect(throws: ProtocolError.self) { try decodeFrame(flags) }
		var outside = try bytes("pixels-raw")
		outside[8 + 24] = 3  // rect x = 3, w = 2 > width 4
		#expect(throws: ProtocolError.self) { try decodeFrame(outside) }
	}
}
