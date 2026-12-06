// SPDX-License-Identifier: GPL-2.0-or-later
//
// Input from the bridge → macOS events (docs/decisions/0003-window-model.md, sections 2, 4 and 5). Main queue only.
//
// Events are posted at the HID level (CGEvent.post(tap: .cghidEventTap)), so macOS routes them like real input: to
// whatever is topmost at the point. That is why a window is raised before input reaches it.

import AppKit
import ApplicationServices
import CoreGraphics
import LSMProto

final class Injector {
	/// HID-system state: injected modifier keys update the same state real ones would.
	private let source = CGEventSource(stateID: .hidSystemState)
	/// The window input last went to: raised and its app active.
	private var raised: CGWindowID = 0
	/// Input waiting for a raise to take effect (activation is asynchronous); posted in order.
	private var held: [() -> Void] = []
	private var holding = false
	private var buttonsDown: Set<UInt32> = []
	private var lastPress: (time: TimeInterval, point: CGPoint, button: UInt32, count: Int64)?
	private var scrollRemainder = CGPoint.zero

	/// Brings the window to the front of the guest and activates its app. Input sent meanwhile waits 50 ms, about
	/// what activation took in the macOS 26 VM; if it takes longer, the first click can land on the old window.
	/// `force`: raise even if this window was the last one raised (something else in the guest may have come forward).
	func raise(_ id: CGWindowID, element: AXUIElement, pid: pid_t, force: Bool) {
		guard force || id != raised else { return }
		raised = id
		NSRunningApplication(processIdentifier: pid)?.activate()
		AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
		AXUIElementPerformAction(element, kAXRaiseAction as CFString)
		holding = true
		DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { [self] in
			holding = false
			let work = held
			held = []
			work.forEach { $0() }
		}
	}

	private func post(_ f: @escaping () -> Void) {
		if holding { held.append(f) } else { f() }
	}

	private static func flags(_ m: UInt32) -> CGEventFlags {
		var f: CGEventFlags = []
		if m & UInt32(Lsm_V0_Modifier.shift.rawValue) != 0 { f.insert(.maskShift) }
		if m & UInt32(Lsm_V0_Modifier.control.rawValue) != 0 { f.insert(.maskControl) }
		if m & UInt32(Lsm_V0_Modifier.option.rawValue) != 0 { f.insert(.maskAlternate) }
		if m & UInt32(Lsm_V0_Modifier.command.rawValue) != 0 { f.insert(.maskCommand) }
		if m & UInt32(Lsm_V0_Modifier.capsLock.rawValue) != 0 { f.insert(.maskAlphaShift) }
		return f
	}

	/// `origin`: the window's top-left in global points; the message's x/y are relative to it.
	func pointer(_ p: Lsm_V0_PointerInput, origin: CGPoint) {
		let at = CGPoint(x: origin.x + p.x, y: origin.y + p.y)
		let flags = Self.flags(p.modifiers)
		switch p.kind {
		case .motion:
			// While a button is held, macOS expects drag events for it (CGEventTypes.h).
			let type: CGEventType
			let button: CGMouseButton
			if buttonsDown.contains(0) { (type, button) = (.leftMouseDragged, .left) }
			else if buttonsDown.contains(1) { (type, button) = (.rightMouseDragged, .right) }
			else if let b = buttonsDown.first { (type, button) = (.otherMouseDragged, CGMouseButton(rawValue: b) ?? .center) }
			else { (type, button) = (.mouseMoved, .left) }
			post { [source] in
				let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: button)
				e?.flags = flags
				e?.post(tap: .cghidEventTap)
			}
		case .press, .release:
			let down = p.kind == .press
			let (type, button): (CGEventType, CGMouseButton) = switch p.button {
			case 0: (down ? .leftMouseDown : .leftMouseUp, .left)
			case 1: (down ? .rightMouseDown : .rightMouseUp, .right)
			default: (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: p.button) ?? .center)
			}
			// Click count: macOS apps read double-clicks from the event's click state, which synthetic events
			// don't get by themselves. Same button, within the user's double-click interval and 4 points.
			let now = ProcessInfo.processInfo.systemUptime
			var count: Int64 = 1
			if let l = lastPress, l.button == p.button, now - l.time <= NSEvent.doubleClickInterval,
				hypot(l.point.x - at.x, l.point.y - at.y) <= 4
			{
				count = down ? l.count + 1 : l.count
			}
			if down {
				lastPress = (now, at, p.button, count)
				buttonsDown.insert(p.button)
			} else {
				buttonsDown.remove(p.button)
			}
			post { [source] in
				let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: button)
				e?.flags = flags
				e?.setIntegerValueField(.mouseEventClickState, value: count)
				e?.post(tap: .cghidEventTap)
			}
		case .scroll:
			// Wayland: positive = toward the end of the document. macOS wheel: positive = toward the start
			// (CGEventCreateScrollWheelEvent2, units .pixel). Whole points only; the rest carries over.
			let dx = -p.scrollX + scrollRemainder.x, dy = -p.scrollY + scrollRemainder.y
			let ix = dx.rounded(.towardZero), iy = dy.rounded(.towardZero)
			scrollRemainder = CGPoint(x: dx - ix, y: dy - iy)
			guard ix != 0 || iy != 0 else { return }
			post { [source] in
				let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
					wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0)
				e?.location = at
				e?.flags = flags
				e?.post(tap: .cghidEventTap)
			}
		default:
			log("pointer input of unknown kind \(p.kind.rawValue): ignored")
		}
	}

	func key(_ k: Lsm_V0_KeyInput) {
		let flags = Self.flags(k.modifiers)
		post { [source] in
			let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(k.keyCode), keyDown: k.down)
			e?.flags = flags
			if k.repeat { e?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
			e?.post(tap: .cghidEventTap)
		}
	}

	/// Forget the raised window (another app may have come to the front meanwhile).
	func windowClosed(_ id: CGWindowID) {
		if raised == id { raised = 0 }
	}
}
