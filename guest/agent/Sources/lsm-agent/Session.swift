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
	/// What input needs per window: its AX element and buttons, its frame, its process.
	private var info: [CGWindowID: (ax: AXWindowInfo, frame: CGRect, pid: pid_t)] = [:]
	private let injector = Injector()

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
		info[id] = nil
		injector.windowClosed(id)
		streams.removeValue(forKey: id)?.stop()
		send(.control(.with { $0.windowClosed = .with { $0.id = id } }))
	}

	fileprivate func windowInfo(_ id: CGWindowID) -> (ax: AXWindowInfo, frame: CGRect, pid: pid_t)? {
		guard let i = info[id] else {
			log("input for window \(id), which isn't streamed (closed meanwhile?): ignored")
			return nil
		}
		return i
	}

	fileprivate func raise(_ id: CGWindowID, _ i: (ax: AXWindowInfo, frame: CGRect, pid: pid_t), force: Bool) {
		injector.raise(id, element: i.ax.element, pid: i.pid, force: force)
	}

	fileprivate func pointer(_ p: Lsm_V0_PointerInput) {
		guard let i = windowInfo(p.window) else { return }
		// Section 2 of the window-model decision: raise before a click, so it hits this window in the guest.
		if p.kind == .press { raise(p.window, i, force: false) }
		injector.pointer(p, origin: i.frame.origin)
	}

	fileprivate func injectorKey(_ k: Lsm_V0_KeyInput) {
		guard windowInfo(k.window) != nil else { return }
		injector.key(k)
	}

	/// Close: AXPress on the real button. Zoom: AXZoomWindow (macOS 26's green button means full screen, which would
	/// make a new Space in the guest; zoom fills the guest display instead).
	fileprivate func pressTitleButton(_ b: Lsm_V0_PressTitleButton) {
		guard let i = windowInfo(b.window) else { return }
		guard let button = i.ax.titleButtons.first(where: { $0.kind == b.kind }) else {
			log("window \(b.window) has no \(b.kind) button")
			return
		}
		let action = b.kind == .zoom ? "AXZoomWindow" : kAXPressAction
		let r = AXUIElementPerformAction(button.element, action as CFString)
		if r != .success { log("window \(b.window): \(action) on \(b.kind) failed: AXError \(r.rawValue)") }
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
		var indicators: [CGRect] = []
		for w in candidates {
			let pid = w.owningApplication?.processID ?? 0
			let axs = axByPid[pid] ?? axWindows(pid: pid)
			axByPid[pid] = axs
			if let ax = axs.first(where: { sameFrame($0.frame, w.frame) }), ax.isSharingIndicator {
				indicators.append(w.frame)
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
				let o = w.frame.origin
				$0.titleButtons = ax.titleButtons.map { b in
					.with {
						$0.kind = b.kind
						$0.rect = relative(b.frame, to: o)
						$0.enabled = b.enabled
					}
				}
				// Windows overlap in the guest, so another window's indicator can lie inside this frame: this window's is the
				// one over all of its own buttons.
				let centres = ax.titleButtons.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
				if !centres.isEmpty, let i = indicators.first(where: { r in centres.allSatisfy { r.contains($0) } }) {
					$0.indicator = relative(i, to: o)
				}
			}
			info[w.windowID] = (ax, w.frame, w.owningApplication?.processID ?? 0)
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

private func relative(_ r: CGRect, to o: CGPoint) -> Lsm_V0_Rect {
	.with {
		$0.x = Int32((r.minX - o.x).rounded())
		$0.y = Int32((r.minY - o.y).rounded())
		$0.width = UInt32(r.width.rounded())
		$0.height = UInt32(r.height.rounded())
	}
}

extension Session {
	/// A control message from the bridge (main queue).
	func control(_ c: Lsm_V0_Control) {
		switch c.msg {
		case .pointer(let p): pointer(p)
		case .key(let k): injectorKey(k)
		case .focus(let f):
			guard let i = windowInfo(f.window) else { return }
			raise(f.window, i, force: true)
		case .pressTitleButton(let b): pressTitleButton(b)
		case .windowState, .windowClosed:
			send(.goodbye(Goodbye(code: .protocolError, reason: "window state from the bridge")))
			end("bridge sent window state")
		case nil:
			break  // spec.md, "Control messages": unknown cases are skipped
		}
	}
}
