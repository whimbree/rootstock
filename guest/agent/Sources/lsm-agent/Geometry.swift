// SPDX-License-Identifier: GPL-2.0-or-later
//
// Rectangle regions for working out which parts of a window are visible on the guest's display.

import CoreGraphics

/// `rects` minus `cut`, as rectangles that don't overlap each other (each input rectangle splits into at most four:
/// the bands above and below `cut`, and the pieces left and right of it).
func subtract(_ rects: [CGRect], _ cut: CGRect) -> [CGRect] {
	rects.flatMap { r -> [CGRect] in
		let i = r.intersection(cut)
		if i.isNull || i.isEmpty { return [r] }
		var out: [CGRect] = []
		if i.minY > r.minY { out.append(CGRect(x: r.minX, y: r.minY, width: r.width, height: i.minY - r.minY)) }
		if i.maxY < r.maxY { out.append(CGRect(x: r.minX, y: i.maxY, width: r.width, height: r.maxY - i.maxY)) }
		if i.minX > r.minX { out.append(CGRect(x: r.minX, y: i.minY, width: i.minX - r.minX, height: i.height)) }
		if i.maxX < r.maxX { out.append(CGRect(x: i.maxX, y: i.minY, width: r.maxX - i.maxX, height: i.height)) }
		return out
	}
}

/// `r` scaled to pixels and grown to whole pixels.
func pixels(_ r: CGRect, _ scale: CGFloat) -> CGRect {
	CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale).integral
}

/// The intersection, or nil if empty.
func clip(_ a: CGRect, _ b: CGRect) -> CGRect? {
	let i = a.intersection(b)
	return i.isNull || i.isEmpty ? nil : i
}
