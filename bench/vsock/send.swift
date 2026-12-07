// SPDX-License-Identifier: GPL-2.0-or-later
// Sends a deterministic byte stream over vsock (port 6200) and prints its SHA-256: argv = MiB [copy-file [write-size]],
// writes of 1 KiB to 4 MiB unless a fixed size is given. See README.md.
// so the receiver can check the transport.
import CryptoKit
import Darwin
import Foundation
let total = Int(CommandLine.arguments[1])! << 20
let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
var a = sockaddr_vm()
a.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size); a.svm_family = sa_family_t(AF_VSOCK)
a.svm_cid = UInt32(VMADDR_CID_ANY); a.svm_port = 6200
var one: Int32 = 1
setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, 4)
precondition(withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
	bind(fd, $0, socklen_t(MemoryLayout<sockaddr_vm>.size)) } } == 0, "bind")
precondition(listen(fd, 1) == 0)
let c = accept(fd, nil, nil)
precondition(c >= 0)
var h = SHA256()
var seed: UInt64 = 0x9E3779B97F4A7C15
var sent = 0
var index = -1
let save: FileHandle? = CommandLine.arguments.count > 2 ? { FileManager.default.createFile(atPath: CommandLine.arguments[2], contents: nil); return FileHandle(forWritingAtPath: CommandLine.arguments[2]) }() : nil
while sent < total {
	index += 1
	seed = seed &* 6364136223846793005 &+ 1442695040888963407
	let fixed = CommandLine.arguments.count > 3 ? Int(CommandLine.arguments[3])! : 0
	let n = min(total - sent, fixed > 0 ? fixed : 1024 + Int(seed >> 42))  // up to 4 MiB, or a fixed size
	var buf = [UInt8](repeating: 0, count: n)
	buf.withUnsafeMutableBytes { b in
		var s = seed
		let words = b.bindMemory(to: UInt64.self)
		for i in 0..<words.count { s ^= s << 13; s ^= s >> 7; s ^= s << 17; words[i] = s }
	}
	h.update(data: buf)
	if let out = save { out.write(Data(buf)) }
	var off = 0
	while off < n {
		let r = buf.withUnsafeBytes { write(c, $0.baseAddress! + off, n - off) }
		precondition(r > 0, "write \(errno)")
		if r != n - off { FileHandle.standardError.write(Data("write #\(index) at \(sent + off): asked \(n - off), wrote \(r)\n".utf8)) }
		off += r
	}
	sent += n
}
close(c)
if CommandLine.arguments.count > 2 { _ = 0 }
print("sent \(sent) bytes, sha256 \(h.finalize().map { String(format: "%02x", $0) }.joined())")
