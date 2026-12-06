// SPDX-License-Identifier: GPL-2.0-or-later
//
// window-probe: the first spike of the window model (docs/decisions/0003-window-model.md). It checks, on a real
// macOS 26 guest, the facts that decision marks "(verify)". Not part of the agent.
//
//   window-probe list                 every on-screen window from ScreenCaptureKit, the CG window list and the
//                                     Accessibility API, joined (CG ID ↔ AX by owner PID + frame)
//   window-probe menus <pid> [open]   the app's menu bar as Accessibility describes it; with "open", each top-level
//                                     menu is opened (AXPress) and cancelled first, so lazily-filled menus are complete
//   window-probe capture <id> <png>   one window by CG window ID, through ScreenCaptureKit (works when covered?)
//
// Needs the Screen Recording and Accessibility grants for the process that runs it (Terminal, when started there).
// Build: swiftc -O -o window-probe window-probe.swift

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit
import UniformTypeIdentifiers

func die(_ message: String) -> Never {
	FileHandle.standardError.write(("window-probe: " + message + "\n").data(using: .utf8)!)
	exit(1)
}

// MARK: Accessibility helpers

func ax(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
	var value: AnyObject?
	return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
}

func axString(_ element: AXUIElement, _ attribute: String) -> String? { ax(element, attribute) as? String }

func axFrame(_ element: AXUIElement) -> CGRect? {
	guard let p = ax(element, kAXPositionAttribute), let s = ax(element, kAXSizeAttribute) else { return nil }
	var point = CGPoint.zero, size = CGSize.zero
	// The values are AXValue wrappers of CGPoint / CGSize (AXValue.h).
	guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else {
		return nil
	}
	return CGRect(origin: point, size: size)
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] { (ax(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }

// MARK: list

struct CGWin {
	let id: CGWindowID, layer: Int, pid: pid_t, owner: String, title: String, frame: CGRect, alpha: Double
}

func cgWindows() -> [CGWin] {
	let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
		as? [[String: Any]] ?? []
	return info.compactMap { d in
		guard let id = d[kCGWindowNumber as String] as? CGWindowID,
			let layer = d[kCGWindowLayer as String] as? Int,
			let pid = d[kCGWindowOwnerPID as String] as? pid_t,
			let b = d[kCGWindowBounds as String] as? [String: Any],
			let frame = CGRect(dictionaryRepresentation: b as CFDictionary)
		else { return nil }
		return CGWin(
			id: id, layer: layer, pid: pid, owner: d[kCGWindowOwnerName as String] as? String ?? "?",
			title: d[kCGWindowName as String] as? String ?? "", frame: frame,
			alpha: d[kCGWindowAlpha as String] as? Double ?? 1)
	}
}

struct AXWin { let role: String, subrole: String, title: String, frame: CGRect?, parentTitle: String? }

func axWindows(pid: pid_t) -> [AXWin] {
	let app = AXUIElementCreateApplication(pid)
	var out: [AXWin] = []
	func visit(_ w: AXUIElement, parentTitle: String?) {
		let role = axString(w, kAXRoleAttribute) ?? "?"
		let title = axString(w, kAXTitleAttribute) ?? ""
		out.append(
			AXWin(
				role: role, subrole: axString(w, kAXSubroleAttribute) ?? "", title: title, frame: axFrame(w),
				parentTitle: parentTitle))
		// Sheets hang below their window in the AX tree (role AXSheet among the window's children).
		for c in axChildren(w) where axString(c, kAXRoleAttribute) == "AXSheet" { visit(c, parentTitle: title) }
	}
	for w in (ax(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] { visit(w, parentTitle: nil) }
	return out
}

func near(_ a: CGRect, _ b: CGRect) -> Bool {
	abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2
		&& abs(a.height - b.height) <= 2
}

func shareable() async -> [CGWindowID: SCWindow] {
	do {
		let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
		return Dictionary(uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) })
	} catch {
		die("SCShareableContent: \(error.localizedDescription) (Screen Recording granted?)")
	}
}

func list() async {
	if !AXIsProcessTrusted() { print("note: Accessibility not granted; AX columns will be empty") }
	let sc = await shareable()
	var axByPid: [pid_t: [AXWin]] = [:]
	print("id\tlayer\tSC\towner(pid)\tCG title\t| AX role/subrole\tAX title\tAX parent")
	for w in cgWindows() {
		let axs = axByPid[w.pid] ?? axWindows(pid: w.pid)
		axByPid[w.pid] = axs
		let match = axs.first { $0.frame.map { near($0, w.frame) } ?? false }
		let s = sc[w.id].map { $0.isOnScreen ? "on" : "off" } ?? "-"
		let f = w.frame
		print(
			"\(w.id)\t\(w.layer)\t\(s)\t\(w.owner)(\(w.pid))\t\"\(w.title)\" \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))\t| "
				+ (match.map { "\($0.role)/\($0.subrole)\t\"\($0.title)\"\t\($0.parentTitle ?? "-")" } ?? "no AX match"))
	}
}

// MARK: menus

func menus(pid: pid_t, open: Bool) {
	if !AXIsProcessTrusted() { die("Accessibility not granted") }
	let app = AXUIElementCreateApplication(pid)
	guard let bar = ax(app, kAXMenuBarAttribute) else { die("pid \(pid) has no AXMenuBar") }
	let barItems = axChildren(bar as! AXUIElement)
	func dump(_ item: AXUIElement, depth: Int) {
		let title = axString(item, kAXTitleAttribute) ?? ""
		let enabled = (ax(item, kAXEnabledAttribute) as? Bool) ?? false
		let cmd = axString(item, kAXMenuItemCmdCharAttribute) ?? ""
		let mods = (ax(item, kAXMenuItemCmdModifiersAttribute) as? Int).map { " mods=\($0)" } ?? ""
		let mark = axString(item, kAXMenuItemMarkCharAttribute).map { " mark=\($0)" } ?? ""
		let role = axString(item, kAXRoleAttribute) ?? "?"
		if role != "AXMenu" {
			print(String(repeating: "  ", count: depth) + "\(role) \"\(title)\"\(enabled ? "" : " (disabled)")"
				+ (cmd.isEmpty ? "" : " cmd=\(cmd)\(mods)") + mark)
		}
		for c in axChildren(item) { dump(c, depth: role == "AXMenu" ? depth : depth + 1) }
	}
	for item in barItems {
		if open {
			// Opening a menu makes the app fill lazily-built items (menuNeedsUpdate:); Cancel closes it again.
			AXUIElementPerformAction(item, kAXPressAction as CFString)
			usleep(300_000)
			if let menu = axChildren(item).first { AXUIElementPerformAction(menu, kAXCancelAction as CFString) }
			usleep(100_000)
		}
		dump(item, depth: 0)
	}
}

// MARK: capture

func capture(id: CGWindowID, path: String) async {
	let sc = await shareable()
	guard let window = sc[id] else { die("window \(id) is not in SCShareableContent") }
	let filter = SCContentFilter(desktopIndependentWindow: window)
	let config = SCStreamConfiguration()
	config.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
	config.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
	do {
		let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
		let url = URL(fileURLWithPath: path)
		guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
		else { die("cannot write \(path)") }
		CGImageDestinationAddImage(dest, image, nil)
		guard CGImageDestinationFinalize(dest) else { die("cannot write \(path)") }
		print("captured window \(id): \(image.width)x\(image.height) px, scale \(filter.pointPixelScale) → \(path)")
	} catch {
		die("capture: \(error.localizedDescription)")
	}
}

// MARK: main

// A command-line tool has no WindowServer connection until AppKit makes one; without it ScreenCaptureKit's
// screenshot asserts (CGS_REQUIRE_INIT, observed on macOS 26.7.3).
_ = NSApplication.shared

let args = CommandLine.arguments
switch (args.count > 1 ? args[1] : "", args.count) {
case ("list", 2):
	await list()
case ("menus", 3), ("menus", 4):
	guard let pid = pid_t(args[2]) else { die("menus: pid must be a number") }
	menus(pid: pid, open: args.count == 4 && args[3] == "open")
case ("capture", 4):
	guard let id = CGWindowID(args[2]) else { die("capture: window id must be a number") }
	await capture(id: id, path: args[3])
default:
	die("usage: window-probe list | menus <pid> [open] | capture <window-id> <png>")
}
