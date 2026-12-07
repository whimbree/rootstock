// SPDX-License-Identifier: GPL-2.0-or-later
//
// One connected bridge: tracks the chosen app's windows, captures them (DisplayCapture) and injects the bridge's
// input (Injector) (docs/decisions/0003-window-model.md). Window bookkeeping runs on the main queue; frames are
// written by one serial send queue.
//
// Three timers on the main queue:
// - every 500 ms, ScreenCaptureKit's window list: windows appear and close, titles and buttons are refreshed, new
//   windows are placed;
// - every 100 ms, the window stack (CGWindowListCopyWindowInfo, 0.3 ms): frames and which parts are covered;
// - every 200 ms, one snapshot of a covered or new window (about 38 ms each in the macOS 26 VM), so covered windows
//   still update, a few times a second.

import AppKit
import Darwin
import Foundation
import LSMProto
import ScreenCaptureKit

/// A streamed window (main queue).
private struct Tracked {
	var ax: AXUIElement
	var role: Lsm_V0_Role
	var parent: CGWindowID
	var pid: pid_t
	var title: String
	var buttons: [AXTitleButton]
	/// Global points, from the window stack.
	var frame: CGRect
	/// Nil for a menu until SCShareableContent lists it (menus are found in the window stack first, which is faster).
	var sc: SCWindow?
	/// The size placement last saw, and how many moves it has made at that size: a window the app moves back is
	/// placed again, up to three times per size, so the agent never fights the app.
	var placedFor: CGSize?
	var placements = 0
	/// System uptime of the last snapshot; 0 = none yet (a new window gets one first, for its corner shape).
	var snapshotAt: TimeInterval = 0
	/// Some of it isn't on the display.
	var covered = false
}

// @unchecked: shared state is behind endLock or confined to the main queue / send queue, as marked.
final class Session: @unchecked Sendable {
	let fd: Int32
	private let bundleID: String
	private let sendQueue = DispatchQueue(label: "lsm.send")
	private let endLock = NSLock()
	private var ended = false
	private let onEnd: () -> Void

	// Main queue only.
	private var timers: [DispatchSourceTimer] = []
	private var capture: DisplayCapture?
	/// The captured display, global points.
	private var display = CGRect.zero
	private var tracked: [CGWindowID: Tracked] = [:]
	private var states: [CGWindowID: Lsm_V0_WindowState] = [:]
	/// Windows skipped because Accessibility doesn't list them (logged once each).
	private var skipped: Set<CGWindowID> = []
	private var snapshotting = false
	private let injector = Injector()
	/// A room's size: the host's largest monitor width by its largest monitor height (HostOutputs), so a window
	/// maximized on any monitor fits its room. Nil until the bridge says.
	private var roomSize: CGSize?
	/// Each toplevel's room (an index into `rooms(in:)`).
	private var roomOf: [CGWindowID: Int] = [:]
	/// The latest Resize per window, not yet applied: a drag sends many, and each AXSize waits for the app, so only
	/// the newest is applied.
	private var pendingResize: [CGWindowID: Lsm_V0_Resize] = [:]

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
			done?()
			return
		}
		sendQueue.async {
			defer { done?() }
			guard !self.isEnded else { return }
			do { try writeAll(self.fd, bytes) } catch { self.end("\(error)") }
		}
	}

	/// Ends the session once: stops the capture, closes the socket (after queued writes), calls onEnd.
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
			self.timers.forEach { $0.cancel() }
			self.capture?.stop()
			self.capture = nil
			self.sendQueue.async { Darwin.close(self.fd) }
			self.onEnd()
		}
	}

	func start() {
		SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
			DispatchQueue.main.async {
				guard !self.isEnded else { return }
				guard let content else {
					self.end("SCShareableContent: \(error?.localizedDescription ?? "no content") (Screen Recording granted?)")
					return
				}
				let main = CGMainDisplayID()
				guard let d = content.displays.first(where: { $0.displayID == main }) else {
					self.end("the main display (\(main)) isn't in ScreenCaptureKit's list")
					return
				}
				self.display = d.frame
				let c = DisplayCapture(display: d, session: self)
				self.capture = c
				c.start()
				log("capturing display \(main): \(Int(d.frame.width))x\(Int(d.frame.height)) points at \(c.scale)x")
				self.every(500) { $0.refresh() }
				self.every(100) { $0.geometry() }
				self.every(200) { $0.snapshot() }
				self.update(content.windows)
			}
		}
	}

	private func every(_ ms: Int, _ f: @escaping (Session) -> Void) {
		let t = DispatchSource.makeTimerSource(queue: .main)
		t.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms))
		t.setEventHandler { [weak self] in
			guard let self, !self.isEnded else { return }
			f(self)
		}
		t.resume()
		timers.append(t)
	}

	private func close(_ id: CGWindowID) {
		tracked[id] = nil
		roomOf[id] = nil
		injector.windowClosed(id)
		guard states.removeValue(forKey: id) != nil else { return }
		send(.control(.with { $0.windowClosed = .with { $0.id = id } }))
	}

	private func refresh() {
		SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
			DispatchQueue.main.async {
				guard !self.isEnded else { return }
				guard let content else {
					self.end("SCShareableContent: \(error?.localizedDescription ?? "no content")")
					return
				}
				self.update(content.windows)
			}
		}
	}

	/// The app's windows from ScreenCaptureKit's list: normal-level windows that Accessibility lists as windows or
	/// sheets. A window closes only when this list stops showing it.
	private func update(_ all: [SCWindow]) {
		let candidates = all.filter {
			$0.owningApplication?.bundleIdentifier == bundleID && $0.windowLayer == 0 && $0.frame.width >= 1
				&& $0.frame.height >= 1
		}
		let present = Set(candidates.map(\.windowID))
		// Menus come and go with the window stack (geometry()); here they only get their SCWindow, for snapshots.
		for id in tracked.keys where !present.contains(id) && tracked[id]!.role != .menu { close(id) }
		for w in all where tracked[w.windowID]?.role == .menu { tracked[w.windowID]!.sc = w }

		var axByPid: [pid_t: [AXWindowInfo]] = [:]
		for w in candidates {
			if var t = tracked[w.windowID] {
				t.sc = w
				if let d = axDetails(t.ax) {
					// AX titles stay current; CG/SCK titles can lag (window-model decision, spike results).
					t.title = d.title.isEmpty ? (w.title ?? "") : d.title
					t.buttons = d.buttons
				}
				tracked[w.windowID] = t
				continue
			}
			let pid = w.owningApplication?.processID ?? 0
			let axs = axByPid[pid] ?? axWindows(pid: pid)
			axByPid[pid] = axs
			guard let ax = axs.first(where: { sameFrame($0.frame, w.frame) }) else {
				if skipped.insert(w.windowID).inserted {
					log("window \(w.windowID): skipped, no Accessibility window at \(w.frame) (\"\(w.title ?? "")\")")
				}
				continue
			}
			skipped.remove(w.windowID)
			if ax.role == .unspecified {
				log("window \(w.windowID): Accessibility subrole not in the role table; shown as a toplevel")
			}
			let parent = ax.parentFrame.flatMap { pf in candidates.first { sameFrame($0.frame, pf) }?.windowID } ?? 0
			let t = Tracked(ax: ax.element, role: ax.role == .unspecified ? .toplevel : ax.role, parent: parent, pid: pid,
				title: ax.title.isEmpty ? (w.title ?? "") : ax.title, buttons: ax.titleButtons, frame: w.frame, sc: w)
			tracked[w.windowID] = t
			log("window \(w.windowID): \(t.role) \"\(t.title)\" \(Int(w.frame.width))x\(Int(w.frame.height))"
				+ (parent == 0 ? "" : " parent \(parent)"))
		}
		place()
		geometry()
	}

	/// Keeps windows apart in the guest, so the display shows each one whole (where a window sits in the guest doesn't
	/// matter on Linux): each toplevel stays at the corner of a room of its own, the size of the host's largest monitor,
	/// so resizing it from Linux never moves it or makes it cover another; a dialog or utility window goes in free
	/// space in its parent's room, else anywhere free. A window without a place keeps macOS's, and its covered parts
	/// come from snapshots.
	private func place() {
		guard let usable = usableArea() else { return }
		let rs = rooms(in: usable)
		roomOf = roomOf.filter { tracked[$0.key] != nil && $0.value < rs.count }
		for id in tracked.keys.sorted() {
			guard var t = tracked[id], t.role != .sheet, t.role != .menu else { continue }
			if t.role == .toplevel, roomOf[id] == nil, let i = rs.indices.first(where: { !roomOf.values.contains($0) }) {
				roomOf[id] = i
				log("window \(id): room \(i + 1) of \(rs.count) in the guest")
			}
			if t.placedFor != t.frame.size {
				t.placedFor = t.frame.size
				t.placements = 0
			}
			let spot: CGPoint?
			if let i = roomOf[id] {
				if t.frame.origin == rs[i].origin {
					tracked[id] = t
					continue
				}
				spot = rs[i].origin
			} else {
				let parentRoom = roomOf[t.parent].map { rs[$0] }
				let frames = tracked.filter { $0.key != id && takesSpace($0.value.role) }.map(\.value.frame)
				let taken = roomOf.filter { $0.key != t.parent }.map { rs[$0.value] }
				let area = parentRoom ?? usable
				if area.contains(t.frame) && !(frames + taken).contains(where: { $0.intersects(t.frame) }) {
					tracked[id] = t
					continue
				}
				spot = freeSpot(t.frame.size, in: area, avoiding: frames + taken)
					?? (parentRoom == nil ? nil
						: freeSpot(t.frame.size, in: usable, avoiding: frames + roomOf.values.map { rs[$0] }))
			}
			guard t.placements < 3 else {
				tracked[id] = t
				continue
			}
			t.placements += 1
			tracked[id] = t
			guard let spot else {
				log("window \(id): no free place in the guest display; its covered parts update from snapshots")
				continue
			}
			move(id, to: spot)
		}
	}

	/// Sheets are drawn in their parent and menus close in a moment: neither is placed nor kept clear of.
	private func takesSpace(_ role: Lsm_V0_Role) -> Bool { role != .sheet && role != .menu }

	private func move(_ id: CGWindowID, to spot: CGPoint) {
		guard let t = tracked[id] else { return }
		var p = spot
		let r = AXUIElementSetAttributeValue(t.ax, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
		if r != .success {
			log("window \(id): moving it in the guest failed: AXError \(r.rawValue)")
			return
		}
		tracked[id]!.frame.origin = spot
	}

	/// The rooms that fit in `usable`, row by row; none if no room size is known or one doesn't fit.
	private func rooms(in usable: CGRect) -> [CGRect] {
		guard let s = roomSize, s.width <= usable.width, s.height <= usable.height else { return [] }
		let cols = Int(usable.width / s.width), rows = Int(usable.height / s.height)
		return (0..<rows).flatMap { r in
			(0..<cols).map { c in
				CGRect(x: usable.minX + CGFloat(c) * s.width, y: usable.minY + CGFloat(r) * s.height, width: s.width,
					height: s.height)
			}
		}
	}

	/// The main display's area that windows may use (below the menu bar, beside the Dock), in CG coordinates.
	private func usableArea() -> CGRect? {
		guard let screen = NSScreen.screens.first(where: {
			($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == CGMainDisplayID()
		}) else { return nil }
		// AppKit's frames have their origin bottom-left of the main display; CG's top-left.
		let vf = screen.visibleFrame, h = screen.frame.height
		return CGRect(x: vf.minX, y: h - vf.maxY, width: vf.width, height: vf.height)
	}

	/// The top-most, then left-most position where `size` fits in `area` overlapping none of `others`. Only
	/// positions against the area's edges or another window's right or bottom edge are tried: a free spot, if any
	/// exists, can be slid up and left until it touches one of them.
	private func freeSpot(_ size: CGSize, in area: CGRect, avoiding others: [CGRect]) -> CGPoint? {
		let xs = [area.minX] + others.map(\.maxX), ys = [area.minY] + others.map(\.maxY)
		var best: CGPoint?
		for y in ys {
			for x in xs {
				let r = CGRect(origin: CGPoint(x: x, y: y), size: size)
				guard area.contains(r), !others.contains(where: { $0.intersects(r) }) else { continue }
				if best.map({ (y, x) < ($0.y, $0.x) }) ?? true { best = r.origin }
			}
		}
		return best
	}

	/// Linux gave the window a size (section 2 of the window-model decision: Linux decides sizes). A window with a
	/// room stays at its corner and gets the size, up to the room's; one without moves to a free spot where the
	/// size fits, if its place doesn't. The app may adjust the size; WindowState reports what it really is.
	fileprivate func resize(_ r: Lsm_V0_Resize) {
		guard let t = window(r.window), let usable = usableArea() else { return }
		let rs = rooms(in: usable)
		let room = roomOf[r.window].map { rs[$0] }
		let limit = room ?? usable
		var size = CGSize(width: CGFloat(r.width), height: CGFloat(r.height))
		if size.width > limit.width || size.height > limit.height {
			log("window \(r.window): Linux asks for \(Int(size.width))x\(Int(size.height)) but its room in the guest is "
				+ "\(Int(limit.width))x\(Int(limit.height)); give the VM a larger display")
			size = CGSize(width: min(size.width, limit.width), height: min(size.height, limit.height))
		}
		var origin = room?.origin ?? t.frame.origin
		if room == nil {
			let others = tracked.filter { $0.key != r.window && takesSpace($0.value.role) }.map(\.value.frame)
				+ roomOf.values.map { rs[$0] }
			let target = CGRect(origin: origin, size: size)
			if !usable.contains(target) || others.contains(where: { $0.intersects(target) }) {
				// Where nothing is free, the window stays inside the display; covered parts come from snapshots.
				origin = freeSpot(size, in: usable, avoiding: others)
					?? CGPoint(x: min(max(origin.x, usable.minX), usable.maxX - size.width),
						y: min(max(origin.y, usable.minY), usable.maxY - size.height))
			}
		}
		if origin != t.frame.origin { move(r.window, to: origin) }
		var sz = size
		let e = AXUIElementSetAttributeValue(t.ax, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &sz)!)
		if e != .success {
			log("window \(r.window): resizing it to \(Int(size.width))x\(Int(size.height)) failed: AXError \(e.rawValue)")
		}
		geometry()
	}

	/// Linux's size requests, newest per window (main queue). Requests that queued up behind a slow one collapse
	/// into the newest.
	fileprivate func queueResize(_ r: Lsm_V0_Resize) {
		let first = pendingResize.isEmpty
		pendingResize[r.window] = r
		guard first else { return }
		DispatchQueue.main.async {
			let pending = self.pendingResize
			self.pendingResize = [:]
			pending.values.forEach { self.resize($0) }
		}
	}

	/// The host's monitors: rooms in the guest are as wide as the widest and as tall as the tallest.
	fileprivate func hostOutputs(_ o: Lsm_V0_HostOutputs) {
		guard let usable = usableArea() else { return }
		let size = CGSize(width: CGFloat(o.outputs.map(\.width).max() ?? 0), height: CGFloat(o.outputs.map(\.height).max() ?? 0))
		guard size != roomSize else { return }
		roomSize = size
		roomOf = [:]
		let n = rooms(in: usable).count
		log("host monitors: \(o.outputs.map { "\($0.width)x\($0.height)" }.joined(separator: ", ")); \(n) rooms of "
			+ "\(Int(size.width))x\(Int(size.height)) in the guest's \(Int(usable.width))x\(Int(usable.height))"
			+ (n == 0 ? "; none fits, so windows are packed where there is space (give the VM a larger display)" : ""))
		tracked.keys.forEach { tracked[$0]!.placements = 0 }
		place()
		geometry()
	}

	/// Frames and covered parts from the window stack (front to back), then window states and the capture layout.
	private func geometry() {
		guard let capture else { return }
		let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
			as? [[String: Any]]) ?? []
		var above: [(id: CGWindowID, frame: CGRect)] = []
		var layout: [CGWindowID: WindowLayout] = [:]
		let pids = Set(tracked.values.filter { $0.role != .menu }.map(\.pid))
		var menus: Set<CGWindowID> = []
		for e in list {
			guard let n = e[kCGWindowNumber as String] as? Int, let bd = e[kCGWindowBounds as String],
				let b = CGRect(dictionaryRepresentation: bd as! CFDictionary)
			else { continue }
			let id = CGWindowID(n)
			if e[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow)),
				let pid = e[kCGWindowOwnerPID as String] as? Int32, pids.contains(pid), b.width >= 1, b.height >= 1
			{
				menus.insert(id)
				if tracked[id] == nil { trackMenu(id, frame: b, pid: pid, list: list) }
			}
			if var t = tracked[id] {
				if t.frame.size != b.size { t.snapshotAt = 0 }  // new corner shape
				t.frame = b
				if t.role != .sheet {
					// A sheet is drawn as part of its parent: it doesn't cover it.
					let sheets = Set(tracked.filter { $0.value.parent == id && $0.value.role == .sheet }.keys)
					var vis = clip(b, display).map { [$0] } ?? []
					for o in above where !sheets.contains(o.id) { vis = subtract(vis, o.frame) }
					let shown = vis.reduce(0) { $0 + $1.width * $1.height }
					t.covered = shown < b.width * b.height - 0.5
					layout[id] = WindowLayout(frame: b, visible: vis.map { $0.offsetBy(dx: -b.minX, dy: -b.minY) })
				}
				tracked[id] = t
			}
			// Overlay windows spanning the whole display (the Dock's, Notification Center's, layers 20 and 21 in the
			// macOS 26 VM) are transparent where nothing is shown: not counted as covering. Windows are placed off
			// the Dock; a notification banner can show through for as long as it is up.
			let layer = e[kCGWindowLayer as String] as? Int ?? 0
			let alpha = e[kCGWindowAlpha as String] as? Double ?? 1
			if alpha == 0 || (layer != 0 && b.contains(display)) { continue }
			// The app's own menus are Linux popups over their parent, not something covering it.
			if menus.contains(id) { continue }
			above.append((id, b))
		}
		for (id, t) in tracked where t.role == .menu && !menus.contains(id) {
			log("window \(id): menu closed")
			close(id)
		}
		sendStates()
		capture.setLayout(layout)
	}

	/// A menu of the app opened (window-model decision, roles: layer 101 is `menu`). Its parent is the front-most of
	/// the app's windows (menus included, for submenus) under its top-left corner, else the app's front-most window:
	/// a context menu opened near a window's edge can start outside it.
	private func trackMenu(_ id: CGWindowID, frame: CGRect, pid: pid_t, list: [[String: Any]]) {
		let order = list.compactMap { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) }
		let candidates = order.filter { $0 != id && tracked[$0]?.pid == pid && tracked[$0]?.role != .sheet }
		guard let parent = candidates.first(where: { tracked[$0]!.frame.contains(frame.origin) })
			?? candidates.first(where: { tracked[$0]!.role != .menu })
		else { return }
		tracked[id] = Tracked(ax: AXUIElementCreateApplication(pid), role: .menu, parent: parent, pid: pid, title: "",
			buttons: [], frame: frame, sc: nil)
		log("window \(id): menu \(Int(frame.width))x\(Int(frame.height)) parent \(parent)")
	}

	private func sendStates() {
		for (id, t) in tracked {
			let state = Lsm_V0_WindowState.with {
				$0.id = id
				$0.role = t.role
				$0.parent = tracked[t.parent] == nil ? 0 : t.parent
				$0.title = t.title
				$0.frame = .with {
					$0.x = Int32(t.frame.minX)
					$0.y = Int32(t.frame.minY)
					$0.width = UInt32(t.frame.width)
					$0.height = UInt32(t.frame.height)
				}
				$0.pid = t.pid
				$0.bundleID = bundleID
				let o = t.frame.origin
				$0.titleButtons = t.buttons.map { b in
					.with {
						$0.kind = b.kind
						$0.rect = relative(b.frame, to: o)
						$0.enabled = b.enabled
					}
				}
			}
			if states[id] == state { continue }
			states[id] = state
			send(.control(.with { $0.windowState = state }))
		}
	}

	/// One snapshot of the window that most needs one: a new or resized window first, then covered windows, least
	/// recently snapshotted first. One at a time.
	private func snapshot() {
		guard !snapshotting, let capture else { return }
		let due = tracked.filter {
			$0.value.role != .sheet && $0.value.sc != nil && ($0.value.snapshotAt == 0 || $0.value.covered)
		}
		guard let (id, t) = due.min(by: { $0.value.snapshotAt < $1.value.snapshotAt }), let sc = t.sc else { return }
		snapshotting = true
		tracked[id]!.snapshotAt = ProcessInfo.processInfo.systemUptime
		let filter = SCContentFilter(desktopIndependentWindow: sc)
		let scale = CGFloat(filter.pointPixelScale)
		let c = SCStreamConfiguration()
		c.width = Int((t.frame.width * scale).rounded())
		c.height = Int((t.frame.height * scale).rounded())
		c.showsCursor = false
		c.ignoreShadowsSingleWindow = true
		SCScreenshotManager.captureImage(contentFilter: filter, configuration: c) { image, error in
			let data = image.flatMap(bgra)
			DispatchQueue.main.async {
				self.snapshotting = false
				guard let image, let data else {
					log("window \(id): snapshot failed: \(error?.localizedDescription ?? "unreadable image")")
					return
				}
				capture.applySnapshot(id, data: data, width: image.width, height: image.height)
			}
		}
	}

	// Input (main queue).

	private func window(_ id: CGWindowID) -> Tracked? {
		guard let t = tracked[id] else {
			log("input for window \(id), which isn't streamed (closed meanwhile?): ignored")
			return nil
		}
		return t
	}

	private func raise(_ id: CGWindowID, _ t: Tracked, force: Bool) {
		injector.raise(id, element: t.ax, pid: t.pid, force: force)
		geometry()  // what is covered changed
	}

	fileprivate func pointer(_ p: Lsm_V0_PointerInput) {
		guard let t = window(p.window) else { return }
		// Section 2 of the window-model decision: raise before a click, so it hits this window in the guest.
		// Not for a menu: raising its parent would close it.
		if p.kind == .press && t.role != .menu { raise(p.window, t, force: false) }
		injector.pointer(p, origin: t.frame.origin)
	}

	fileprivate func key(_ k: Lsm_V0_KeyInput) {
		guard window(k.window) != nil else { return }
		injector.key(k)
	}

	fileprivate func focus(_ f: Lsm_V0_Focus) {
		guard let t = window(f.window), t.role != .menu else { return }
		raise(f.window, t, force: true)
	}

	/// Close: AXPress on the real button (the bridge handles minimize and zoom on Linux).
	fileprivate func pressTitleButton(_ b: Lsm_V0_PressTitleButton) {
		guard let t = window(b.window) else { return }
		guard b.kind == .close else {
			log("window \(b.window): the bridge asked to press \(b.kind), which it handles itself: ignored")
			return
		}
		guard let button = t.buttons.first(where: { $0.kind == b.kind }) else {
			log("window \(b.window) has no \(b.kind) button")
			return
		}
		let r = AXUIElementPerformAction(button.element, kAXPressAction as CFString)
		if r != .success { log("window \(b.window): AXPress on \(b.kind) failed: AXError \(r.rawValue)") }
	}
}

/// A snapshot as premultiplied BGRA, the capture's layout, drawn in the image's own colour space so its pixels match
/// the display stream's.
private func bgra(_ image: CGImage) -> [UInt8]? {
	let w = image.width, h = image.height
	var data = [UInt8](repeating: 0, count: w * h * 4)
	let ok = data.withUnsafeMutableBytes { buf -> Bool in
		guard let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
			let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
				space: space,
				bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
		else { return false }
		ctx.setBlendMode(.copy)
		ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
		return true
	}
	return ok ? data : nil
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
		case .key(let k): key(k)
		case .focus(let f): focus(f)
		case .pressTitleButton(let b): pressTitleButton(b)
		case .resize(let r): queueResize(r)
		case .hostOutputs(let o): hostOutputs(o)
		case .windowState, .windowClosed:
			send(.goodbye(Goodbye(code: .protocolError, reason: "window state from the bridge")))
			end("bridge sent window state")
		case nil:
			break  // spec.md, "Control messages": unknown cases are skipped
		}
	}
}
