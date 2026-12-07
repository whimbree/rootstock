# 0003 — D6: window model for LSM v0

Date: 2026-12-06. Status: **decided** (2026-12-06): the recommendations below, as written. Facts marked (verify) are
checked by the first spike; a spike result that contradicts a choice reopens that choice here.

## Context

LSM v0 shows each macOS app window from the macOS 26 VM as its own Linux window on the host. The guest agent
(Swift/Objective-C, universal binary) captures windows and injects input inside the guest; the host bridge (Rust,
Wayland) shows them. This decision fixes how macOS windows map to Linux windows; it shapes the protocol (D7).

Facts this rests on:
- **Host:** KDE Plasma / KWin 6.8.3 on Wayland. Offers `xdg_wm_base` (toplevels, popups), `xdg_activation_v1`,
  `wp_fractional_scale_v1` + `wp_viewporter`, `zwp_text_input_v3`, `org_kde_kwin_appmenu_manager` (global menu via
  DBusMenu), `xdg_toplevel_icon_v1`, `xdg_toplevel_drag_v1`. **Not** offered: `xdg_dialog_v1`, `xdg_foreign`.
  (Read with `wayland-info`, 2026-12-06.)
- **Guest:** one reims display, 1920×1080, Metal. vsock works (D1, `0002`), so the channel is vsock.
- A Wayland client can't place its toplevels; the compositor does. Popups are placed relative to a parent
  (`xdg_positioner`); a popup that grabs input needs the serial of a recent input event.
- Marked **(verify)** below: facts from Apple's documentation or headers that the first spike must check on Tahoe.

## 1. Which windows exist, and what they are

**Recommendation: three sources, joined by window ID.**
- `SCShareableContent` gives the capturable windows (`SCWindow`: `windowID`, `frame`, `windowLayer`, `isOnScreen`,
  owning app). This is the list we stream.
- `CGWindowListCopyWindowInfo` gives the same IDs with `kCGWindowLayer`, owner PID, bounds, alpha; cheap to poll.
- The Accessibility API (`AXUIElement`) gives role/subrole (`AXWindow` + `AXStandardWindow` / `AXDialog` /
  `AXFloatingWindow` / `AXSystemDialog`, `AXSheet`, `AXMenu`), the parent window, the title, and the actions
  (`AXRaise`). AX windows don't carry the CG window ID publicly; join them by owner PID + frame (verify how reliable
  that is; a private `_AXUIElementGetWindow` exists, which we would rather not use).

**Roles in the protocol** (every window message carries one, plus `parent` where it has one):

| role | how the agent recognizes it (verify) | Linux side |
|---|---|---|
| `toplevel` | AX `AXStandardWindow`, layer 0 | `xdg_toplevel` |
| `dialog` | AX `AXDialog`/`AXSystemDialog`, or layer 8 (modal panel) | `xdg_toplevel` + `set_parent` |
| `sheet` | AX role `AXSheet`; parent = the window it hangs from | **no Linux window**: the parent's capture already shows the sheet attached (seen 2026-12-06; capturing the sheet alone gives a shrunken copy of parent + sheet). The agent sends its state, no pixels |
| `utility` | AX `AXFloatingWindow`, layer 3 (floating panels: Fonts, Colors, inspectors) | `xdg_toplevel` + `set_parent` to the app's main window |
| `menu` | layer 101 (pop-up menu level): context menus, open dropdowns, combo-box lists | `xdg_popup` with a grab, anchored at the guest-relative offset from its parent |
| `tooltip` | layer 200 (help level) | `xdg_popup` without a grab |
| `ignored` | Dock, menu bar, desktop, wallpaper, Control Center, notifications (owner = Dock / WindowServer / SystemUIServer / ControlCenter) | not shown |

The parent of a `menu`/`tooltip` is the window under its top-left corner that belongs to the same app (CG list order is
front-to-back). Wrong parents are the main failure mode the roadmap warns about; the agent logs every guess with the
evidence used, so mistakes are visible.

**Menus as popups (implemented 2026-12-07).** The agent finds the app's layer-101 windows in the window stack it reads
every 100 ms (faster than ScreenCaptureKit's window list, which only supplies the window later, for its corner
snapshot), needs no Accessibility match for them, and streams them like any window. A context menu opened near a
window's edge can start outside it, so the parent is the app's front-most window under the menu's top-left corner,
else its front-most window. The app's own menus don't count as covering its windows. The bridge shows a menu as an
`xdg_popup` at the menu's offset from its parent; `xdg_positioner.set_anchor_rect` must lie inside the parent's
window geometry (xdg-shell, stable), so the anchor is clamped into it and `set_offset` adds the rest. The popup has
no grab: the guest's menu follows the pointer and keys by itself, and a grab needs the serial of the input that
opened the menu. When KWin dismisses the popup, or the keyboard goes to another Linux app, the bridge sends Escape,
which macOS menus take wherever the focus is. (Escape when no menu is open reaches the text view instead, where
TextEdit opens its completion list; the bridge only sends it while a popup is shown.)

## Decorations

Decided 2026-12-06 (the human, after seeing the first windows): **macOS windows keep their own decorations.** The
bridge creates its toplevels client-side-decorated (`ClientOnly`: it never asks for a server title bar), so the
macOS title bar, traffic-light buttons and rounded corners, which are part of the captured pixels, are the only
frame. Consequences: moving and resizing come from input on the macOS frame. A left press in the title bar (the band
the buttons sit centred in) is held back: if the pointer moves 4 points first it becomes `xdg_toplevel.move`,
otherwise it reaches the app as a click (toolbar buttons share that band). Around the macOS window the bridge's
surface has an invisible 8-point border, outside the window geometry (`xdg_surface.set_window_geometry`), where the
cursor turns into a resize arrow and a press starts `xdg_toplevel.resize`, as on other client-side-decorated windows.
The traffic-light buttons are handled by the bridge (below).

While a window is being captured on its own, macOS 26 puts a 66×20 window over its title bar (layer 0;
Accessibility: an `AXDialog` titled "Window" holding one button whose AX title is `WindowSharingSessionButton`): the
screen-sharing indicator, a grey pill drawn over the traffic-light buttons, in the capture too. It is WindowServer's
privacy indicator; no API lets a capturing app suppress it. Tried (2026-12-06): `includeChildWindows = false` and a
display filter that includes only the window (`SCContentFilter(display:including:)` + `sourceRect`) still get it.
`CGWindowListCreateImage` (what WSM's guest agent uses) avoids it but Apple obsoleted it in macOS 15, so it is not
used. A first fix, the bridge painting the buttons over the pill from Accessibility's button frames, worked but lagged
behind every window change (the indicator's place came from a 500 ms poll) and the human rejected it.

**What avoids it: capturing the whole display** (section 7). A stream of the display adds no indicator windows and
draws no pill, and one-shot `SCScreenshotManager` snapshots of a single window don't either, even while the display
stream runs (both measured 2026-12-06). So the title bar in the pixels is macOS's own, hover glyphs and the grey
buttons of windows without focus included.

The agent still sends each window's button frames (Accessibility subroles `AXCloseButton`, `AXMinimizeButton`,
`AXFullScreenButton`; 16×16 points at x = 8, 31, 54, y = 8 in TextEdit on macOS 26.7.3), for the bridge to handle
clicks on them, released over the same button: close is `AXPress` on the real button (the app may ask to save; the
Linux window goes when the macOS one does, and the Linux close request does the same); zoom maximizes or restores the
Linux window, which resizes the guest window like any Linux resize (section 2; macOS 26's own green button means full
screen, a new Space in the guest, and `AXZoomWindow` answered "action unsupported", −25205, on TextEdit); minimize
minimizes the Linux window only (in the guest it would go to a Dock nobody sees).

## 2. Where windows live in the guest

Linux places toplevels; the guest keeps its own positions. The two never need to agree, except that **clicks in the
guest hit whatever is topmost there.**

- **A. Leave guest positions alone; raise before input.** Before the first input event into a window (and whenever its
  Linux surface gains keyboard focus), the agent activates the app and `AXRaise`s the window, then injects. Popups are
  positioned on Linux by their offset from the parent in guest coordinates, which stays valid.
- **B. Tile the guest screen so windows never overlap.** The agent moves/resizes guest windows into free areas of a
  large guest screen (reims offers up to four displays and big modes). No raising, but apps fight being moved, and the
  guest screen must be as large as all windows combined.

**Recommendation: A.** Simple, keeps apps' own geometry; one raise per focus change is cheap. Whether ScreenCaptureKit
keeps delivering frames for covered windows is **(verify)** in the first spike; if it doesn't, B becomes necessary for
background windows.

**Changed 2026-12-06: A and B together**, because pixels now come from a capture of the whole display (section 7),
which only shows what is on top. The agent keeps raising before input (A), and also moves the app's windows apart in
the guest (B, without resizing): a window that overlaps another of the app's windows or sticks out of the usable area
(below the menu bar, beside the Dock) is moved, through `AXPosition`, to the first free spot. macOS allows any x but
keeps windows below the menu bar (y ≥ 30) and about 120 points on screen at the bottom (measured). A window the app
moves back is placed again, at most three times per size, so the agent never fights an app. Where nothing is free, the
covered parts update from snapshots (section 7).

**Linux decides sizes (changed 2026-12-06).** Letting the guest decide made KDE's maximize, tiling and edge resizing
do nothing to the macOS window. Now a size in `xdg_toplevel.configure` goes to the agent (`Resize`), which moves the
window's room (below) and sets `AXSize`; the app may adjust it, and WindowState reports the real size. A drag sends
many sizes and each `AXSize` waits for the app, so the agent applies only the newest per window: measured in the
macOS 26 VM (QEMU, reims, KWin 6.8.3), a size shows 10–50 ms after it is asked during a burst, and a maximize
in about 120 ms. Until pixels of the new size arrive, the bridge commits buffers of the configured
size with the old pixels inside, the edge stretched into any new space so no transparent strip shows: a buffer of
another size makes KWin misplace a maximized window (seen: 560 points off, across two monitors). Moving stays Linux-only (`xdg_toplevel.move`); the guest window never moves for it.

**Room for that:** the guest display must be larger than the host's largest monitor, with room for several windows
that size. The VM gets one big display through reims's `resolution` property (`RESOLUTION=5120x2880` in
`vm/qemu/tahoe.sh`, set to 1× in the guest, with the Dock hidden), not a display per window: reims has at most four
displays, each size change is a mode change macOS takes visibly long over, and displays are engine hardware the
LSM layer mustn't depend on. The bridge tells the agent the host's monitors (`HostOutputs`).

**Rooms (changed 2026-12-07).** Packing windows by their current size moved a window whenever it grew into another,
which a drag does all the time (each move is a full repaint), and could find no space at all for a maximized one.
Now the display is cut into rooms as wide as the host's widest monitor and as tall as its tallest (two rooms of
2560×2560 for monitors of 2560×1440 and 1440×2560 in 5120×2850 of usable guest display), and each toplevel keeps the
top-left corner of a room of its own: a resize never moves it and can't reach another window. A dialog or utility
window goes in free space in its parent's room, else anywhere free; when there are more toplevels than rooms, the
rest keep macOS's place and their covered parts come from snapshots.

## 3. Menus (the big choice)

macOS menus live in the global menu bar of the active app; dropdowns are separate windows at the pop-up menu level.

- **A. Menu strip.** Capture the guest menu bar (layer 24) and show it as a strip: in each app window's client area
  above the content, or as one panel. Clicking it injects clicks; dropdowns appear as `menu` popups.
  - For: pixel-exact, no AX menu work, works for every app including custom-drawn menus.
  - Against: looks foreign; shows the *active* guest app's menus only, so focus must be synced first; the strip and the
    content are different guest windows, so it needs its own layout logic; system items (Apple menu, status icons)
    have to be cropped.
- **B. Rebuild menus natively from Accessibility.** Read `AXMenuBar` → `AXMenuBarItem` → `AXMenu` → `AXMenuItem`
  (title, enabled, checkmark, `AXMenuItemCmdChar`/modifiers, submenus); activate an item with `AXPress`. Show them:
  - on Plasma, through DBusMenu + `org_kde_kwin_appmenu_manager`, so the Global Menu applet or the title-bar
    application-menu button shows them natively;
  - elsewhere (GNOME has no global menu), as a menu button the bridge draws in a client-side header.
  - For: native look and keyboard navigation; shortcuts shown; independent of which guest app is active.
  - Against: needs the Accessibility grant (needed anyway for roles and raising); menus filled lazily by apps
    (`menuNeedsUpdate:`) may only be complete after opening once (verify on TextEdit's Format menu); custom-view items
    can't be rebuilt.
- **C. B with A as fallback** per app or per item: rebuild what AX describes, fall back to the real dropdown (a `menu`
  popup) for items AX can't describe.

**Recommendation: B, growing into C if real apps need it.** It matches the roadmap's "Format menu usable" bar and
looks right on the host; A is a decent stopgap if AX menus turn out to be unreliable on Tahoe.

## 4. Focus and activation

- **Linux → guest:** when a surface gets keyboard focus (`wl_keyboard.enter`), the bridge sends `focus(window)`; the
  agent activates the app (`NSRunningApplication.activate`) and raises the window.
- **Guest → Linux:** when the guest opens a window the user caused (a dialog after Save, a new document window), the
  agent marks it `wants_focus`; the bridge asks for activation with `xdg_activation_v1` (a token from the input event
  that caused it). Guest focus changes the user didn't cause (an app activating itself) are reported but not forced:
  KWin's focus-stealing prevention decides.
- One focused guest window at a time; the bridge never sends input to a window that isn't the guest's focused one
  without a `focus` first.

## 5. Keyboard

- **Keys, not characters:** the bridge sends physical key positions (Linux evdev codes mapped to macOS virtual key
  codes, `kVK_*`) with press/release; the guest's own layout turns them into characters. The table lives in `proto/`
  with fixtures. The agent sets the guest's input source to match the host's layout at start (`TISSelectInputSource`).
- **Cmd/Ctrl policy:**
  - **A. Physical:** Super → Cmd, Ctrl → Ctrl (what reims-vgpu's own window does). macOS-native, but Plasma keeps
    Super for itself (launcher, KRunner) unless the window grabs shortcuts (`zwp_keyboard_shortcuts_inhibit`).
  - **B. Linux-style:** Ctrl → Cmd, Super → Ctrl. Ctrl+C/V/S/Z/Q do what a Linux user expects; Ctrl-heavy apps
    (Terminal, Emacs keys in text fields) need the other mapping.
  - **Recommendation: B by default, A per app** (a setting keyed by bundle ID; Terminal defaults to A).
- **Input methods (IME):**
  - **A. Guest IME:** raw keys go in, macOS input sources compose; the candidate window is a guest window that streams
    as a `menu`/`tooltip` popup. No extra protocol.
  - **B. Host IME:** Linux's (fcitx5/ibus via `text_input_v3`) composes; the bridge sends committed text and preedit,
    the agent inserts text (`CGEventKeyboardSetUnicodeString` or AX) and reports the caret rectangle
    (`AXBoundsForRange`) for the candidate window.
  - **Recommendation: A for v0** (works with no code); B is a later improvement for people who already use a Linux IME.

## 6. HiDPI

- The guest renders at 2× (a HiDPI mode on the reims display: e.g. 3840×2160 backing for a 1920×1080-point desktop;
  verify that reims offers HiDPI modes).
- Window frames travel at backing resolution with a scale field; the bridge uses `wp_viewporter` to present them at
  the output's logical size, and `wp_fractional_scale_v1` to pick the buffer scale on 1.25×/1.5× outputs.
- One guest scale for all host outputs in v0; per-output matching later if it matters.

## 7. Pixels

- **Changed 2026-12-06:** one `SCStream` of the whole guest display, not one per window (a single-window stream makes
  macOS draw its sharing indicator over the window's buttons; see "Decorations"). The agent cuts each window out of
  the display frames by its frame from the window stack (`CGWindowListCopyWindowInfo`, read every 100 ms; 0.3 ms per
  call), and sends only the dirty rectangles (`SCStreamFrameInfo.dirtyRects`) that fall on a visible part of it.
- **Covered parts:** the parts of a window that other windows cover (or that are off the display) come from one-shot
  `SCScreenshotManager` snapshots of that window alone: 34–55 ms each (median 38) in the macOS 26 VM, one every 200 ms
  across the covered windows, oldest first. Only 32-pixel tiles that changed are sent, so an idle covered window sends
  nothing. A window being used is raised, so it is never covered; a covered window that animates updates a few times
  a second.
- **Not counted as covering:** whole-display overlay windows (the Dock's and Notification Center's, layers 20 and 21),
  which are transparent where they show nothing; a notification banner can show through a window while it is up.
  A sheet doesn't cover its parent (it is drawn as part of it).
- **Corners:** the display shows what is behind a window's rounded corners, so each window's first snapshot gives the
  shape of its corners (alpha of the 32-point corner squares), applied to the display pixels there.
- v0 transport: compressed dirty rectangles over vsock (LZ4 or zstd level 1). Full 1080p60 BGRA is about 500 MB/s; a
  typing or scrolling workload is a small fraction. Shared memory between guest and host is the later step (macOS has
  no ivshmem driver; reims's own path would be the GPU route) and gets its own decision if vsock is too slow.

## 8. Security

The agent sees the screen and injects input. vsock reaches only the host, but any host process can connect: the bridge
and agent share a secret (written into the VM at setup), checked in the handshake. No TCP listener.

## Summary of recommendations

| question | recommendation |
|---|---|
| window list | ScreenCaptureKit + CG window list + Accessibility, joined by window ID |
| roles | toplevel / dialog / sheet / utility / menu / tooltip / ignored, each with a parent |
| guest layout | raise before input; a room per toplevel, the size of the host's largest monitor, in a big guest display; Linux decides sizes (changed 2026-12-06, rooms 2026-12-07) |
| context menus | layer-101 windows streamed as `xdg_popup`s without a grab; Escape closes them in the guest when Linux dismisses them (2026-12-07) |
| menus | rebuild from Accessibility, show via DBusMenu (Plasma) or a header menu button; fall back to the real dropdown |
| focus | Linux focus drives the guest; guest-initiated focus via `xdg_activation_v1` when the user caused it |
| keys | physical keys + host layout in the guest; Ctrl→Cmd by default, physical per app |
| IME | guest IME for v0 |
| HiDPI | guest at 2×, scaled by `wp_viewporter`/`wp_fractional_scale_v1` |
| pixels | one display SCStream cut into windows, snapshots for covered parts, dirty rectangles, compressed over vsock (changed 2026-12-06) |

## First spike (before committing to this)

On TextEdit in the VM: list its windows with all three sources and print the joined roles; capture a covered window;
read its menu bar through AX including the Format menu; open Save and record the sheet's AX/CG data. One afternoon,
answers every **(verify)** above.

## First spike: results (2026-12-06, macOS 26.7.3 guest, TextEdit; `guest/spike/window-probe.swift`)

Run from the guest's Terminal after granting it Screen Recording and Accessibility. Choices stand; details refined:
- **Join CG ↔ AX by owner PID + frame works**: every app window matched (TextEdit, Terminal), the sheet included.
  CG titles go stale where AX's don't (Terminal's title), so titles come from AX.
- **Layers seen:** normal windows and **sheets 0**, Dock 20, menu bar 24, Control Center items 25, open dropdown menu
  **101**; Notification Center widgets on a large negative layer. So a sheet is recognized by AX role `AXSheet`
  (child of its window in the AX tree), not by layer; menus by layer 101 (they have no AX window match).
- **Covered windows can be captured:** a one-shot `SCScreenshotManager` capture of TextEdit's window while Terminal
  fully covered it returned its complete content. A continuous `SCStream` of a covered window is still to check in M4
  step 1. A command-line tool must create `NSApplication.shared` first, or ScreenCaptureKit asserts (`CGS_REQUIRE_INIT`).
- **Menus via AX are complete without opening them:** TextEdit's full menu bar (263 items, submenus, shortcuts with
  modifier masks) read with every menu closed. **Enabled states follow the active app**: with TextEdit inactive almost
  every Format item reads disabled; active, Bold/Italic read enabled. Re-read menu state after a focus change.
- **Still open:** HiDPI — the guest runs at scale 1.0 on the reims display; whether reims offers a 2× mode is unchecked.
