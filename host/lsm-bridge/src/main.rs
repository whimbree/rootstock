// SPDX-License-Identifier: GPL-2.0-or-later
//! lsm-bridge: shows the macOS windows the guest agent streams as Wayland windows and sends them the user's pointer
//! and keyboard input.
//!
//!   lsm-bridge --secret-file PATH [--cid 3] [--port 6100]
//!
//! A network thread connects over vsock (proto/spec.md, "Transport"), does the handshake and forwards every frame
//! through a bounded channel to the Wayland event loop; when the loop falls behind, the thread blocks, the agent's
//! writes block, and the agent drops frames (it then sends whole windows, so nothing is lost). Input goes the other
//! way on a clone of the socket, written from the event loop.

use std::collections::HashMap;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use lsm_proto::pb::{self, control};
use lsm_proto::{Hello, Message, Pixels, Role};
use smithay_client_toolkit::compositor::{CompositorHandler, CompositorState};
use smithay_client_toolkit::output::{OutputHandler, OutputState};
use smithay_client_toolkit::reexports::calloop::channel::{self, Event};
use smithay_client_toolkit::reexports::calloop::{EventLoop, LoopHandle};
use smithay_client_toolkit::reexports::calloop_wayland_source::WaylandSource;
use smithay_client_toolkit::reexports::client::globals::registry_queue_init;
use smithay_client_toolkit::reexports::client::protocol::{wl_keyboard, wl_output, wl_pointer, wl_seat, wl_shm, wl_surface};
use smithay_client_toolkit::reexports::client::{Connection, QueueHandle};
use smithay_client_toolkit::reexports::protocols::xdg::shell::client::xdg_positioner::{
    Anchor, ConstraintAdjustment, Gravity,
};
use smithay_client_toolkit::reexports::protocols::xdg::shell::client::xdg_surface;
use smithay_client_toolkit::reexports::protocols::xdg::shell::client::xdg_toplevel::ResizeEdge;
use smithay_client_toolkit::registry::{ProvidesRegistryState, RegistryState};
use smithay_client_toolkit::seat::keyboard::{KeyEvent, KeyboardHandler, Keysym, Modifiers, RawModifiers};
use smithay_client_toolkit::seat::pointer::{
    BTN_LEFT, CursorIcon, PointerEvent, PointerEventKind, PointerHandler, ThemeSpec, ThemedPointer,
};
use smithay_client_toolkit::seat::{Capability, SeatHandler, SeatState};
use smithay_client_toolkit::shell::WaylandSurface;
use smithay_client_toolkit::shell::xdg::popup::{Popup, PopupConfigure, PopupHandler};
use smithay_client_toolkit::shell::xdg::{XdgPositioner, XdgShell, XdgSurface};
use smithay_client_toolkit::shell::xdg::window::{Window, WindowConfigure, WindowDecorations, WindowHandler};
use smithay_client_toolkit::shm::slot::SlotPool;
use smithay_client_toolkit::shm::{Shm, ShmHandler};
use smithay_client_toolkit::{delegate_registry, registry_handlers};

const BUILD: &str = concat!("lsm-bridge ", env!("CARGO_PKG_VERSION"));

struct Args {
    cid: u32,
    port: u32,
    secret: Vec<u8>,
}

fn args() -> Result<Args> {
    let mut cid = 3;
    let mut port = lsm_proto::AGENT_PORT;
    let mut secret_file = None;
    let mut it = std::env::args().skip(1);
    while let Some(a) = it.next() {
        let v = it.next().with_context(|| format!("{a} needs a value"))?;
        match a.as_str() {
            "--cid" => cid = v.parse().with_context(|| format!("--cid {v}"))?,
            "--port" => port = v.parse().with_context(|| format!("--port {v}"))?,
            "--secret-file" => secret_file = Some(v),
            _ => bail!("unknown argument {a}; usage: lsm-bridge --secret-file PATH [--cid N] [--port N]"),
        }
    }
    let path = secret_file.context("--secret-file PATH is required")?;
    let mut secret = std::fs::read(&path).with_context(|| format!("reading the shared secret {path}"))?;
    // spec.md, "Handshake": one trailing newline is not part of the secret.
    if secret.last() == Some(&b'\n') {
        secret.pop();
    }
    if secret.last() == Some(&b'\r') {
        secret.pop();
    }
    if secret.is_empty() || secret.len() > lsm_proto::MAX_SECRET {
        bail!("{path}: secret must be 1–{} bytes", lsm_proto::MAX_SECRET);
    }
    Ok(Args { cid, port, secret })
}

/// What the network thread hands the event loop.
enum Net {
    Message(Message),
    Ended(String),
}

fn connect(a: &Args) -> Result<vsock::VsockStream> {
    let mut s = vsock::VsockStream::connect_with_cid_port(a.cid, a.port)
        .with_context(|| format!("connecting to the agent at vsock CID {} port {}", a.cid, a.port))?;
    lsm_proto::write_message(
        &mut s,
        &Message::Hello(Hello {
            major: lsm_proto::MAJOR,
            minor: lsm_proto::MINOR,
            role: Role::Bridge,
            secret: a.secret.clone(),
            build: BUILD.into(),
        }),
    )?;
    match lsm_proto::read_message(&mut s)? {
        Message::Hello(h) if h.role == Role::Agent && h.major == lsm_proto::MAJOR => {
            eprintln!("connected to {} (protocol {}.{})", h.build, h.major, h.minor);
            Ok(s)
        }
        Message::Hello(h) => bail!("agent HELLO with role {:?}, protocol {}.{}", h.role, h.major, h.minor),
        Message::Goodbye(g) => bail!("agent refused: {:?} {}", g.code, g.reason),
        m => bail!("agent's first frame is not HELLO: {m:?}"),
    }
}

/// One macOS window: its pixels (BGRA, = Wayland ARGB8888 in memory) and its Wayland toplevel.
/// The Linux side of a guest window: a toplevel, or a popup for a menu.
enum Shell {
    Toplevel(Window),
    Popup(Popup),
}

impl Shell {
    fn wl_surface(&self) -> &wl_surface::WlSurface {
        match self {
            Shell::Toplevel(w) => w.wl_surface(),
            Shell::Popup(p) => p.wl_surface(),
        }
    }

    fn xdg_surface(&self) -> &xdg_surface::XdgSurface {
        match self {
            Shell::Toplevel(w) => w.xdg_surface(),
            Shell::Popup(p) => p.xdg_surface(),
        }
    }

    fn toplevel(&self) -> Option<&Window> {
        match self {
            Shell::Toplevel(w) => Some(w),
            Shell::Popup(_) => None,
        }
    }
}

struct GuestWindow {
    shell: Shell,
    /// The parent's id (0 = none), and the frame in guest points, from the last WindowState.
    parent: u32,
    frame: pb::Rect,
    width: u32,
    height: u32,
    scale: i32,
    image: Vec<u8>,
    damage: Vec<(i32, i32, i32, i32)>,
    configured: bool,
    /// Close / minimize / zoom, points relative to the window: the bridge handles clicks on them (minimize on Linux).
    buttons: Vec<pb::TitleButton>,
    maximized: bool,
    /// The buffer changed size: damage all of it, border included.
    resized: bool,
    /// The last size sent to the agent (points), so a repeated configure isn't sent again.
    requested: Option<(u32, u32)>,
    /// The size the compositor configured (points) while the guest's pixels still have another: the buffer is drawn
    /// at this size (old pixels inside it) until pixels of a new size arrive, because a committed buffer must match
    /// the configured size (xdg_toplevel.configure; KWin misplaces a maximized window otherwise).
    target: Option<(u32, u32)>,
    /// When the last Resize was sent, to log how long the guest took to show that size.
    resize_sent: Option<std::time::Instant>,
}

/// An invisible border around each window's pixels, in logical pixels: the window's edges for resizing, as other
/// client-side-decorated windows have. `xdg_surface.set_window_geometry` excludes it, so the compositor places, tiles
/// and maximizes the macOS window itself.
const BORDER: i32 = 8;

impl GuestWindow {
    /// The resize border's width: toplevels have one, menus don't.
    fn border(&self) -> i32 {
        if self.shell.toplevel().is_some() { BORDER } else { 0 }
    }

    /// Size in points (logical pixels).
    fn points(&self) -> (u32, u32) {
        (self.width / self.scale as u32, self.height / self.scale as u32)
    }

    /// The resize edge under a surface position (logical, border included), if it is in the border.
    fn edge_at(&self, x: f64, y: f64) -> Option<ResizeEdge> {
        if self.border() == 0 {
            return None;
        }
        let (w, h) = self.points();
        let b = f64::from(self.border());
        let (left, right) = (x < b, x >= b + f64::from(w));
        let (top, bottom) = (y < b, y >= b + f64::from(h));
        Some(match (top, bottom, left, right) {
            (true, _, true, _) => ResizeEdge::TopLeft,
            (true, _, _, true) => ResizeEdge::TopRight,
            (_, true, true, _) => ResizeEdge::BottomLeft,
            (_, true, _, true) => ResizeEdge::BottomRight,
            (true, ..) => ResizeEdge::Top,
            (_, true, ..) => ResizeEdge::Bottom,
            (_, _, true, _) => ResizeEdge::Left,
            (_, _, _, true) => ResizeEdge::Right,
            _ => return None,
        })
    }

    /// The enabled title-bar button under (x, y), in points.
    fn button_at(&self, x: f64, y: f64) -> Option<&pb::TitleButton> {
        self.buttons.iter().filter(|b| b.enabled).find(|b| b.rect.is_some_and(|r| contains(r, x, y)))
    }

    /// Whether `y` is in the title bar: the band the buttons sit centred in (a toolbar window's is taller).
    /// A window without buttons has none, so it can't be moved from Linux yet.
    fn in_title_bar(&self, y: f64) -> bool {
        let rects = self.buttons.iter().filter_map(|b| b.rect);
        let (Some(top), Some(bottom)) =
            (rects.clone().map(|r| r.y).min(), rects.map(|r| r.y + r.height as i32).max())
        else {
            return false;
        };
        y >= 0.0 && y < f64::from(bottom + top)
    }
}

fn contains(r: pb::Rect, x: f64, y: f64) -> bool {
    x >= f64::from(r.x)
        && y >= f64::from(r.y)
        && x < f64::from(r.x) + f64::from(r.width)
        && y < f64::from(r.y) + f64::from(r.height)
}

/// A left press in the title bar, not yet sent: it becomes a Linux window move if the pointer moves first
/// (`MOVE_THRESHOLD` points), otherwise a click in the guest (toolbar buttons live in this band too).
struct PendingPress {
    window: u32,
    x: f64,
    y: f64,
    serial: u32,
}
const MOVE_THRESHOLD: f64 = 4.0;

/// Linux keys as macOS keys, with the window-model decision's default policy (section 5, option B): Ctrl acts as
/// Command and Super as Control, so Ctrl+C/V/S/Z do what a Linux user expects.
fn mac_key(linux: u32) -> Option<u16> {
    use mac::*;
    Some(match lsm_proto::keymap::mac_key(linux)? {
        CONTROL => COMMAND,
        RIGHT_CONTROL => RIGHT_COMMAND,
        COMMAND => CONTROL,
        RIGHT_COMMAND => RIGHT_CONTROL,
        k => k,
    })
}

/// macOS modifier key codes (HIToolbox Events.h).
mod mac {
    pub const COMMAND: u16 = 0x37;
    pub const RIGHT_COMMAND: u16 = 0x36;
    pub const SHIFT: u16 = 0x38;
    pub const RIGHT_SHIFT: u16 = 0x3C;
    pub const OPTION: u16 = 0x3A;
    pub const RIGHT_OPTION: u16 = 0x3D;
    pub const CONTROL: u16 = 0x3B;
    pub const RIGHT_CONTROL: u16 = 0x3E;
}

fn modifier_bit(k: u16) -> u32 {
    use mac::*;
    (match k {
        SHIFT | RIGHT_SHIFT => pb::Modifier::Shift,
        CONTROL | RIGHT_CONTROL => pb::Modifier::Control,
        OPTION | RIGHT_OPTION => pb::Modifier::Option,
        COMMAND | RIGHT_COMMAND => pb::Modifier::Command,
        _ => pb::Modifier::None,
    }) as u32
}

struct State {
    registry: RegistryState,
    output: OutputState,
    compositor: CompositorState,
    shm: Shm,
    xdg: XdgShell,
    pool: SlotPool,
    windows: HashMap<u32, GuestWindow>,
    ended: Option<String>,
    /// For calloop callbacks, which don't receive one.
    qh: QueueHandle<State>,
    loop_handle: LoopHandle<'static, State>,
    /// The write half of the connection to the agent.
    agent: vsock::VsockStream,
    seat_state: SeatState,
    seat: Option<wl_seat::WlSeat>,
    pointer: Option<ThemedPointer>,
    keyboard: Option<wl_keyboard::WlKeyboard>,
    /// The window with keyboard focus.
    keyboard_window: Option<u32>,
    pending_press: Option<PendingPress>,
    /// The cursor last set, so it is set only when it changes.
    cursor: Option<CursorIcon>,
    /// A left press on a bridge-drawn title-bar button (window, kind); acted on at release over the same button,
    /// as macOS does.
    pressed_button: Option<(u32, i32)>,
    /// Keys sent down and not yet up: Linux code → macOS code. Released when the keyboard leaves, so no key stays
    /// stuck in the guest.
    keys_down: HashMap<u32, u16>,
    caps_lock: bool,
    /// Sheets and menus without a Linux window (logged once).
    unshown: std::collections::HashSet<u32>,
    /// The keyboard left the bridge's windows during this batch of events; if it didn't come back by the end of the
    /// batch, open menus in the guest are closed (see `after_dispatch`).
    keyboard_left: bool,
}

impl State {
    fn handle(&mut self, qh: &QueueHandle<Self>, m: Message) -> Result<()> {
        match m {
            Message::Control(pb::Control { msg: Some(control::Msg::WindowState(w)) }) => self.window_state(qh, w),
            Message::Control(pb::Control { msg: Some(control::Msg::WindowClosed(c)) }) => self.close(c.id),
            // spec.md, "Control messages": cases this side doesn't know are skipped.
            Message::Control(pb::Control { msg: None }) => {}
            Message::Control(pb::Control {
                msg:
                    Some(
                        control::Msg::Pointer(_)
                        | control::Msg::Key(_)
                        | control::Msg::Focus(_)
                        | control::Msg::PressTitleButton(_)
                        | control::Msg::Resize(_)
                        | control::Msg::HostOutputs(_),
                    ),
            }) => bail!("agent sent bridge-to-agent input"),
            Message::Pixels(p) => self.pixels(p)?,
            Message::Goodbye(g) => bail!("agent said goodbye: {:?} {}", g.code, g.reason),
            Message::Hello(_) => bail!("second HELLO from the agent"),
        }
        Ok(())
    }

    fn window_state(&mut self, qh: &QueueHandle<Self>, w: pb::WindowState) {
        // A sheet is part of its parent's pixels (the agent doesn't stream it), so it gets no Linux window.
        if w.role == pb::Role::Sheet as i32 {
            if self.unshown.insert(w.id) {
                eprintln!("window {}: sheet of window {}, shown inside it", w.id, w.parent);
            }
            return;
        }
        let title = if w.title.is_empty() { w.bundle_id.clone() } else { w.title.clone() };
        if let Some(gw) = self.windows.get_mut(&w.id) {
            if let Some(t) = gw.shell.toplevel() {
                t.set_title(title);
            }
            gw.buttons = w.title_buttons;
            gw.frame = w.frame.unwrap_or_default();
            return;
        }
        if w.role == pb::Role::Menu as i32 {
            self.create_menu(qh, w);
            return;
        }
        eprintln!("window {} ({}): \"{}\"", w.id, w.bundle_id, w.title);
        let surface = self.compositor.create_surface(qh);
        // No Linux title bar: the captured pixels already carry the macOS one (docs/decisions/0003-window-model.md,
        // "Decorations"). The title still names the window in the task bar.
        let window = self.xdg.create_window(surface, WindowDecorations::ClientOnly, qh);
        window.set_title(title);
        window.set_app_id(format!("lsm.{}", w.bundle_id));
        // Dialogs, sheets and utility panels stay above their parent (docs/decisions/0003-window-model.md, section 1);
        // placing a sheet against its parent's top edge comes with step 4 of LSM v0.
        if let Some(parent) = self.windows.get(&w.parent).and_then(|p| p.shell.toplevel()) {
            window.set_parent(Some(parent));
        }
        window.commit();
        self.windows.insert(
            w.id,
            GuestWindow {
                shell: Shell::Toplevel(window),
                parent: w.parent,
                frame: w.frame.unwrap_or_default(),
                width: 0,
                height: 0,
                scale: 1,
                image: vec![],
                damage: vec![],
                configured: false,
                buttons: w.title_buttons,
                maximized: false,
                resized: true,
                requested: None,
                target: None,
                resize_sent: None,
            },
        );
    }

    /// A macOS menu (a context menu, an open pop-up button's list) as an `xdg_popup` at its place relative to its
    /// parent (docs/decisions/0003-window-model.md, roles). Without a grab: the guest's menu tracks the pointer and
    /// keys by itself, and a grab needs the serial of the input that opened it, which may have been the agent's.
    /// The menu closes in the guest when the compositor dismisses the popup or the keyboard leaves for another app.
    fn create_menu(&mut self, qh: &QueueHandle<Self>, w: pb::WindowState) {
        let frame = w.frame.unwrap_or_default();
        let Some(parent) = self.windows.get(&w.parent) else {
            if self.unshown.insert(w.id) {
                eprintln!("window {}: menu of window {}, which has no Linux window: not shown", w.id, w.parent);
            }
            return;
        };
        if frame.width == 0 || frame.height == 0 {
            return;
        }
        // xdg_positioner.set_anchor_rect: the anchor must lie inside the parent's window geometry, so it is clamped
        // there and set_offset adds the rest: a context menu can open past its window's edge.
        let (dx, dy) = (frame.x - parent.frame.x, frame.y - parent.frame.y);
        let (pw, ph) = parent.points();
        let (ax, ay) = (dx.clamp(0, pw.max(1) as i32 - 1), dy.clamp(0, ph.max(1) as i32 - 1));
        let positioner = match XdgPositioner::new(&self.xdg) {
            Ok(p) => p,
            Err(e) => {
                eprintln!("window {}: no xdg_positioner for its menu: {e}", w.id);
                return;
            }
        };
        positioner.set_size(frame.width as i32, frame.height as i32);
        positioner.set_anchor_rect(ax, ay, 1, 1);
        positioner.set_anchor(Anchor::TopLeft);
        positioner.set_gravity(Gravity::BottomRight);
        positioner.set_offset(dx - ax, dy - ay);
        positioner.set_constraint_adjustment(ConstraintAdjustment::SlideX | ConstraintAdjustment::SlideY);
        let popup = match Popup::new(parent.shell.xdg_surface(), &positioner, qh, &self.compositor, &self.xdg) {
            Ok(p) => p,
            Err(e) => {
                eprintln!("window {}: menu popup failed: {e}", w.id);
                return;
            }
        };
        eprintln!("window {}: menu {}x{} at {dx},{dy} in window {}", w.id, frame.width, frame.height, w.parent);
        self.windows.insert(
            w.id,
            GuestWindow {
                shell: Shell::Popup(popup),
                parent: w.parent,
                frame,
                width: 0,
                height: 0,
                scale: 1,
                image: vec![],
                damage: vec![],
                configured: false,
                buttons: vec![],
                maximized: false,
                resized: true,
                requested: None,
                target: None,
                resize_sent: None,
            },
        );
    }

    /// Removes a window; its menus first (xdg_popup: a popup must be destroyed before its parent).
    fn close(&mut self, id: u32) {
        let menus: Vec<u32> = self
            .windows
            .iter()
            .filter(|(_, g)| g.parent == id && matches!(g.shell, Shell::Popup(_)))
            .map(|(k, _)| *k)
            .collect();
        for m in menus {
            self.close(m);
        }
        self.unshown.remove(&id);
        if self.windows.remove(&id).is_some() {
            eprintln!("window {id} closed");
        }
    }

    /// Closes the guest's open menus with Escape, which macOS menus take wherever the keyboard focus is.
    fn close_menus(&mut self, why: &str) {
        let Some((&menu, gw)) = self.windows.iter().find(|(_, g)| matches!(g.shell, Shell::Popup(_))) else { return };
        let window = gw.parent;
        let escape = u32::from(mac_key(1).expect("Escape (Linux key 1) is in proto/keymap.tsv"));
        eprintln!("window {menu}: {why}; closing the menu in the guest");
        for down in [true, false] {
            self.send(control::Msg::Key(pb::KeyInput { window, key_code: escape, down, repeat: false, modifiers: 0 }));
        }
    }

    /// After each batch of Wayland events.
    fn after_dispatch(&mut self) {
        if std::mem::take(&mut self.keyboard_left) && self.keyboard_window.is_none() {
            self.close_menus("keyboard went to another app");
        }
    }

    fn pixels(&mut self, p: Pixels) -> Result<()> {
        // Pixels can still arrive for a window the bridge no longer shows: ignore.
        let Some(gw) = self.windows.get_mut(&p.window_id) else { return Ok(()) };
        if !p.scale_x100.is_multiple_of(100) {
            bail!("window {}: scale {}% isn't a whole number; fractional scales aren't handled yet", p.window_id, p.scale_x100);
        }
        gw.scale = i32::from(p.scale_x100 / 100);
        if (gw.width, gw.height) != (p.width, p.height) {
            gw.width = p.width;
            gw.height = p.height;
            gw.image = vec![0; p.width as usize * p.height as usize * 4];
            gw.damage.clear();
            gw.resized = true;
            gw.target = None;
            // Logged once the pixels have the size last asked for: the time from the first request of a burst (an
            // interactive resize sends many) until the window shows the final size.
            if let (Some(t), Some((rw, rh))) = (gw.resize_sent, gw.requested) {
                let scale = p.scale_x100 as u32;
                if (p.width, p.height) == (rw * scale / 100, rh * scale / 100) {
                    gw.resize_sent = None;
                    eprintln!("window {}: {rw}x{rh} shown {} ms after the first resize request", p.window_id, t.elapsed().as_millis());
                }
            }
        }
        let stride = p.width as usize * 4;
        for r in &p.rects {
            let data = r.decode().inspect_err(|e| {
                // Kept for diagnosis: the compressed bytes that failed, next to the bridge log.
                let path = std::env::temp_dir().join(format!("lsm-bad-rect-{}-{}x{}.lz4", p.window_id, r.w, r.h));
                match std::fs::write(&path, &r.data) {
                    Ok(()) => eprintln!("window {}: rectangle {},{} {}x{} failed ({e}); its bytes are in {}", p.window_id, r.x, r.y, r.w, r.h, path.display()),
                    Err(w) => eprintln!("window {}: rectangle failed ({e}), and saving it failed: {w}", p.window_id),
                }
            })?;
            let row = r.w as usize * 4;
            for y in 0..r.h as usize {
                let dst = (r.y as usize + y) * stride + r.x as usize * 4;
                gw.image[dst..dst + row].copy_from_slice(&data[y * row..(y + 1) * row]);
            }
            gw.damage.push((r.x as i32, r.y as i32, r.w as i32, r.h as i32));
        }
        self.draw(p.window_id);
        Ok(())
    }

    fn draw(&mut self, id: u32) {
        let Some(gw) = self.windows.get_mut(&id) else { return };
        if !gw.configured || gw.width == 0 || gw.damage.is_empty() {
            return;
        }
        let (w, h) = (gw.width as i32, gw.height as i32);
        let (pw, ph) = gw.target.unwrap_or(gw.points());
        let border = gw.border();
        let b = border * gw.scale;
        let (bw, bh) = (pw as i32 * gw.scale + 2 * b, ph as i32 * gw.scale + 2 * b);
        let (buffer, canvas) = self
            .pool
            .create_buffer(bw, bh, bw * 4, wl_shm::Format::Argb8888)
            .expect("shared-memory buffer for a window");
        // The border is transparent; pool memory is reused, so it is cleared every time. SlotPool rounds slots up
        // (to 64 bytes here), so the canvas can be longer than the buffer.
        canvas[..(bw * bh * 4) as usize].fill(0);
        // The image, clipped to the buffer while it has an older size than the configured one. While the buffer is
        // larger, the old image's edge is stretched into the new space (columns and rows `EDGE` points in from the
        // right and bottom, clear of the rounded corners), so a growing window shows no transparent strips.
        const EDGE: i32 = 24;
        let (cw, ch) = (bw - 2 * b, bh - 2 * b);
        let row = w.min(cw) as usize * 4;
        let (ex, ey) = ((w - 1 - EDGE * gw.scale).max(0), (h - 1 - EDGE * gw.scale).max(0));
        for y in 0..ch {
            let sy = if y < h { y } else { ey } as usize;
            let dst = ((y + b) * bw + b) as usize * 4;
            let src = sy * w as usize * 4;
            canvas[dst..dst + row].copy_from_slice(&gw.image[src..src + row]);
            if cw > w {
                let px = src + ex as usize * 4;
                let fill: [u8; 4] = gw.image[px..px + 4].try_into().unwrap();
                for chunk in canvas[dst + row..dst + cw as usize * 4].as_chunks_mut::<4>().0 {
                    *chunk = fill;
                }
            }
        }
        let surface = gw.shell.wl_surface();
        surface.set_buffer_scale(gw.scale);
        gw.shell.xdg_surface().set_window_geometry(border, border, pw as i32, ph as i32);
        if std::mem::take(&mut gw.resized) {
            surface.damage_buffer(0, 0, bw, bh);
        }
        for (x, y, dw, dh) in gw.damage.drain(..) {
            surface.damage_buffer(x + b, y + b, dw, dh);
        }
        buffer.attach_to(surface).expect("attach buffer");
        surface.commit();
    }
}

impl State {
    fn send(&mut self, msg: control::Msg) {
        if self.ended.is_some() {
            return;
        }
        if let Err(e) = lsm_proto::write_message(&mut self.agent, &Message::Control(pb::Control { msg: Some(msg) })) {
            self.ended = Some(format!("sending input to the agent: {e:#}"));
        }
    }

    fn window_of(&self, surface: &wl_surface::WlSurface) -> Option<u32> {
        self.windows.iter().find(|(_, gw)| gw.shell.wl_surface() == surface).map(|(id, _)| *id)
    }

    fn modifiers(&self) -> u32 {
        let held = self.keys_down.values().fold(0, |m, &k| m | modifier_bit(k));
        held | if self.caps_lock { pb::Modifier::CapsLock as u32 } else { 0 }
    }

    fn pointer_input(&mut self, window: u32, kind: pb::pointer_input::Kind, (x, y): (f64, f64), button: u32, scroll: (f64, f64)) {
        let modifiers = self.modifiers();
        self.send(control::Msg::Pointer(pb::PointerInput {
            window,
            kind: kind as i32,
            x,
            y,
            button,
            scroll_x: scroll.0,
            scroll_y: scroll.1,
            modifiers,
        }));
    }

    fn key(&mut self, linux: u32, down: bool, repeat: bool) {
        let Some(window) = self.keyboard_window else { return };
        let mac = if down {
            let Some(mac) = mac_key(linux) else {
                eprintln!("key {linux} has no macOS key (proto/keymap.tsv): ignored");
                return;
            };
            self.keys_down.insert(linux, mac);
            mac
        } else {
            let Some(mac) = self.keys_down.remove(&linux) else { return };
            mac
        };
        let modifiers = self.modifiers();
        self.send(control::Msg::Key(pb::KeyInput { window, key_code: u32::from(mac), down, repeat, modifiers }));
    }

    fn title_button(&mut self, window: u32, kind: i32) {
        use pb::title_button::Kind;
        let Some(gw) = self.windows.get(&window) else { return };
        match (Kind::try_from(kind), gw.shell.toplevel()) {
            // Minimized on Linux; in the guest it would go to a Dock nobody sees.
            (Ok(Kind::Minimize), Some(t)) => t.set_minimized(),
            // The green button is the Linux window's maximize; the compositor's configure then resizes the guest.
            (Ok(Kind::Zoom), Some(t)) if gw.maximized => t.unset_maximized(),
            (Ok(Kind::Zoom), Some(t)) => t.set_maximized(),
            _ => self.send(control::Msg::PressTitleButton(pb::PressTitleButton { window, kind })),
        }
    }

    /// The host's monitors, for the agent's rooms (`HostOutputs` in proto/lsm.proto).
    fn send_outputs(&mut self) {
        let outputs: Vec<pb::Rect> = self
            .output
            .outputs()
            .filter_map(|o| self.output.info(&o))
            .filter_map(|i| {
                let (x, y) = i.logical_position?;
                let (w, h) = i.logical_size?;
                Some(pb::Rect { x, y, width: w as u32, height: h as u32 })
            })
            .collect();
        if outputs.is_empty() {
            return;
        }
        eprintln!("host outputs: {:?}", outputs.iter().map(|r| (r.width, r.height)).collect::<Vec<_>>());
        self.send(control::Msg::HostOutputs(pb::HostOutputs { outputs }));
    }
}

impl SeatHandler for State {
    fn seat_state(&mut self) -> &mut SeatState {
        &mut self.seat_state
    }
    fn new_seat(&mut self, _: &Connection, _: &QueueHandle<Self>, seat: wl_seat::WlSeat) {
        self.seat.get_or_insert(seat);
    }

    fn new_capability(&mut self, _: &Connection, qh: &QueueHandle<Self>, seat: wl_seat::WlSeat, c: Capability) {
        // SCTK calls new_seat only for seats announced after start-up (seat/mod.rs, new_global), so the seat that
        // was there from the start is first seen here.
        self.seat.get_or_insert_with(|| seat.clone());
        if c == Capability::Pointer && self.pointer.is_none() {
            let surface = self.compositor.create_surface(qh);
            match self.seat_state.get_pointer_with_theme::<_, ()>(qh, &seat, self.shm.wl_shm(), surface, ThemeSpec::default()) {
                Ok(p) => self.pointer = Some(p),
                Err(e) => self.ended = Some(format!("getting the pointer: {e}")),
            }
        }
        if c == Capability::Keyboard && self.keyboard.is_none() {
            // macOS doesn't repeat injected keys, so the bridge repeats at the compositor's rate.
            let repeat =
                Box::new(|state: &mut State, _: &wl_keyboard::WlKeyboard, e: KeyEvent| state.key(e.raw_code, true, true));
            match self.seat_state.get_keyboard_with_repeat(qh, &seat, None, self.loop_handle.clone(), repeat) {
                Ok(k) => self.keyboard = Some(k),
                Err(e) => self.ended = Some(format!("getting the keyboard: {e}")),
            }
        }
    }
    fn remove_capability(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_seat::WlSeat, c: Capability) {
        if c == Capability::Pointer {
            self.pointer = None;
        }
        if c == Capability::Keyboard
            && let Some(k) = self.keyboard.take()
        {
            k.release();
        }
    }
    fn remove_seat(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_seat::WlSeat) {}
}

impl PointerHandler for State {
    fn pointer_frame(&mut self, conn: &Connection, _: &QueueHandle<Self>, _: &wl_pointer::WlPointer, events: &[PointerEvent]) {
        use pb::pointer_input::Kind;
        const NO_SCROLL: (f64, f64) = (0.0, 0.0);
        for e in events {
            let Some(id) = self.window_of(&e.surface) else { continue };
            let edge = self.windows[&id].edge_at(e.position.0, e.position.1);
            // Points relative to the macOS window (the border is outside it).
            let border = f64::from(self.windows[&id].border());
            let at = (e.position.0 - border, e.position.1 - border);
            match e.kind {
                PointerEventKind::Enter { .. } | PointerEventKind::Motion { .. } => {
                    // The guest's cursor isn't captured; show the host's, a resize arrow over the border.
                    let icon = edge.map_or(CursorIcon::Default, resize_cursor);
                    if self.cursor != Some(icon) {
                        if let Some(p) = &self.pointer {
                            let _ = p.set_cursor(conn, icon);
                        }
                        self.cursor = Some(icon);
                    }
                    if let Some(p) = &self.pending_press {
                        if (at.0 - p.x).hypot(at.1 - p.y) >= MOVE_THRESHOLD {
                            let p = self.pending_press.take().unwrap();
                            match (self.windows.get(&p.window).and_then(|g| g.shell.toplevel()), &self.seat) {
                                (Some(t), Some(seat)) => {
                                    eprintln!("window {}: title-bar drag, asking the compositor to move it", p.window);
                                    t.move_(seat, p.serial);
                                }
                                _ => eprintln!("window {}: title-bar drag, but no seat to move it with", p.window),
                            }
                        }
                        continue;
                    }
                    if edge.is_none() {
                        self.pointer_input(id, Kind::Motion, at, 0, NO_SCROLL);
                    }
                }
                PointerEventKind::Leave { .. } => {
                    self.cursor = None;
                }
                PointerEventKind::Press { button, serial, .. } => {
                    let Some(b) = mac_button(button) else { continue };
                    let gw = &self.windows[&id];
                    if let Some(edge) = edge {
                        if b == 0 {
                            match (&self.seat, gw.shell.toplevel()) {
                                (Some(seat), Some(t)) => t.resize(seat, serial, edge),
                                _ => eprintln!("window {id}: edge drag, but no seat to resize with"),
                            }
                        }
                        continue;
                    }
                    if b == 0 {
                        if let Some(tb) = gw.button_at(at.0, at.1) {
                            self.pressed_button = Some((id, tb.kind));
                            continue;
                        }
                        if gw.in_title_bar(at.1) {
                            self.pending_press = Some(PendingPress { window: id, x: at.0, y: at.1, serial });
                            continue;
                        }
                    }
                    self.pointer_input(id, Kind::Press, at, b, NO_SCROLL);
                }
                PointerEventKind::Release { button, .. } => {
                    let Some(b) = mac_button(button) else { continue };
                    if b == 0 {
                        if let Some((w, kind)) = self.pressed_button.take() {
                            if w == id && self.windows[&id].button_at(at.0, at.1).is_some_and(|tb| tb.kind == kind) {
                                self.title_button(id, kind);
                            }
                            continue;
                        }
                        if let Some(p) = self.pending_press.take() {
                            // Not moved: it was a click.
                            self.pointer_input(p.window, Kind::Press, (p.x, p.y), 0, NO_SCROLL);
                        }
                    }
                    if edge.is_none() {
                        self.pointer_input(id, Kind::Release, at, b, NO_SCROLL);
                    }
                }
                PointerEventKind::Axis { horizontal, vertical, .. } => {
                    if edge.is_none() && (horizontal.absolute != 0.0 || vertical.absolute != 0.0) {
                        self.pointer_input(id, Kind::Scroll, at, 0, (horizontal.absolute, vertical.absolute));
                    }
                }
            }
        }
    }
}

fn resize_cursor(edge: ResizeEdge) -> CursorIcon {
    match edge {
        ResizeEdge::Top => CursorIcon::NResize,
        ResizeEdge::Bottom => CursorIcon::SResize,
        ResizeEdge::Left => CursorIcon::WResize,
        ResizeEdge::Right => CursorIcon::EResize,
        ResizeEdge::TopLeft => CursorIcon::NwResize,
        ResizeEdge::TopRight => CursorIcon::NeResize,
        ResizeEdge::BottomLeft => CursorIcon::SwResize,
        _ => CursorIcon::SeResize,
    }
}

/// Linux button codes (input-event-codes.h: BTN_LEFT 0x110, BTN_RIGHT 0x111, BTN_MIDDLE 0x112, then side and extra
/// buttons) → macOS button numbers (0 left, 1 right, 2 middle, 3… others).
fn mac_button(linux: u32) -> Option<u32> {
    (BTN_LEFT..BTN_LEFT + 8).contains(&linux).then(|| linux - BTN_LEFT)
}

impl KeyboardHandler for State {
    fn enter(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &wl_keyboard::WlKeyboard,
        surface: &wl_surface::WlSurface,
        _: u32,
        _: &[u32],
        _: &[Keysym],
    ) {
        let Some(id) = self.window_of(surface) else { return };
        self.keyboard_window = Some(id);
        self.keyboard_left = false;
        self.send(control::Msg::Focus(pb::Focus { window: id }));
    }
    fn leave(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_keyboard::WlKeyboard, _: &wl_surface::WlSurface, _: u32) {
        let held: Vec<u32> = self.keys_down.keys().copied().collect();
        for k in held {
            self.key(k, false, false);
        }
        self.keyboard_window = None;
        self.keyboard_left = true;
    }
    fn press_key(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_keyboard::WlKeyboard, _: u32, e: KeyEvent) {
        self.key(e.raw_code, true, false);
    }
    fn repeat_key(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_keyboard::WlKeyboard, _: u32, e: KeyEvent) {
        self.key(e.raw_code, true, true);
    }
    fn release_key(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_keyboard::WlKeyboard, _: u32, e: KeyEvent) {
        self.key(e.raw_code, false, false);
    }
    fn update_modifiers(
        &mut self,
        _: &Connection,
        _: &QueueHandle<Self>,
        _: &wl_keyboard::WlKeyboard,
        _: u32,
        m: Modifiers,
        _: RawModifiers,
        _: u32,
    ) {
        self.caps_lock = m.caps_lock;
    }
}

impl CompositorHandler for State {
    fn scale_factor_changed(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: i32) {}
    fn transform_changed(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: wl_output::Transform) {}
    fn frame(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: u32) {}
    fn surface_enter(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: &wl_output::WlOutput) {}
    fn surface_leave(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: &wl_output::WlOutput) {}
}

impl OutputHandler for State {
    fn output_state(&mut self) -> &mut OutputState {
        &mut self.output
    }
    fn new_output(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {
        self.send_outputs();
    }
    fn update_output(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {
        self.send_outputs();
    }
    fn output_destroyed(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {
        self.send_outputs();
    }
}

impl WindowHandler for State {
    fn request_close(&mut self, _: &Connection, _: &QueueHandle<Self>, window: &Window) {
        // Press the macOS close button: the app decides (it may ask to save); its window, and so the Linux one,
        // goes when the agent reports it closed.
        let Some(id) = self.windows.iter().find(|(_, gw)| gw.shell.toplevel() == Some(window)).map(|(id, _)| *id) else { return };
        self.title_button(id, pb::title_button::Kind::Close as i32);
    }

    fn configure(&mut self, _: &Connection, _: &QueueHandle<Self>, window: &Window, c: WindowConfigure, _: u32) {
        // Linux decides the size (docs/decisions/0003-window-model.md, section 2): a size the compositor gives is
        // sent to the agent, which resizes the macOS window; the buffer follows once the new pixels arrive.
        let Some(id) = self.windows.iter().find(|(_, gw)| gw.shell.toplevel() == Some(window)).map(|(id, _)| *id) else { return };
        let gw = self.windows.get_mut(&id).unwrap();
        gw.configured = true;
        gw.maximized = c.is_maximized();
        gw.resized = true;
        gw.damage.push((0, 0, gw.width as i32, gw.height as i32));
        let resize = match c.new_size {
            (Some(w), Some(h)) if gw.width > 0 => {
                let size = (w.get(), h.get());
                gw.target = (size != gw.points()).then_some(size);
                // Also when it equals the current pixels but the guest was last asked for another size (unmaximized
                // before the maximized pixels came).
                (size != gw.points() || gw.requested.is_some_and(|r| r != size)).then_some(size)
            }
            _ => None,
        };
        if let Some((width, height)) = resize {
            gw.requested = Some((width, height));
            gw.resize_sent.get_or_insert_with(std::time::Instant::now);
            self.send(control::Msg::Resize(pb::Resize { window: id, width, height }));
        }
        self.draw(id);
    }
}

impl PopupHandler for State {
    fn configure(&mut self, _: &Connection, _: &QueueHandle<Self>, popup: &Popup, _: PopupConfigure) {
        let Some(id) = self.window_of(popup.wl_surface()) else { return };
        let gw = self.windows.get_mut(&id).unwrap();
        gw.configured = true;
        gw.resized = true;
        gw.damage.push((0, 0, gw.width as i32, gw.height as i32));
        self.draw(id);
    }

    fn done(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &Popup) {
        self.close_menus("the compositor dismissed the menu");
    }
}

impl ShmHandler for State {
    fn shm_state(&mut self) -> &mut Shm {
        &mut self.shm
    }
}

impl ProvidesRegistryState for State {
    fn registry(&mut self) -> &mut RegistryState {
        &mut self.registry
    }
    registry_handlers!(OutputState, SeatState);
}

delegate_registry!(State);
smithay_client_toolkit::delegate_dispatch2!(State);

fn main() -> Result<()> {
    let args = args()?;
    let mut stream = connect(&args)?;

    let conn = Connection::connect_to_env().context("connecting to the Wayland compositor")?;
    let (globals, queue) = registry_queue_init(&conn)?;
    let qh = queue.handle();
    let mut event_loop: EventLoop<'static, State> = EventLoop::try_new()?;
    let agent = stream.try_clone().context("cloning the agent socket for writing")?;
    WaylandSource::new(conn.clone(), queue).insert(event_loop.handle()).map_err(|e| anyhow::anyhow!("{e}"))?;

    // Bounded: see the module comment.
    let (tx, rx) = channel::sync_channel::<Net>(4);
    std::thread::spawn(move || {
        let reason = loop {
            match lsm_proto::read_message(&mut stream) {
                Ok(m) => {
                    if tx.send(Net::Message(m)).is_err() {
                        return;
                    }
                }
                Err(e) => break e.to_string(),
            }
        };
        let _ = tx.send(Net::Ended(reason));
    });
    event_loop
        .handle()
        .insert_source(rx, |event, _, state: &mut State| {
            let reason = match event {
                Event::Msg(Net::Message(m)) => {
                    let qh = state.qh.clone();
                    match state.handle(&qh, m) {
                        Ok(()) => return,
                        Err(e) => format!("{e:#}"),
                    }
                }
                Event::Msg(Net::Ended(r)) => r,
                Event::Closed => "network thread ended".into(),
            };
            state.ended.get_or_insert(reason);
        })
        .map_err(|e| anyhow::anyhow!("{e}"))?;

    let shm = Shm::bind(&globals, &qh).context("wl_shm")?;
    let mut state = State {
        registry: RegistryState::new(&globals),
        output: OutputState::new(&globals, &qh),
        compositor: CompositorState::bind(&globals, &qh).context("wl_compositor")?,
        pool: SlotPool::new(4 << 20, &shm).context("shared-memory pool")?,
        shm,
        xdg: XdgShell::bind(&globals, &qh).context("xdg_wm_base")?,
        windows: HashMap::new(),
        ended: None,
        qh: qh.clone(),
        loop_handle: event_loop.handle(),
        agent,
        seat_state: SeatState::new(&globals, &qh),
        seat: None,
        pointer: None,
        keyboard: None,
        keyboard_window: None,
        pending_press: None,
        cursor: None,
        pressed_button: None,
        keys_down: HashMap::new(),
        caps_lock: false,
        unshown: Default::default(),
        keyboard_left: false,
    };
    while state.ended.is_none() {
        event_loop.dispatch(Duration::from_millis(100), &mut state)?;
        state.after_dispatch();
    }
    let reason = state.ended.unwrap();
    bail!("connection to the agent ended: {reason}")
}

