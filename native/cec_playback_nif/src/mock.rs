//! A scripted transport for the Elixir unit tests (feature `test-helpers`
//! only; never in the release NIFs).
//!
//! A test creates a bus with `mock_new/0`, starts a device on its path
//! (`mock:<id>`), feeds it frames and state changes, and reads back what
//! the device transmitted. It behaves like the Linux adapter where that
//! matters: it has an OSD name of its own (the one given at open,
//! defaulting to `Linux`), and `state()` reflects a state change as soon as
//! it is queued, as the kernel's does. A second open of the same bus fails
//! with EBUSY, like the real exclusive adapter, until the first device has
//! closed. `set_vendor_id` (for `match_tv_vendor`) records each call and
//! succeeds, fails or is unsupported as `mock_vendor_mode/2` says; the
//! addresses don't change, so a test scripts the re-claim itself with
//! `mock_set_state/3`.

use std::collections::HashMap;
use std::io;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

use cec_playback::{Error as CecError, LogicalAddr, Message, PhysAddr, Received, State, Transport};
use rustler::{Binary, Env, NewBinary, NifResult, Resource, ResourceArc, Term};

use crate::lock;

enum Input {
    Received(Received),
    Fail,
}

pub struct MockTransport {
    tx: Mutex<Sender<Input>>,
    rx: Mutex<Receiver<Input>>,
    state: Mutex<State>,
    sent: Mutex<Vec<Vec<u8>>>,
    /// The OSD name of the open device, if one is open.
    osd_name: Mutex<Option<String>>,
    /// The OSD name of the last device opened (kept after it closes).
    last_osd_name: Mutex<Option<String>>,
    /// The vendor IDs passed to `set_vendor_id`, in order.
    vendor_calls: Mutex<Vec<u32>>,
    /// What `set_vendor_id` returns.
    vendor_mode: Mutex<VendorMode>,
}

#[derive(Clone, Copy)]
enum VendorMode {
    Ok,
    Error,
    Unsupported,
}

/// A device's handle on a bus: closes it (allowing another open) when the
/// device drops its transport.
pub struct Attached {
    bus: Arc<MockTransport>,
    name: String,
}

impl Drop for Attached {
    fn drop(&mut self) {
        *lock(&self.bus.osd_name) = None;
    }
}

static BUSES: LazyLock<Mutex<HashMap<u32, Arc<MockTransport>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static NEXT_ID: AtomicU32 = AtomicU32::new(1);

fn os_error(errno: i32) -> CecError {
    CecError::Io {
        context: "open",
        source: io::Error::from_raw_os_error(errno),
    }
}

/// Opens the bus `id` for a device, as `Adapter::open` would.
pub fn attach(id: &str, osd_name: &str) -> Result<Attached, CecError> {
    let id: u32 = id.parse().map_err(|_| os_error(libc::ENOENT))?;
    let bus = lock(&BUSES)
        .get(&id)
        .cloned()
        .ok_or_else(|| os_error(libc::ENOENT))?;
    let name: String = osd_name
        .chars()
        .scan(0, |n, c| {
            *n += c.len_utf8();
            (*n <= 14).then_some(c)
        })
        .collect();
    let name = if name.is_empty() {
        "Linux".to_owned()
    } else {
        name
    };
    {
        let mut open = lock(&bus.osd_name);
        if open.is_some() {
            return Err(os_error(libc::EBUSY));
        }
        *open = Some(name.clone());
    }
    *lock(&bus.last_osd_name) = Some(name.clone());
    Ok(Attached { bus, name })
}

impl Transport for Attached {
    fn receive(&self, timeout: Duration) -> Result<Option<Received>, CecError> {
        match lock(&self.bus.rx).recv_timeout(timeout) {
            Ok(Input::Received(r)) => Ok(Some(r)),
            Ok(Input::Fail) => Err(CecError::Device),
            Err(RecvTimeoutError::Timeout | RecvTimeoutError::Disconnected) => Ok(None),
        }
    }

    fn transmit(&self, msg: &Message) -> Result<(), CecError> {
        lock(&self.bus.sent).push(msg.encode()?);
        Ok(())
    }

    fn state(&self) -> State {
        *lock(&self.bus.state)
    }

    fn osd_name(&self) -> Option<&str> {
        Some(&self.name)
    }

    fn set_vendor_id(&self, vendor_id: u32) -> Result<(), CecError> {
        let mode = *lock(&self.bus.vendor_mode);
        if matches!(mode, VendorMode::Unsupported) {
            return Err(CecError::Unsupported);
        }
        lock(&self.bus.vendor_calls).push(vendor_id);
        match mode {
            VendorMode::Error => Err(os_error(libc::EBUSY)),
            _ => Ok(()),
        }
    }
}

/// A fake CEC bus for the unit tests. Buses stay registered for the life
/// of the VM (a test may drop its handle and keep using the path).
pub struct MockBus {
    bus: Arc<MockTransport>,
}

#[rustler::resource_impl]
impl Resource for MockBus {}

impl MockBus {
    fn push(&self, input: Input) {
        let _ = lock(&self.bus.tx).send(input);
    }
}

fn binary<'a>(env: Env<'a>, bytes: &[u8]) -> Binary<'a> {
    NewBinary::from_slice(env, bytes).into()
}

fn bad(reason: String) -> rustler::Error {
    rustler::Error::Term(Box::new(reason))
}

/// A new bus: `{bus, path}`.
#[rustler::nif]
fn mock_new() -> (ResourceArc<MockBus>, String) {
    let (tx, rx) = mpsc::channel();
    let bus = Arc::new(MockTransport {
        tx: Mutex::new(tx),
        rx: Mutex::new(rx),
        state: Mutex::new(State::DISCONNECTED),
        sent: Mutex::new(Vec::new()),
        osd_name: Mutex::new(None),
        last_osd_name: Mutex::new(None),
        vendor_calls: Mutex::new(Vec::new()),
        vendor_mode: Mutex::new(VendorMode::Ok),
    });
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    lock(&BUSES).insert(id, bus.clone());
    (ResourceArc::new(MockBus { bus }), format!("mock:{id}"))
}

/// The OSD name the last device opened the bus with, or nil.
#[rustler::nif]
fn mock_osd_name(bus: ResourceArc<MockBus>) -> Option<String> {
    lock(&bus.bus.last_osd_name).clone()
}

/// Delivers a frame (header byte, opcode, operands) to the device.
#[rustler::nif]
fn mock_deliver(bus: ResourceArc<MockBus>, frame: Binary) -> NifResult<rustler::Atom> {
    let msg = Message::decode(frame.as_slice()).map_err(|e| bad(e.to_string()))?;
    bus.push(Input::Received(Received::Message(msg)));
    Ok(rustler::types::atom::ok())
}

/// Changes the adapter's addresses (`0xffff` / 15: none) and tells the
/// device.
#[rustler::nif]
fn mock_set_state(bus: ResourceArc<MockBus>, phys: u16, logical: u8) -> NifResult<rustler::Atom> {
    let logical = LogicalAddr::new(logical).ok_or_else(|| bad("logical out of range".into()))?;
    let s = State {
        phys: PhysAddr(phys),
        logical,
    };
    *lock(&bus.bus.state) = s;
    bus.push(Input::Received(Received::State(s)));
    Ok(rustler::types::atom::ok())
}

/// Makes the device's next receive fail, as when the adapter goes away.
#[rustler::nif]
fn mock_fail(bus: ResourceArc<MockBus>) -> rustler::Atom {
    bus.push(Input::Fail);
    rustler::types::atom::ok()
}

/// The frames the device has transmitted so far, as binaries.
#[rustler::nif]
fn mock_transmitted<'a>(env: Env<'a>, bus: ResourceArc<MockBus>) -> Vec<Term<'a>> {
    use rustler::Encoder;
    lock(&bus.bus.sent)
        .iter()
        .map(|f| binary(env, f).encode(env))
        .collect()
}

/// Forgets the transmitted frames.
#[rustler::nif]
fn mock_clear_transmitted(bus: ResourceArc<MockBus>) -> rustler::Atom {
    lock(&bus.bus.sent).clear();
    rustler::types::atom::ok()
}

/// The vendor IDs the device has passed to `set_vendor_id`, in order.
#[rustler::nif]
fn mock_vendor_calls(bus: ResourceArc<MockBus>) -> Vec<u32> {
    lock(&bus.bus.vendor_calls).clone()
}

/// What `set_vendor_id` does from now on: `:ok` (the default) succeeds,
/// `:error` fails with EBUSY, `:unsupported` returns `Error::Unsupported`
/// as a transport without it would (and isn't recorded).
#[rustler::nif]
fn mock_vendor_mode(bus: ResourceArc<MockBus>, mode: rustler::Atom) -> NifResult<rustler::Atom> {
    let mode = if mode == rustler::types::atom::ok() {
        VendorMode::Ok
    } else if mode == rustler::types::atom::error() {
        VendorMode::Error
    } else if mode == crate::atoms::unsupported() {
        VendorMode::Unsupported
    } else {
        return Err(rustler::Error::BadArg);
    };
    *lock(&bus.bus.vendor_mode) = mode;
    Ok(rustler::types::atom::ok())
}
