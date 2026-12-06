// SPDX-License-Identifier: GPL-2.0-or-later
//! lsm-bridge: shows the macOS windows the guest agent streams as Wayland windows (step 1 of LSM v0: windows
//! visible, no input yet).
//!
//!   lsm-bridge --secret-file PATH [--cid 3] [--port 6100]
//!
//! A network thread connects over vsock (proto/spec.md, "Transport"), does the handshake and forwards every frame
//! through a bounded channel to the Wayland event loop; when the loop falls behind, the thread blocks, the agent's
//! writes block, and the agent drops frames (it then sends whole windows, so nothing is lost).

use std::collections::HashMap;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use lsm_proto::pb::{self, control};
use lsm_proto::{Hello, Message, Pixels, Role};
use smithay_client_toolkit::compositor::{CompositorHandler, CompositorState};
use smithay_client_toolkit::output::{OutputHandler, OutputState};
use smithay_client_toolkit::reexports::calloop::channel::{self, Event};
use smithay_client_toolkit::reexports::calloop::EventLoop;
use smithay_client_toolkit::reexports::calloop_wayland_source::WaylandSource;
use smithay_client_toolkit::reexports::client::globals::registry_queue_init;
use smithay_client_toolkit::reexports::client::protocol::{wl_output, wl_shm, wl_surface};
use smithay_client_toolkit::reexports::client::{Connection, QueueHandle};
use smithay_client_toolkit::registry::{ProvidesRegistryState, RegistryState};
use smithay_client_toolkit::shell::WaylandSurface;
use smithay_client_toolkit::shell::xdg::XdgShell;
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
struct GuestWindow {
    window: Window,
    width: u32,
    height: u32,
    scale: i32,
    image: Vec<u8>,
    damage: Vec<(i32, i32, i32, i32)>,
    configured: bool,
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
}

impl State {
    fn handle(&mut self, qh: &QueueHandle<Self>, m: Message) -> Result<()> {
        match m {
            Message::Control(pb::Control { msg: Some(control::Msg::WindowState(w)) }) => self.window_state(qh, w),
            Message::Control(pb::Control { msg: Some(control::Msg::WindowClosed(c)) }) => {
                self.windows.remove(&c.id);
                eprintln!("window {} closed", c.id);
            }
            // spec.md, "Control messages": cases this side doesn't know are skipped.
            Message::Control(pb::Control { msg: None }) => {}
            Message::Pixels(p) => self.pixels(p)?,
            Message::Goodbye(g) => bail!("agent said goodbye: {:?} {}", g.code, g.reason),
            Message::Hello(_) => bail!("second HELLO from the agent"),
        }
        Ok(())
    }

    fn window_state(&mut self, qh: &QueueHandle<Self>, w: pb::WindowState) {
        // A sheet is part of its parent's pixels (the agent doesn't stream it), so it gets no Linux window.
        if w.role == pb::Role::Sheet as i32 {
            eprintln!("window {}: sheet of window {}, shown inside it", w.id, w.parent);
            return;
        }
        let title = if w.title.is_empty() { w.bundle_id.clone() } else { w.title.clone() };
        if let Some(gw) = self.windows.get(&w.id) {
            gw.window.set_title(title);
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
        if let Some(parent) = self.windows.get(&w.parent) {
            window.set_parent(Some(&parent.window));
        }
        window.commit();
        self.windows.insert(
            w.id,
            GuestWindow { window, width: 0, height: 0, scale: 1, image: vec![], damage: vec![], configured: false },
        );
    }

    fn pixels(&mut self, p: Pixels) -> Result<()> {
        // A window closed on the Linux side keeps streaming until the agent learns of it (no input yet): ignore.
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
        }
        let stride = p.width as usize * 4;
        for r in &p.rects {
            let data = r.decode()?;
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
        let (buffer, canvas) = self
            .pool
            .create_buffer(w, h, w * 4, wl_shm::Format::Argb8888)
            .expect("shared-memory buffer for a window");
        // SlotPool rounds slots up (to 64 bytes here), so the canvas can be longer than the image.
        canvas[..gw.image.len()].copy_from_slice(&gw.image);
        let surface = gw.window.wl_surface();
        surface.set_buffer_scale(gw.scale);
        for (x, y, dw, dh) in gw.damage.drain(..) {
            surface.damage_buffer(x, y, dw, dh);
        }
        buffer.attach_to(surface).expect("attach buffer");
        surface.commit();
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
    fn new_output(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {}
    fn update_output(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {}
    fn output_destroyed(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {}
}

impl WindowHandler for State {
    fn request_close(&mut self, _: &Connection, _: &QueueHandle<Self>, window: &Window) {
        // No input path to the guest yet, so the macOS window stays open; only its Linux window goes.
        self.windows.retain(|id, gw| {
            let keep = gw.window != *window;
            if !keep {
                eprintln!("window {id}: closed on the Linux side only (closing macOS windows comes with input)");
            }
            keep
        });
    }

    fn configure(&mut self, _: &Connection, _: &QueueHandle<Self>, window: &Window, _: WindowConfigure, _: u32) {
        // The guest decides the size (docs/decisions/0003-window-model.md, section 2); the compositor's suggestion
        // is ignored until resizing is wired to the guest.
        let id = self.windows.iter_mut().find(|(_, gw)| gw.window == *window).map(|(id, gw)| {
            gw.configured = true;
            gw.damage.push((0, 0, gw.width as i32, gw.height as i32));
            *id
        });
        if let Some(id) = id {
            self.draw(id);
        }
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
    registry_handlers!(OutputState);
}

delegate_registry!(State);
smithay_client_toolkit::delegate_dispatch2!(State);

fn main() -> Result<()> {
    let args = args()?;
    let mut stream = connect(&args)?;

    let conn = Connection::connect_to_env().context("connecting to the Wayland compositor")?;
    let (globals, queue) = registry_queue_init(&conn)?;
    let qh = queue.handle();
    let mut event_loop: EventLoop<State> = EventLoop::try_new()?;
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
    };
    while state.ended.is_none() {
        event_loop.dispatch(Duration::from_millis(100), &mut state)?;
    }
    let reason = state.ended.unwrap();
    bail!("connection to the agent ended: {reason}")
}

