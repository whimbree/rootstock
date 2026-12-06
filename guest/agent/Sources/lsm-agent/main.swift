// SPDX-License-Identifier: GPL-2.0-or-later
//
// lsm-agent: streams one macOS app's windows to the LSM host bridge over vsock (proto/spec.md).
//
//   lsm-agent --app BUNDLE_ID [--port 6100] [--secret-file ~/.config/lsm/secret]
//
// Needs Screen Recording for the process (granted to Terminal when started from it).

import AppKit
import Foundation
import LSMProto

let build = "lsm-agent 0.1"

func log(_ s: String) {
	let t = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withTime, .withColonSeparatorInTime])
	FileHandle.standardError.write("\(t) \(s)\n".data(using: .utf8)!)
}

func die(_ s: String) -> Never {
	log("lsm-agent: \(s)")
	exit(1)
}

// MARK: arguments

var bundleID: String?
var port = Wire.agentPort
var secretPath = NSString(string: "~/.config/lsm/secret").expandingTildeInPath
do {
	var it = CommandLine.arguments.dropFirst().makeIterator()
	while let a = it.next() {
		guard let v = it.next() else { die("\(a) needs a value") }
		switch a {
		case "--app": bundleID = v
		case "--port":
			guard let p = UInt32(v) else { die("--port: not a number: \(v)") }
			port = p
		case "--secret-file": secretPath = v
		default: die("unknown argument \(a); usage: lsm-agent --app BUNDLE_ID [--port N] [--secret-file PATH]")
		}
	}
}
guard let bundleID else { die("--app BUNDLE_ID is required (e.g. com.apple.TextEdit)") }

/// spec.md, "Handshake": the file's bytes without one trailing newline.
func readSecret(_ path: String) -> [UInt8] {
	guard var s = FileManager.default.contents(atPath: path).map({ [UInt8]($0) }) else {
		die("cannot read the shared secret \(path)")
	}
	if s.last == 0x0a { s.removeLast() }
	if s.last == 0x0d { s.removeLast() }
	guard !s.isEmpty, s.count <= Wire.maxSecret else { die("\(path): secret must be 1–\(Wire.maxSecret) bytes") }
	return s
}

let secret = readSecret(secretPath)

// Roles and parents come from Accessibility (Accessibility.swift); without the grant every window would be skipped.
guard AXIsProcessTrusted() else {
	die("Accessibility is not granted to this process (System Settings → Privacy & Security → Accessibility)")
}

@Sendable func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
	guard a.count == b.count else { return false }
	return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
}

// MARK: connections

// A command-line tool has no WindowServer connection until AppKit makes one; ScreenCaptureKit needs it
// (CGS_REQUIRE_INIT assertion otherwise, seen with guest/spike/window-probe.swift).
_ = NSApplication.shared

// One bridge at a time (spec.md, "Transport"): a connection claims the slot before its handshake and releases it when
// the handshake fails or its session ends.
let slotLock = NSLock()
var slotTaken = false

@Sendable func releaseSlot() {
	slotLock.lock()
	slotTaken = false
	slotLock.unlock()
}

@Sendable func goodbye(_ fd: Int32, _ code: GoodbyeCode, _ reason: String) {
	log("refusing connection: \(reason)")
	try? writeAll(fd, (try? Message.goodbye(Goodbye(code: code, reason: reason)).encoded()) ?? [])
	close(fd)
}

func serve(_ fd: Int32, cid: UInt32) {
	slotLock.lock()
	let busy = slotTaken
	slotTaken = true
	slotLock.unlock()
	if busy { return goodbye(fd, .busy, "another bridge is connected") }
	var handshakeDone = false
	defer { if !handshakeDone { releaseSlot() } }

	let hello: Message
	do { hello = try readMessage(fd) } catch { return goodbye(fd, .protocolError, "reading HELLO: \(error)") }
	guard case .hello(let h) = hello, h.role == .bridge else {
		return goodbye(fd, .protocolError, "first frame is not a bridge HELLO")
	}
	guard h.major == Wire.major else {
		return goodbye(fd, .versionMismatch, "bridge speaks \(h.major).\(h.minor), agent \(Wire.major).\(Wire.minor)")
	}
	guard constantTimeEqual(h.secret, secret) else { return goodbye(fd, .badSecret, "bad secret") }

	let session = Session(fd: fd, bundleID: bundleID, onEnd: releaseSlot)
	handshakeDone = true
	log("bridge \(h.build) connected from CID \(cid)")
	session.send(.hello(Hello(role: .agent, secret: [], build: build)))
	DispatchQueue.main.async { session.start() }

	while !session.isEnded {
		do {
			switch try readMessage(fd) {
			case .goodbye(let g): session.end("bridge said goodbye: \(g.code) \(g.reason)")
			case .control(let c): log("control from bridge (nothing handles it yet): \(c)")
			case .hello, .pixels:
				session.send(.goodbye(Goodbye(code: .protocolError, reason: "unexpected frame from the bridge")))
				session.end("unexpected frame from the bridge")
			}
		} catch {
			session.end("\(error)")
		}
	}
}

let listener: Int32
do { listener = try vsockListen(port: port) } catch { die("\(error)") }
log("\(build): streaming \(bundleID) on vsock port \(port)")

Thread.detachNewThread {
	while true {
		do {
			let (fd, cid) = try vsockAccept(listener)
			Thread.detachNewThread { serve(fd, cid: cid) }
		} catch {
			die("\(error)")
		}
	}
}

dispatchMain()
