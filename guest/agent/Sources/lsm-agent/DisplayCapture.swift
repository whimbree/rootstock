// SPDX-License-Identifier: GPL-2.0-or-later
//
// One ScreenCaptureKit stream of the guest's display, cut into the streamed windows → PIXELS updates
// (docs/decisions/0003-window-model.md, section 7).
//
// Why the whole display: on macOS 26 a stream of a single window makes WindowServer draw its screen-sharing indicator
// over that window's title-bar buttons, in the capture too; a display stream adds none (measured 2026-12-06,
// docs/notebook/2026-12-06.md). The display only shows what is on top, so for the parts of a window that are
// covered (by another window, or by being off the display) the session takes one-shot snapshots of the window alone
// (`applySnapshot`), which don't trigger the indicator either.
//
// All state below is confined to `queue`, where ScreenCaptureKit delivers frames.

import CoreMedia
import CoreVideo
import Foundation
import LSMProto
import ScreenCaptureKit

/// Where a window is and what of it the display shows, from the main queue's window list.
struct WindowLayout: Equatable {
	/// Global points.
	let frame: CGRect
	/// The parts on the captured display that no other window covers, in points relative to the window.
	let visible: [CGRect]
}

/// One window's current pixels, as last sent to the bridge (premultiplied BGRA, like the capture).
private struct WindowImage {
	let width: Int
	let height: Int
	var data: [UInt8]
	var sequence: UInt32 = 0
	/// Copy everything visible on the next frame (new window, or it moved, or its visible part changed).
	var recopy = true
	/// Alpha of the window's four corner squares, from a snapshot: the display shows what is behind the rounded
	/// corners, so those pixels are cut out with the window's own shape. Nil until the first snapshot.
	var corners: [UInt8]?
	let cornerSize: Int

	init(width: Int, height: Int, scale: CGFloat) {
		self.width = width
		self.height = height
		data = [UInt8](repeating: 0, count: width * height * 4)
		// macOS 26 window corners are well inside 32 points (TextEdit's measure 16; toolbar windows' more).
		cornerSize = min(Int(32 * scale), width / 2, height / 2)
	}

	private func cornerOrigins() -> [(Int, Int)] {
		[(0, 0), (width - cornerSize, 0), (0, height - cornerSize), (width - cornerSize, height - cornerSize)]
	}

	mutating func setCorners(from snapshot: [UInt8]) {
		var m: [UInt8] = []
		m.reserveCapacity(4 * cornerSize * cornerSize)
		for (cx, cy) in cornerOrigins() {
			for y in cy..<(cy + cornerSize) {
				for x in cx..<(cx + cornerSize) { m.append(snapshot[(y * width + x) * 4 + 3]) }
			}
		}
		corners = m
	}

	/// Applies the corner shape to `r` (pixels just copied from the display).
	mutating func mask(_ r: CGRect) {
		guard let corners else { return }
		for (i, (cx, cy)) in cornerOrigins().enumerated() {
			guard let c = clip(r, CGRect(x: cx, y: cy, width: cornerSize, height: cornerSize)) else { continue }
			for y in Int(c.minY)..<Int(c.maxY) {
				for x in Int(c.minX)..<Int(c.maxX) {
					let a = UInt32(corners[i * cornerSize * cornerSize + (y - cy) * cornerSize + (x - cx)])
					if a == 255 { continue }
					let p = (y * width + x) * 4
					for k in 0..<4 { data[p + k] = UInt8(UInt32(data[p + k]) * a / 255) }
				}
			}
		}
	}

	/// The corner squares, for re-sending once the shape is known.
	var cornerRects: [CGRect] {
		cornerOrigins().map { CGRect(x: $0.0, y: $0.1, width: cornerSize, height: cornerSize) }
	}

	mutating func message(_ id: CGWindowID, _ rects: [CGRect], scale: CGFloat) -> Message {
		let pixelRects = rects.map { r -> PixelRect in
			let x = Int(r.minX), y = Int(r.minY), rw = Int(r.width), rh = Int(r.height)
			var raw = [UInt8](repeating: 0, count: rw * rh * 4)
			for row in 0..<rh {
				let src = ((y + row) * width + x) * 4
				raw.replaceSubrange((row * rw * 4)..<((row + 1) * rw * 4), with: data[src..<(src + rw * 4)])
			}
			return PixelRect.compressing(x: UInt32(x), y: UInt32(y), w: UInt32(rw), h: UInt32(rh), raw: raw)
		}
		defer { sequence &+= 1 }
		return .pixels(Pixels(windowID: id, sequence: sequence, width: UInt32(width), height: UInt32(height),
			scaleX100: UInt16((scale * 100).rounded()), rects: pixelRects))
	}
}

// @unchecked: everything mutable is confined to `queue`.
final class DisplayCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
	private let display: SCDisplay
	private let filter: SCContentFilter
	/// Pixels per point.
	let scale: CGFloat
	private weak var session: Session?
	private let queue = DispatchQueue(label: "lsm.capture")
	private var stream: SCStream?

	private var layouts: [CGWindowID: WindowLayout] = [:]
	private var images: [CGWindowID: WindowImage] = [:]
	/// The latest complete frame: kept so a layout change can be applied without waiting for the screen to change.
	private var last: CVPixelBuffer?
	/// Display pixels changed since the last composite.
	private var dirty: [CGRect] = []
	/// PIXELS messages queued and not yet written. While any are, frames only collect dirty rectangles, so a slow
	/// connection skips frames instead of queueing them.
	private var inFlight = 0

	init(display: SCDisplay, session: Session) {
		self.display = display
		self.session = session
		filter = SCContentFilter(display: display, excludingWindows: [])
		scale = CGFloat(filter.pointPixelScale)
	}

	func start() {
		let c = SCStreamConfiguration()
		c.width = Int((display.frame.width * scale).rounded())
		c.height = Int((display.frame.height * scale).rounded())
		c.pixelFormat = kCVPixelFormatType_32BGRA
		c.showsCursor = false
		c.minimumFrameInterval = CMTime(value: 1, timescale: 60)
		c.queueDepth = 5
		let s = SCStream(filter: filter, configuration: c, delegate: self)
		do {
			try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
		} catch {
			session?.end("display capture: addStreamOutput: \(error.localizedDescription)")
			return
		}
		stream = s
		s.startCapture { [weak self] error in
			guard let error else { return }
			self?.session?.end("display capture: startCapture: \(error.localizedDescription) (Screen Recording granted?)")
		}
	}

	func stop() {
		stream?.stopCapture { _ in }
		stream = nil
	}

	func stream(_ stream: SCStream, didStopWithError error: Error) {
		session?.end("display capture stopped: \(error.localizedDescription)")
	}

	/// The streamed windows' places (main queue → here). Windows not in `layout` are dropped.
	func setLayout(_ layout: [CGWindowID: WindowLayout]) {
		queue.async { [self] in
			for id in images.keys where layout[id] == nil { images[id] = nil }
			for (id, l) in layout {
				let w = Int((l.frame.width * scale).rounded()), h = Int((l.frame.height * scale).rounded())
				if let img = images[id], img.width == w, img.height == h {
					if layouts[id] != l { images[id]!.recopy = true }
				} else {
					images[id] = WindowImage(width: w, height: h, scale: scale)
				}
			}
			layouts = layout
			composite()
		}
	}

	func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
		// SCStreamFrameInfo (SCStream.h): only .complete frames carry new pixels; .idle repeats the last one.
		guard type == .screen, sb.isValid,
			let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
			let info = atts.first, let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
			let px = sb.imageBuffer
		else { return }
		last = px
		// Dirty rectangles are in the frame's pixels (the frame is the display at `scale`).
		dirty += ((info[.dirtyRects] as? [NSDictionary]) ?? []).compactMap { CGRect(dictionaryRepresentation: $0) }
		// Their union is a superset, which is safe: it is only intersected with what each window shows.
		if dirty.count > 64 { dirty = [dirty.dropFirst().reduce(dirty[0]) { $0.union($1) }] }
		composite()
	}

	private func composite() {
		guard inFlight == 0, let buf = last else { return }
		let changed = dirty
		dirty = []
		CVPixelBufferLockBaseAddress(buf, .readOnly)
		defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
		guard let base = CVPixelBufferGetBaseAddress(buf) else { return }
		let stride = CVPixelBufferGetBytesPerRow(buf)
		let screen = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buf), height: CVPixelBufferGetHeight(buf))
		var out: [Message] = []
		for (id, l) in layouts {
			guard var img = images[id] else { continue }
			// The window's top-left in frame pixels.
			let ox = ((l.frame.minX - display.frame.minX) * scale).rounded()
			let oy = ((l.frame.minY - display.frame.minY) * scale).rounded()
			let bounds = CGRect(x: 0, y: 0, width: img.width, height: img.height)
			let onScreen = screen.offsetBy(dx: -ox, dy: -oy)
			let visible = l.visible.compactMap { clip(pixels($0, scale), bounds).flatMap { clip($0, onScreen) } }
			var rects: [CGRect]
			if img.recopy {
				rects = visible
			} else {
				// One rectangle per visible part: the union of what changed in it.
				rects = visible.compactMap { v in
					let hits = changed.compactMap { clip($0.offsetBy(dx: -ox, dy: -oy).integral, v) }
					return hits.first.map { hits.dropFirst().reduce($0) { $0.union($1) } }
				}
			}
			img.recopy = false
			guard !rects.isEmpty else {
				images[id] = img
				continue
			}
			img.data.withUnsafeMutableBytes { dst in
				for r in rects {
					let rowBytes = Int(r.width) * 4
					for row in Int(r.minY)..<Int(r.maxY) {
						memcpy(dst.baseAddress! + (row * img.width + Int(r.minX)) * 4,
							base + (Int(oy) + row) * stride + (Int(ox) + Int(r.minX)) * 4, rowBytes)
					}
				}
			}
			rects.forEach { img.mask($0) }
			out.append(img.message(id, rects, scale: scale))
			images[id] = img
		}
		send(out)
	}

	/// A snapshot of one window alone (premultiplied BGRA, the window's size in pixels): takes its covered parts,
	/// tile by tile where they differ from what was sent, and its corner shape.
	func applySnapshot(_ id: CGWindowID, data: [UInt8], width: Int, height: Int) {
		queue.async { [self] in
			guard var img = images[id], let l = layouts[id] else { return }
			guard img.width == width, img.height == height else { return }  // resized meanwhile; the next one fits
			var rects: [CGRect] = []
			let bounds = CGRect(x: 0, y: 0, width: width, height: height)
			if img.corners == nil {
				img.setCorners(from: data)
				// Visible corner pixels were copied before the shape was known.
				for r in img.cornerRects { img.mask(r) }
				rects += img.cornerRects
			}
			let ox = ((l.frame.minX - display.frame.minX) * scale).rounded()
			let oy = ((l.frame.minY - display.frame.minY) * scale).rounded()
			let screen = CGRect(x: 0, y: 0, width: display.frame.width * scale, height: display.frame.height * scale)
			let onScreen = screen.offsetBy(dx: -ox, dy: -oy)
			let visible = l.visible.compactMap { clip(pixels($0, scale), bounds).flatMap { clip($0, onScreen) } }
			let covered = visible.reduce([bounds]) { subtract($0, $1) }
			let tile = 32
			for c in covered {
				for ty in Swift.stride(from: Int(c.minY), to: Int(c.maxY), by: tile) {
					for tx in Swift.stride(from: Int(c.minX), to: Int(c.maxX), by: tile) {
						let t = CGRect(x: tx, y: ty, width: min(tile, Int(c.maxX) - tx), height: min(tile, Int(c.maxY) - ty))
						var differs = false
						for y in Int(t.minY)..<Int(t.maxY) {
							let p = (y * width + Int(t.minX)) * 4, n = Int(t.width) * 4
							if !img.data[p..<(p + n)].elementsEqual(data[p..<(p + n)]) {
								differs = true
								break
							}
						}
						guard differs else { continue }
						for y in Int(t.minY)..<Int(t.maxY) {
							let p = (y * width + Int(t.minX)) * 4, n = Int(t.width) * 4
							img.data.replaceSubrange(p..<(p + n), with: data[p..<(p + n)])
						}
						rects.append(t)
					}
				}
			}
			guard !rects.isEmpty else {
				images[id] = img
				return
			}
			let m = img.message(id, rects, scale: scale)
			images[id] = img
			send([m])
		}
	}

	private func send(_ messages: [Message]) {
		for m in messages {
			inFlight += 1
			session?.send(m) { [weak self] in
				guard let self else { return }
				self.queue.async {
					self.inFlight -= 1
					if self.inFlight == 0 { self.composite() }
				}
			}
		}
	}
}
