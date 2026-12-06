// SPDX-License-Identifier: GPL-2.0-or-later
//
// Window roles and parents from the Accessibility API (docs/decisions/0003-window-model.md, section 1). AX windows
// don't carry the CG window number publicly, so they are joined by owner PID + frame, which matched every window in
// the window-model spike (same decision, "First spike: results"). A window is joined once, when it appears; after that
// its element is kept, because while a window moves or zooms its AX and CG frames disagree for a moment.

import ApplicationServices
import Foundation
import LSMProto

struct AXTitleButton {
	let kind: Lsm_V0_TitleButton.Kind
	let frame: CGRect  // global points
	let enabled: Bool
	let element: AXUIElement
}

struct AXWindowInfo {
	let element: AXUIElement
	let frame: CGRect
	let role: Lsm_V0_Role
	/// The frame of the window a sheet hangs from.
	let parentFrame: CGRect?
	let title: String
	/// Close / minimize / zoom (macOS 26: the "full screen" button), from the window's AX children.
	let titleButtons: [AXTitleButton]
}

private func attribute(_ e: AXUIElement, _ name: String) -> AnyObject? {
	var v: AnyObject?
	return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

private func frame(_ e: AXUIElement) -> CGRect? {
	guard let p = attribute(e, kAXPositionAttribute), let s = attribute(e, kAXSizeAttribute) else { return nil }
	var point = CGPoint.zero, size = CGSize.zero
	// AXValue wrappers of CGPoint / CGSize (AXValue.h).
	guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else {
		return nil
	}
	return CGRect(origin: point, size: size)
}

/// The decision's role table, for what AX can tell: subrole AXStandardWindow → toplevel, AXDialog/AXSystemDialog →
/// dialog, AXFloatingWindow → utility; role AXSheet → sheet. Anything else is reported as toplevel for now and logged
/// by the caller.
private func role(_ e: AXUIElement) -> Lsm_V0_Role {
	if (attribute(e, kAXRoleAttribute) as? String) == kAXSheetRole { return .sheet }
	switch attribute(e, kAXSubroleAttribute) as? String {
	case kAXStandardWindowSubrole: return .toplevel
	case kAXDialogSubrole, kAXSystemDialogSubrole: return .dialog
	case kAXFloatingWindowSubrole: return .utility
	default: return .unspecified
	}
}

/// The app's AX windows, with sheets (children of their window in the AX tree, role AXSheet) after their parent.
func axWindows(pid: pid_t) -> [AXWindowInfo] {
	let app = AXUIElementCreateApplication(pid)
	var out: [AXWindowInfo] = []
	for w in (attribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
		guard let f = frame(w) else { continue }
		let children = (attribute(w, kAXChildrenAttribute) as? [AXUIElement]) ?? []
		out.append(AXWindowInfo(element: w, frame: f, role: role(w), parentFrame: nil,
			title: attribute(w, kAXTitleAttribute) as? String ?? "", titleButtons: titleButtons(children)))
		for c in children
		where (attribute(c, kAXRoleAttribute) as? String) == kAXSheetRole {
			guard let cf = frame(c) else { continue }
			out.append(AXWindowInfo(element: c, frame: cf, role: .sheet, parentFrame: f, title: "", titleButtons: []))
		}
	}
	return out
}

/// Same window: frames within 2 points (AX and CG round differently).
func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
	abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2
		&& abs(a.height - b.height) <= 2
}

private func titleButtons(_ children: [AXUIElement]) -> [AXTitleButton] {
	children.compactMap { c -> AXTitleButton? in
		let kind: Lsm_V0_TitleButton.Kind
		switch attribute(c, kAXSubroleAttribute) as? String {
		case kAXCloseButtonSubrole: kind = .close
		case kAXMinimizeButtonSubrole: kind = .minimize
		case kAXFullScreenButtonSubrole, kAXZoomButtonSubrole: kind = .zoom
		default: return nil
		}
		guard let bf = frame(c) else { return nil }
		return AXTitleButton(kind: kind, frame: bf, enabled: (attribute(c, kAXEnabledAttribute) as? Bool) ?? false, element: c)
	}
}

/// A known window's current title and title-bar buttons, read from its element; nil if the element is gone.
func axDetails(_ w: AXUIElement) -> (title: String, buttons: [AXTitleButton])? {
	var v: AnyObject?
	guard AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &v) != .invalidUIElement else { return nil }
	let children = (attribute(w, kAXChildrenAttribute) as? [AXUIElement]) ?? []
	return ((v as? String) ?? "", titleButtons(children))
}
