// SPDX-License-Identifier: GPL-2.0-or-later
//
// One window's ScreenCaptureKit stream → PIXELS updates (proto/spec.md, "Pixels").

import CoreMedia
import CoreVideo
import Foundation
import LSMProto
import ScreenCaptureKit

// @unchecked: frame state is confined to `queue`, inFlight is behind `flight`.
final class WindowStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
	let id: CGWindowID
	private weak var session: Session?
	private let queue: DispatchQueue
	private var stream: SCStream?
	private var scale: CGFloat = 1

	// Only on `queue` (ScreenCaptureKit delivers frames there).
	private var sequence: UInt32 = 0
	private var needFull = true
	private var lastSize = (0, 0)
	private var loggedFrames = 0

	// One PIXELS frame per window in flight: a frame arriving while the previous is still being written is dropped,
	// and the next one sent is the whole window, so nothing is lost (only skipped).
	private let flight = NSLock()
	private var inFlight = false

	init(window: SCWindow, session: Session) {
		id = window.windowID
		self.session = session
		queue = DispatchQueue(label: "lsm.window.\(window.windowID)")
	}

	private func configuration(for frame: CGRect) -> SCStreamConfiguration {
		let c = SCStreamConfiguration()
		c.width = max(1, Int((frame.width * scale).rounded()))
		c.height = max(1, Int((frame.height * scale).rounded()))
		c.pixelFormat = kCVPixelFormatType_32BGRA
		c.showsCursor = false
		c.ignoreShadowsSingleWindow = true
		// Guest positions don't matter on Linux, so a window partly off the guest screen is captured whole.
		c.ignoreGlobalClipSingleWindow = true
		c.minimumFrameInterval = CMTime(value: 1, timescale: 60)
		c.queueDepth = 4
		return c
	}

	func start(_ window: SCWindow) {
		let filter = SCContentFilter(desktopIndependentWindow: window)
		scale = CGFloat(filter.pointPixelScale)
		let s = SCStream(filter: filter, configuration: configuration(for: window.frame), delegate: self)
		do {
			try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
		} catch {
			session?.streamFailed(id, "addStreamOutput: \(error.localizedDescription)")
			return
		}
		stream = s
		s.startCapture { [weak self] error in
			guard let self, let error else { return }
			self.session?.streamFailed(self.id, "startCapture: \(error.localizedDescription)")
		}
	}

	/// The window's size changed: capture at the new size; the next update is the whole window.
	func resize(_ frame: CGRect) {
		stream?.updateConfiguration(configuration(for: frame)) { [weak self] error in
			guard let self, let error else { return }
			self.session?.streamFailed(self.id, "updateConfiguration: \(error.localizedDescription)")
		}
		queue.async { self.needFull = true }
	}

	func stop() {
		stream?.stopCapture { _ in }
		stream = nil
	}

	func stream(_ stream: SCStream, didStopWithError error: Error) {
		session?.streamFailed(id, "stream stopped: \(error.localizedDescription)")
	}

	func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
		// SCStreamFrameInfo (SCStream.h): only .complete frames carry new pixels; .idle repeats the last one.
		guard type == .screen, sb.isValid,
			let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
			let info = atts.first, let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
			let px = sb.imageBuffer
		else { return }

		flight.lock()
		let busy = inFlight
		flight.unlock()
		if busy {
			needFull = true
			return
		}

		CVPixelBufferLockBaseAddress(px, .readOnly)
		defer { CVPixelBufferUnlockBaseAddress(px, .readOnly) }
		let w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px), stride = CVPixelBufferGetBytesPerRow(px)
		guard let base = CVPixelBufferGetBaseAddress(px) else { return }
		let full = CGRect(x: 0, y: 0, width: w, height: h)

		let dirty = ((info[.dirtyRects] as? [NSDictionary]) ?? []).compactMap { CGRect(dictionaryRepresentation: $0) }
		if loggedFrames < 3 {
			loggedFrames += 1
			log("window \(id): frame \(w)x\(h) scale \(scale), dirty \(dirty.map { "\($0)" })")
		}
		var rects: [CGRect]
		if needFull || lastSize != (w, h) {
			rects = [full]
			needFull = false
			lastSize = (w, h)
		} else {
			rects = dirty.map { $0.integral.intersection(full) }.filter { !$0.isEmpty }
			if rects.isEmpty { return }
			// Many small rectangles cost more in headers than their bounding box costs in pixels.
			if rects.count > 32 { rects = [rects.dropFirst().reduce(rects[0]) { $0.union($1) }] }
		}

		let pixelRects = rects.map { r -> PixelRect in
			let x = Int(r.minX), y = Int(r.minY), rw = Int(r.width), rh = Int(r.height)
			var raw = [UInt8](repeating: 0, count: rw * rh * 4)
			raw.withUnsafeMutableBytes { dst in
				for row in 0..<rh {
					memcpy(dst.baseAddress! + row * rw * 4, base + (y + row) * stride + x * 4, rw * 4)
				}
			}
			return PixelRect.compressing(x: UInt32(x), y: UInt32(y), w: UInt32(rw), h: UInt32(rh), raw: raw)
		}
		let msg = Message.pixels(Pixels(windowID: id, sequence: sequence, width: UInt32(w), height: UInt32(h),
			scaleX100: UInt16((scale * 100).rounded()), rects: pixelRects))
		sequence &+= 1

		flight.lock()
		inFlight = true
		flight.unlock()
		session?.send(msg) { [weak self] in
			guard let self else { return }
			self.flight.lock()
			self.inFlight = false
			self.flight.unlock()
		}
	}
}
