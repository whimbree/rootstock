// SPDX-License-Identifier: GPL-2.0-or-later
//
// proto/keymap.tsv's macOS columns agree with HIToolbox Events.h (the Linux columns are checked on the host,
// host/lsm-proto/tests/keymap.rs).

import Foundation
import Testing

private let tsv = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
	.appendingPathComponent("../../../../proto/keymap.tsv").standardized

@Test func macCodesMatchEventsH() throws {
	let rows = try String(contentsOf: tsv, encoding: .utf8).split(separator: "\n")
		.filter { !$0.hasPrefix("#") && !$0.isEmpty }.map { $0.split(separator: "\t") }
	#expect(rows.count == macKeyCodes.count)
	for r in rows {
		let name = String(r[2]), code = Int(r[3].dropFirst(2), radix: 16)
		#expect(macKeyCodes[name] == code, "\(name): table has \(r[3])")
	}
}
