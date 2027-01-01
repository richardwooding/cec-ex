//! The native half of the `cec_playback` Hex package: Rustler bindings for
//! the [`cec-playback`](https://crates.io/crates/cec-playback) crate.
//!
//! Nothing here is public API; the Elixir modules `CecPlayback` and
//! `CecPlayback.Native` wrap it.
//!
//! Threading: [`open`] opens the adapter on a dirty IO scheduler, then runs
//! [`Device::run`] on a dedicated thread. Events (from that thread, or from
//! `one_touch_play` on a dirty scheduler) go through a channel to a mailer
//! thread, which sends each to the owner process (the `CecPlayback`
//! GenServer) as `{:cec_playback_native, event}` with
//! [`OwnedEnv::send_and_clear`] (which may not be called on a scheduler
//! thread); nothing waits for the BEAM. [`close`] stops it with the crate's
//! [`StopToken`] and joins it: the thread returns within `POLL_INTERVAL`
//! (250 ms), and once `close` returns the file descriptor is closed.
//!
//! Cleanup without `close`: the resource monitors its owner, and stops the
//! thread when the owner exits; dropping the resource (garbage collection)
//! stops it too; and the thread stops by itself if a send fails because the
//! owner is gone.

use std::sync::{mpsc, Arc, Mutex, MutexGuard, PoisonError};
use std::thread::JoinHandle;

use cec_playback::{
    Device, Error as CecError, Event, EventSink, LogicalAddr, Options, PhysAddr, State, StopToken,
    VolumeTarget,
};
use rustler::env::OwnedEnv;
use rustler::{Atom, Encoder, Env, LocalPid, Monitor, NifResult, Resource, ResourceArc, Term};

mod transport;
use transport::AnyTransport;

#[cfg(feature = "test-helpers")]
mod mock;
#[cfg(all(feature = "test-helpers", target_os = "linux"))]
mod vivid_tv;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        nil,
        cec_playback_native,
        key,
        active_source,
        inactive_source,
        standby,
        connected,
        disconnected,
        closed,
        // Volume targets.
        auto,
        tv,
        audio_system,
        // Error fields and codes.
        code,
        message,
        errno,
        syscall,
        unsupported,
        io,
        device,
        other,
    }
}

pub(crate) fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

// ---------------------------------------------------------------------------
// Errors

/// The POSIX name of an errno, as an atom name (`enoent`), for the errors
/// a CEC device node commonly gives. `None` for anything else, which is
/// then reported as the number.
#[cfg(unix)]
fn errno_name(n: i32) -> Option<&'static str> {
    Some(match n {
        libc::EPERM => "eperm",
        libc::ENOENT => "enoent",
        libc::EINTR => "eintr",
        libc::EIO => "eio",
        libc::ENXIO => "enxio",
        libc::EBADF => "ebadf",
        libc::EAGAIN => "eagain",
        libc::ENOMEM => "enomem",
        libc::EACCES => "eacces",
        libc::EFAULT => "efault",
        libc::EBUSY => "ebusy",
        libc::ENODEV => "enodev",
        libc::ENOTDIR => "enotdir",
        libc::EISDIR => "eisdir",
        libc::EINVAL => "einval",
        libc::ENFILE => "enfile",
        libc::EMFILE => "emfile",
        libc::ENOTTY => "enotty",
        libc::ENOSPC => "enospc",
        libc::EROFS => "erofs",
        libc::ENAMETOOLONG => "enametoolong",
        libc::ENOSYS => "enosys",
        libc::ELOOP => "eloop",
        libc::ENOTCONN => "enotconn",
        libc::ETIMEDOUT => "etimedout",
        libc::EHOSTDOWN => "ehostdown",
        _ => return None,
    })
}

#[cfg(not(unix))]
fn errno_name(_: i32) -> Option<&'static str> {
    None
}

/// A `cec_playback::Error` flattened into a map, which
/// `CecPlayback.Error.from_native/1` turns into the exception struct:
/// `%{code: :io, message: "cec: open: ...", errno: :enoent, syscall: "open"}`.
pub(crate) fn encode_error<'a>(env: Env<'a>, e: &CecError) -> Term<'a> {
    let nil = atoms::nil().encode(env);
    let (code, errno, syscall) = match e {
        CecError::Unsupported => (atoms::unsupported(), nil, nil),
        CecError::Io { context, source } => {
            let errno = match source.raw_os_error() {
                Some(n) => match errno_name(n) {
                    Some(name) => Atom::from_str(env, name)
                        .map(|a| a.encode(env))
                        .unwrap_or_else(|_| n.encode(env)),
                    None => n.encode(env),
                },
                None => nil,
            };
            (atoms::io(), errno, (*context).encode(env))
        }
        CecError::Device => (atoms::device(), nil, nil),
        _ => (atoms::other(), nil, nil),
    };
    Term::map_from_pairs(
        env,
        &[
            (atoms::code().encode(env), code.encode(env)),
            (atoms::message().encode(env), e.to_string().encode(env)),
            (atoms::errno().encode(env), errno),
            (atoms::syscall().encode(env), syscall),
        ],
    )
    .expect("distinct map keys")
}

// ---------------------------------------------------------------------------
// Events

/// What the device side hands to the mailer thread.
enum Note {
    Event(Event),
    /// `Device::run` failed; `Closed` follows.
    Error(CecError),
    /// The device thread has stopped and dropped its reference to the
    /// adapter. The last note.
    Closed,
}

/// A message for the owner, before it is encoded.
enum Out {
    Key(u8, bool),
    Atom(Atom),
    Error(CecError),
}

/// Queues device events for the mailer thread. Events can be emitted on
/// the device thread or, from `one_touch_play`, on a dirty scheduler,
/// where `OwnedEnv::send_and_clear` may not be called; the queue never
/// blocks either.
struct Sink(mpsc::Sender<Note>);

impl EventSink for Sink {
    fn send(&self, event: Event) -> bool {
        self.0.send(Note::Event(event)).is_ok()
    }
}

/// Starts the thread that sends `{:cec_playback_native, event}` messages
/// to the owner, in order. It ends after `Note::Closed`, or when every
/// sender is gone. If the owner has exited, it stops the device: nobody is
/// left to close it.
fn spawn_mailer(owner: LocalPid, stop: StopToken, rx: mpsc::Receiver<Note>) -> std::io::Result<()> {
    std::thread::Builder::new()
        .name("cec-playback-mailer".into())
        .spawn(move || {
            let mut env = OwnedEnv::new();
            for note in rx {
                let event = match note {
                    Note::Event(ev) => match ev {
                        Event::Key { key, pressed } => Out::Key(key.code(), pressed),
                        Event::ActiveSource => Out::Atom(atoms::active_source()),
                        Event::InactiveSource => Out::Atom(atoms::inactive_source()),
                        Event::Standby => Out::Atom(atoms::standby()),
                        Event::Connected => Out::Atom(atoms::connected()),
                        Event::Disconnected => Out::Atom(atoms::disconnected()),
                        // Event is #[non_exhaustive]: skip events a newer
                        // crate adds until the bindings know about them.
                        _ => continue,
                    },
                    Note::Error(e) => Out::Error(e),
                    Note::Closed => Out::Atom(atoms::closed()),
                };
                let last = matches!(event, Out::Atom(a) if a == atoms::closed());
                let sent = env.send_and_clear(&owner, |env| {
                    let event = match &event {
                        Out::Key(code, pressed) => (atoms::key(), *code, *pressed).encode(env),
                        Out::Atom(a) => a.encode(env),
                        Out::Error(e) => (atoms::error(), encode_error(env, e)).encode(env),
                    };
                    (atoms::cec_playback_native(), event).encode(env)
                });
                if sent.is_err() {
                    stop.stop();
                }
                if last {
                    break;
                }
            }
        })
        .map(drop)
}

// ---------------------------------------------------------------------------
// The device resource

struct Running {
    device: Arc<Device<AnyTransport>>,
    stop: StopToken,
    thread: Option<JoinHandle<()>>,
    monitor: Option<Monitor>,
}

/// A `cec_playback::Device` running on its own thread.
pub struct DeviceResource {
    running: Mutex<Option<Running>>,
    osd_name: String,
}

impl DeviceResource {
    fn device(&self) -> Option<Arc<Device<AnyTransport>>> {
        lock(&self.running).as_ref().map(|r| r.device.clone())
    }
}

#[rustler::resource_impl]
impl Resource for DeviceResource {
    /// The owner exited without closing the device: close it without
    /// waiting. The thread stops within `POLL_INTERVAL` and drops the last
    /// reference to the adapter, closing the fd.
    fn down<'a>(&'a self, _env: Env<'a>, _pid: LocalPid, _mon: Monitor) {
        if let Some(r) = lock(&self.running).take() {
            r.stop.stop();
        }
    }
}

impl Drop for DeviceResource {
    /// Garbage-collected while still running: stop the thread. It drops its
    /// reference to the device, closing the fd, within `POLL_INTERVAL`.
    fn drop(&mut self) {
        let running = self
            .running
            .get_mut()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(r) = running.take() {
            r.stop.stop();
        }
    }
}

/// The `:volume_target` option (`:auto`, `:tv` or `:audio_system`) as the
/// crate's [`VolumeTarget`]; anything else raises `ArgumentError`.
fn volume_target(a: Atom) -> NifResult<VolumeTarget> {
    if a == atoms::auto() {
        Ok(VolumeTarget::Auto)
    } else if a == atoms::tv() {
        Ok(VolumeTarget::Tv)
    } else if a == atoms::audio_system() {
        Ok(VolumeTarget::AudioSystem)
    } else {
        Err(rustler::Error::BadArg)
    }
}

/// Opens the adapter at `path` and starts the device thread, which sends
/// events to `owner`. Returns `{:ok, resource}` or `{:error, map}`. The
/// options are cec-playback's `Options` fields, in their order.
#[rustler::nif(schedule = "DirtyIo")]
fn open<'a>(
    env: Env<'a>,
    path: String,
    osd_name: String,
    wake_tv: bool,
    volume_target: Atom,
    match_tv_vendor: bool,
    owner: LocalPid,
) -> NifResult<Term<'a>> {
    let volume_target = self::volume_target(volume_target)?;
    let transport = match AnyTransport::open(&path, &osd_name) {
        Ok(t) => t,
        Err(e) => return Ok((atoms::error(), encode_error(env, &e)).encode(env)),
    };
    let stop = StopToken::new();
    let (tx, rx) = mpsc::channel();
    let options = Options::default()
        .with_wake_tv(wake_tv)
        .with_volume_target(volume_target)
        .with_match_tv_vendor(match_tv_vendor);
    let device = Arc::new(Device::new(transport, options, Sink(tx.clone())));

    let resource = ResourceArc::new(DeviceResource {
        running: Mutex::new(None),
        osd_name: device.osd_name().to_owned(),
    });
    // Monitor the owner before the thread starts, so that an owner that
    // has already exited is noticed (the monitor fires at once).
    let monitor = env.monitor(&resource, &owner);
    if monitor.is_none() {
        // The owner is gone: don't start.
        return Ok((atoms::error(), atoms::closed()).encode(env));
    }

    spawn_mailer(owner, stop.clone(), rx)
        .map_err(|e| rustler::Error::Term(Box::new(format!("cec: spawn mailer thread: {e}"))))?;
    let thread = std::thread::Builder::new()
        .name("cec-playback".into())
        .spawn({
            let (device, stop) = (device.clone(), stop.clone());
            move || {
                let result = device.run(&stop);
                // Drop our reference to the adapter before saying we are
                // done. (The resource still holds one until `close`.)
                drop(device);
                if let Err(e) = result {
                    let _ = tx.send(Note::Error(e));
                }
                let _ = tx.send(Note::Closed);
            }
        })
        .map_err(|e| rustler::Error::Term(Box::new(format!("cec: spawn device thread: {e}"))))?;

    *lock(&resource.running) = Some(Running {
        device,
        stop,
        thread: Some(thread),
        monitor,
    });
    Ok((atoms::ok(), resource).encode(env))
}

/// Stops the device thread, waits for it (at most about 250 ms) and drops
/// the adapter, closing the fd. Idempotent.
#[rustler::nif(schedule = "DirtyIo")]
fn close(env: Env, resource: ResourceArc<DeviceResource>) -> Atom {
    let running = lock(&resource.running).take();
    if let Some(mut r) = running {
        r.stop.stop();
        if let Some(mon) = r.monitor.take() {
            env.demonitor(&resource, &mon);
        }
        if let Some(t) = r.thread.take() {
            let _ = t.join();
        }
        // `r.device` is the last reference: the adapter closes here.
    }
    atoms::ok()
}

/// One Touch Play. False if the device is closed.
#[rustler::nif(schedule = "DirtyIo")]
fn one_touch_play(resource: ResourceArc<DeviceResource>) -> bool {
    resource.device().map(|d| d.one_touch_play()).is_some()
}

/// Asks the TV to go to standby. False if the device is closed.
#[rustler::nif(schedule = "DirtyIo")]
fn standby_tv(resource: ResourceArc<DeviceResource>) -> bool {
    resource.device().map(|d| d.standby_tv()).is_some()
}

/// Presses and releases Volume Up on the volume target. False if the
/// device is closed.
#[rustler::nif(schedule = "DirtyIo")]
fn volume_up(resource: ResourceArc<DeviceResource>) -> bool {
    resource.device().map(|d| d.volume_up()).is_some()
}

/// Presses and releases Volume Down on the volume target. False if the
/// device is closed.
#[rustler::nif(schedule = "DirtyIo")]
fn volume_down(resource: ResourceArc<DeviceResource>) -> bool {
    resource.device().map(|d| d.volume_down()).is_some()
}

/// Presses and releases Mute (a toggle) on the volume target. False if the
/// device is closed.
#[rustler::nif(schedule = "DirtyIo")]
fn mute(resource: ResourceArc<DeviceResource>) -> bool {
    resource.device().map(|d| d.mute()).is_some()
}

/// Whether an audio system (logical address 5) has been seen on the bus
/// since the HDMI link came up. False if the device is closed.
#[rustler::nif]
fn audio_system_present(resource: ResourceArc<DeviceResource>) -> bool {
    resource.device().is_some_and(|d| d.audio_system_present())
}

/// Whether the device is the active source.
#[rustler::nif]
fn active(resource: ResourceArc<DeviceResource>) -> bool {
    resource.device().is_some_and(|d| d.is_active())
}

/// The OSD name the device uses (after truncation and defaulting).
#[rustler::nif]
fn osd_name(resource: ResourceArc<DeviceResource>) -> String {
    resource.osd_name.clone()
}

/// The TV's vendor ID from its `<Device Vendor ID>` (asked for on each
/// connect, forgotten on disconnect), or nil until the TV has answered or
/// if the device is closed.
#[rustler::nif]
fn tv_vendor_id(resource: ResourceArc<DeviceResource>) -> Option<u32> {
    resource.device().and_then(|d| d.tv_vendor_id())
}

/// `{connected, physical_address | nil, logical_address | nil}`, with the
/// physical address as a 16-bit integer (`0x1000` is 1.0.0.0).
#[rustler::nif]
fn state(resource: ResourceArc<DeviceResource>) -> (bool, Option<u16>, Option<u8>) {
    let s = match resource.device() {
        Some(d) => d.state(),
        None => State::DISCONNECTED,
    };
    (
        s.is_connected(),
        (s.phys != PhysAddr::INVALID).then_some(s.phys.0),
        (s.logical != LogicalAddr::UNREGISTERED).then(|| s.logical.get()),
    )
}

/// Reads the physical address of the CEC device node at `path` without
/// opening a device: cec-playback's `read_phys_addr`, which opens the node
/// read-only, issues `CEC_ADAP_G_PHYS_ADDR` and closes it. Nothing is
/// claimed or sent. Returns `{:ok, phys}`, with the address as a 16-bit
/// integer (as in [`state`]) or `nil` when no TV is connected (f.f.f.f),
/// or `{:error, map}`.
#[rustler::nif(schedule = "DirtyIo")]
fn read_phys_addr(env: Env, path: String) -> Term {
    match cec_playback::read_phys_addr(&path) {
        Ok(pa) => (atoms::ok(), (pa != PhysAddr::INVALID).then_some(pa.0)).encode(env),
        Err(e) => (atoms::error(), encode_error(env, &e)).encode(env),
    }
}

/// Every named key, in code order, from cec-playback's `Key::ALL`, as
/// `{name, code}`. `scripts/gen_keys.exs` generates `CecPlayback.Key` from
/// it, and a test checks the module still matches. Test builds only.
#[cfg(feature = "test-helpers")]
#[rustler::nif]
fn key_names() -> Vec<(String, u8)> {
    cec_playback::Key::ALL
        .iter()
        .filter_map(|k| Some((k.name()?.to_owned(), k.code())))
        .collect()
}

/// cec-playback's vendor ID constants, as `{name, id}`, which a test
/// checks `CecPlayback.Vendor` against. Test builds only.
#[cfg(feature = "test-helpers")]
#[rustler::nif]
fn vendor_ids() -> Vec<(&'static str, u32)> {
    vec![
        ("samsung", cec_playback::VENDOR_SAMSUNG),
        ("toshiba", cec_playback::VENDOR_TOSHIBA),
        ("philips", cec_playback::VENDOR_PHILIPS),
        ("lg", cec_playback::VENDOR_LG),
        ("panasonic", cec_playback::VENDOR_PANASONIC),
    ]
}

/// Whether this NIF was built with the test helpers.
#[rustler::nif]
fn test_helpers() -> bool {
    cfg!(feature = "test-helpers")
}

rustler::init!("Elixir.CecPlayback.Native");
