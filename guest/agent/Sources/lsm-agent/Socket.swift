// SPDX-License-Identifier: GPL-2.0-or-later
//
// vsock listener and blocking frame I/O. AF_VSOCK, sockaddr_vm and VMADDR_CID_ANY come from <sys/vsock.h> through
// Swift's Darwin module (macOS 13+).

import Darwin
import Foundation
import LSMProto

struct SocketError: Error, CustomStringConvertible {
	let description: String
	init(_ what: String, errno e: Int32 = errno) { description = "\(what): \(String(cString: strerror(e)))" }
	init(message: String) { description = message }
}

/// A listening vsock socket on (any CID, port).
func vsockListen(port: UInt32) throws -> Int32 {
	let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
	guard fd >= 0 else { throw SocketError("socket(AF_VSOCK)") }
	var a = sockaddr_vm()
	a.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
	a.svm_family = sa_family_t(AF_VSOCK)
	a.svm_cid = UInt32(VMADDR_CID_ANY)
	a.svm_port = port
	let r = withUnsafePointer(to: &a) {
		$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) }
	}
	guard r == 0 else { let e = errno; close(fd); throw SocketError("bind vsock port \(port)", errno: e) }
	guard listen(fd, 2) == 0 else { let e = errno; close(fd); throw SocketError("listen", errno: e) }
	return fd
}

/// Accepts one connection; returns its fd and the peer's CID.
func vsockAccept(_ listener: Int32) throws -> (fd: Int32, cid: UInt32) {
	var a = sockaddr_vm()
	var n = socklen_t(MemoryLayout<sockaddr_vm>.size)
	let fd = withUnsafeMutablePointer(to: &a) {
		$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(listener, $0, &n) }
	}
	guard fd >= 0 else { throw SocketError("accept") }
	// A peer that stops reading must not block us forever in write(): SO_NOSIGPIPE turns a closed peer into EPIPE.
	var one: Int32 = 1
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
	return (fd, a.svm_cid)
}

func readExact(_ fd: Int32, _ n: Int) throws -> [UInt8] {
	var buf = [UInt8](repeating: 0, count: n)
	var got = 0
	while got < n {
		let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
		if r == 0 { throw SocketError(message: "connection closed by the peer") }
		if r < 0 {
			if errno == EINTR { continue }
			throw SocketError("read")
		}
		got += r
	}
	return buf
}

func writeAll(_ fd: Int32, _ bytes: [UInt8]) throws {
	var sent = 0
	while sent < bytes.count {
		let r = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + sent, bytes.count - sent) }
		if r < 0 {
			if errno == EINTR { continue }
			throw SocketError("write")
		}
		sent += r
	}
}

func readMessage(_ fd: Int32) throws -> Message {
	let (len, type) = try decodeHeader(try readExact(fd, Wire.headerSize))
	return try decodePayload(type: type, try readExact(fd, len))
}
