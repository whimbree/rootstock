// SPDX-License-Identifier: GPL-2.0-or-later
//
// One connected bridge: tracks the chosen app's windows and streams them (docs/decisions/0003-window-model.md).
// Window bookkeeping runs on the main queue; frames are written by one serial send queue.

import Darwin
import Foundation
import LSMProto
import ScreenCaptureKit

// @unchecked: shared state is behind endLock or confined to the main queue / send queue, as marked.
final class Session: @unchecked Sendable {
	let fd: Int32
	private let bundleID: String
	private let sendQueue = DispatchQueue(label: "lsm.send")
	private let endLock = NSLock()
	private var ended = false
	private let onEnd: () -> Void

	// Main queue only.
	private var timer: DispatchSourceTimer?
	private var streams: [CGWindowID: WindowStream] = [:]
	private var states: [CGWindowID: Lsm_V0_WindowState] = [:]
	/// Windows skipped because Accessibility doesn't list them (logged once each).
	private var skipped: Set<CGWindowID> = []

	init(fd: Int32, bundleID: String, onEnd: @escaping () -> Void) {
		self.fd = fd
		self.bundleID = bundleID
		self.onEnd = onEnd
	}

	var isEnded: Bool {
		endLock.lock()
		defer { endLock.unlock() }
		return ended
	}

	/// Queues one frame; `done` runs on the send queue once it is written (or the session has ended).
	func send(_ m: Message, done: (() -> Void)? = nil) {
		let bytes: [UInt8]
		do { bytes = try m.encoded() } catch {
			end("encoding a frame: \(error)")
			return
		}
		sendQueue.async {
			defer { done?() }
			guard !self.isEnded else { return }
			do { try writeAll(self.fd, bytes) } catch { self.end("\(error)") }
		}
	}

	/// Ends the session once: stops every stream, closes the socket (after queued writes), calls onEnd.
	func end(_ reason: String) {
		endLock.lock()
		if ended {
			endLock.unlock()
			return
		}
		ended = true
		endLock.unlock()
		log("session ended: \(reason)")
		shutdown(fd, SHUT_RDWR)  // wakes the reader thread
		DispatchQueue.main.async {
			self.timer?.cancel()
			self.streams.values.forEach { $0.stop() }
			self.streams = [:]
			self.sendQueue.async { Darwin.close(self.fd) }
			self.onEnd()
		}
	}

	func start() {
		let t = DispatchSource.makeTimerSource(queue: .main)
		t.schedule(deadline: .now(), repeating: .milliseconds(500))
		t.setEventHandler { [weak self] in self?.refresh() }
		t.resume()
		timer = t
	}

	/// A window's capture failed: say so and treat the window as closed (it usually is: it vanished between listing
	/// and capture).
	func streamFailed(_ id: CGWindowID, _ what: String) {
		log("window \(id): \(what)")
		DispatchQueue.main.async { self.close(id) }
	}

	private func close(_ id: CGWindowID) {
		guard states.removeValue(forKey: id) != nil else { return }
		streams.removeValue(forKey: id)?.stop()
		send(.control(.with { $0.windowClosed = .with { $0.id = id } }))
	}

	private func refresh() {
		SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
			DispatchQueue.main.async {
				guard !self.isEnded else { return }
				guard let content else {
					self.end("SCShareableContent: \(error?.localizedDescription ?? "no content") (Screen Recording granted?)")
					return
				}
				self.update(content.windows)
			}
		}
	}

	private func update(_ all: [SCWindow]) {
		// Normal-level windows of one app that Accessibility lists as windows or sheets, minus the screen-sharing
		// indicators our capture adds (AXWindowInfo.isSharingIndicator).
		let candidates = all.filter {
			$0.owningApplication?.bundleIdentifier == bundleID && $0.windowLayer == 0 && $0.frame.width >= 1
				&& $0.frame.height >= 1
		}
		var axByPid: [pid_t: [AXWindowInfo]] = [:]
		var windows: [(SCWindow, AXWindowInfo)] = []
		for w in candidates {
			let pid = w.owningApplication?.processID ?? 0
			let axs = axByPid[pid] ?? axWindows(pid: pid)
			axByPid[pid] = axs
			if let ax = axs.first(where: { sameFrame($0.frame, w.frame) }), ax.isSharingIndicator {
				if skipped.insert(w.windowID).inserted { log("window \(w.windowID): skipped, screen-sharing indicator") }
			} else if let ax = axs.first(where: { sameFrame($0.frame, w.frame) }) {
				windows.append((w, ax))
				skipped.remove(w.windowID)
			} else if skipped.insert(w.windowID).inserted {
				log("window \(w.windowID): skipped, no Accessibility window at \(w.frame) (\"\(w.title ?? "")\")")
			}
		}
		let seen = Set(windows.map(\.0.windowID))
		for id in Set(streams.keys).union(states.keys) where !seen.contains(id) { close(id) }
		for (w, ax) in windows {
			if ax.role == .unspecified, !skipped.contains(w.windowID), states[w.windowID] == nil {
				log("window \(w.windowID): Accessibility subrole not in the role table; shown as a toplevel")
			}
			let parent = ax.parentFrame.flatMap { pf in windows.first { sameFrame($0.0.frame, pf) }?.0.windowID } ?? 0
			let state = Lsm_V0_WindowState.with {
				$0.id = w.windowID
				$0.role = ax.role == .unspecified ? .toplevel : ax.role
				$0.parent = parent
				// AX titles stay current; CG/SCK titles can lag (same decision, spike results).
				$0.title = ax.title.isEmpty ? (w.title ?? "") : ax.title
				$0.frame = .with {
					$0.x = Int32(w.frame.minX)
					$0.y = Int32(w.frame.minY)
					$0.width = UInt32(w.frame.width)
					$0.height = UInt32(w.frame.height)
				}
				$0.pid = w.owningApplication?.processID ?? 0
				$0.bundleID = bundleID
			}
			let old = states[w.windowID]
			if old == state { continue }
			states[w.windowID] = state
			send(.control(.with { $0.windowState = state }))
			// A sheet is drawn in its parent's capture, attached as macOS shows it; capturing the sheet alone gives a
			// shrunken copy of parent + sheet (macOS 26.7.3, TextEdit's Save sheet). So sheets get state, no stream.
			if state.role == .sheet {
				if old == nil { log("window \(w.windowID): sheet \"\(state.title)\" of \(parent), drawn in its parent") }
				continue
			}
			if let s = streams[w.windowID] {
				if old?.frame.width != state.frame.width || old?.frame.height != state.frame.height { s.resize(w.frame) }
			} else {
				log("window \(w.windowID): \(state.role) \"\(state.title)\" \(Int(w.frame.width))x\(Int(w.frame.height))\(parent == 0 ? "" : " parent \(parent)")")
				let s = WindowStream(window: w, session: self)
				streams[w.windowID] = s
				s.start(w)
			}
		}
	}
}
