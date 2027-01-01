//! A minimal TV for the vivid integration tests (feature `test-helpers`,
//! Linux only; never in the release NIFs), driven with raw ioctls on the
//! vivid HDMI input's CEC adapter. Ported from cec-rs's
//! `src/vivid_tests.rs` (via cec-node); the kernel structs, constants and
//! ioctl numbers come from cec-playback's `abi` module, which
//! `test-helpers` enables.
//!
//! The fd is blocking: `CEC_ADAP_S_LOG_ADDRS` returns once the address is
//! claimed and `CEC_TRANSMIT` once the frame was acked (or not). Those, and
//! waiting for a message, run on dirty IO schedulers.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::OpenOptionsExt;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use cec_playback::abi::{
    CecEvent, CecLogAddrs, CecMsg, V4l2Control, CEC_ADAP_G_LOG_ADDRS, CEC_ADAP_S_LOG_ADDRS,
    CEC_DQEVENT, CEC_LOG_ADDRS_FL_ALLOW_UNREG_FALLBACK, CEC_LOG_ADDR_INVALID,
    CEC_LOG_ADDR_TYPE_AUDIOSYSTEM, CEC_LOG_ADDR_TYPE_PLAYBACK, CEC_LOG_ADDR_TYPE_TV,
    CEC_MAX_MSG_SIZE, CEC_MODE_FOLLOWER, CEC_MODE_INITIATOR, CEC_OP_ALL_DEVTYPE_AUDIOSYSTEM,
    CEC_OP_ALL_DEVTYPE_PLAYBACK, CEC_OP_ALL_DEVTYPE_TV, CEC_OP_CEC_VERSION_1_4,
    CEC_OP_PRIM_DEVTYPE_AUDIOSYSTEM, CEC_OP_PRIM_DEVTYPE_PLAYBACK, CEC_OP_PRIM_DEVTYPE_TV,
    CEC_RECEIVE, CEC_S_MODE, CEC_TRANSMIT, CEC_TX_STATUS_OK, CEC_VENDOR_ID_NONE, VIDIOC_S_CTRL,
};
use rustler::{Atom, Binary, Env, NewBinary, NifResult, Resource, ResourceArc};

use crate::lock;

/// # Safety
/// `req` must be an ioctl that reads and/or writes exactly one `T`.
unsafe fn ioctl<T>(fd: RawFd, req: u32, arg: *mut T) -> io::Result<()> {
    if libc::ioctl(fd, req as _, arg) < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

fn err(what: &str, e: io::Error) -> rustler::Error {
    rustler::Error::Term(Box::new(format!("vivid TV: {what}: {e}")))
}

fn fail(msg: String) -> rustler::Error {
    rustler::Error::Term(Box::new(msg))
}

/// How long [`vivid_open`] keeps trying for the TV's addresses.
const CLAIM_TIMEOUT: Duration = Duration::from_secs(5);

/// Claims logical address 0 as a TV (and, with `audio_system`, 5 as an
/// audio system on the same adapter), starting from scratch so that the
/// test doesn't depend on what an earlier run left configured. With a
/// `vendor_id` the kernel broadcasts it in `<Device Vendor ID>` and
/// answers `<Give Device Vendor ID>` with it; without one it
/// feature-aborts that query. `Ok(Some(problem))` if the kernel handed out
/// other addresses.
fn claim(fd: RawFd, audio_system: bool, vendor_id: u32) -> io::Result<Option<String>> {
    let mut mode = CEC_MODE_INITIATOR | CEC_MODE_FOLLOWER;
    // SAFETY: CEC_S_MODE takes a __u32.
    unsafe { ioctl(fd, CEC_S_MODE, &mut mode) }?;
    let mut none = CecLogAddrs::default();
    // SAFETY: CEC_ADAP_S_LOG_ADDRS reads and writes a struct cec_log_addrs.
    unsafe { ioctl(fd, CEC_ADAP_S_LOG_ADDRS, &mut none) }?;
    let mut la = CecLogAddrs {
        log_addr: [CEC_LOG_ADDR_INVALID; 4],
        cec_version: CEC_OP_CEC_VERSION_1_4,
        num_log_addrs: 1,
        vendor_id,
        ..CecLogAddrs::default()
    };
    la.osd_name[..2].copy_from_slice(b"TV");
    la.primary_device_type[0] = CEC_OP_PRIM_DEVTYPE_TV;
    la.log_addr_type[0] = CEC_LOG_ADDR_TYPE_TV;
    la.all_device_types[0] = CEC_OP_ALL_DEVTYPE_TV;
    if audio_system {
        la.num_log_addrs = 2;
        la.primary_device_type[1] = CEC_OP_PRIM_DEVTYPE_AUDIOSYSTEM;
        la.log_addr_type[1] = CEC_LOG_ADDR_TYPE_AUDIOSYSTEM;
        la.all_device_types[1] = CEC_OP_ALL_DEVTYPE_AUDIOSYSTEM;
    }
    // SAFETY: as above. Blocking fd: returns when the claim is done.
    unsafe { ioctl(fd, CEC_ADAP_S_LOG_ADDRS, &mut la) }?;
    Ok(if la.log_addr[0] != 0 {
        Some(format!("got logical address {}, not 0", la.log_addr[0]))
    } else if audio_system && la.log_addr[1] != 5 {
        Some(format!(
            "got audio system address {}, not 5",
            la.log_addr[1]
        ))
    } else {
        None
    })
}

/// The TV side of a vivid pair, at logical address 0.
pub struct VividTv {
    file: Mutex<Option<File>>,
}

#[rustler::resource_impl]
impl Resource for VividTv {}

impl VividTv {
    fn fd(&self) -> NifResult<RawFd> {
        lock(&self.file)
            .as_ref()
            .map(File::as_raw_fd)
            .ok_or_else(|| fail("vivid TV: closed".into()))
    }
}

/// Opens the vivid HDMI input's CEC node and claims the TV address (and 5
/// as an audio system too, with `audio_system`), with `vendor_id` or, for
/// nil, none. The configuration outlives the fd: a test that gives the TV
/// a vendor ID opens it again without one when it is done.
///
/// Right after the playback adapter has re-claimed its address (after a
/// `match_tv_vendor` test), the TV's claim of 0 can fall back to 14 for a
/// while, and attempts 50 ms apart keep failing; the kernel also refuses
/// with EBUSY while it is still claiming. So it tries again, 250 ms apart,
/// for up to `CLAIM_TIMEOUT`, starting each attempt from a fresh fd.
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_open(
    path: String,
    audio_system: bool,
    vendor_id: Option<u32>,
) -> NifResult<ResourceArc<VividTv>> {
    let vendor_id = vendor_id.unwrap_or(CEC_VENDOR_ID_NONE);
    let deadline = Instant::now() + CLAIM_TIMEOUT;
    loop {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(&path)
            .map_err(|e| err(&format!("open {path}"), e))?;
        let problem = match claim(file.as_raw_fd(), audio_system, vendor_id) {
            Ok(None) => {
                return Ok(ResourceArc::new(VividTv {
                    file: Mutex::new(Some(file)),
                }))
            }
            Ok(Some(problem)) => problem,
            Err(e) if e.raw_os_error() == Some(libc::EBUSY) => format!("claim: {e}"),
            Err(e) => return Err(err("claim", e)),
        };
        drop(file);
        if Instant::now() > deadline {
            return Err(fail(format!("vivid TV: {problem}")));
        }
        std::thread::sleep(Duration::from_millis(250));
    }
}

/// Sends a frame (header, opcode, operands); returns whether the
/// destination acked it.
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_transmit(tv: ResourceArc<VividTv>, frame: Binary) -> NifResult<bool> {
    let frame = frame.as_slice();
    if frame.is_empty() || frame.len() > CEC_MAX_MSG_SIZE {
        return Err(fail("vivid TV: a frame is 1-16 bytes".into()));
    }
    let mut cm = CecMsg::default();
    cm.msg[..frame.len()].copy_from_slice(frame);
    cm.len = frame.len() as u32;
    // SAFETY: CEC_TRANSMIT reads and writes a struct cec_msg.
    unsafe { ioctl(tv.fd()?, CEC_TRANSMIT, &mut cm) }.map_err(|e| err("transmit", e))?;
    Ok(cm.tx_status & CEC_TX_STATUS_OK != 0)
}

/// The next received frame, or nil after `timeout_ms`.
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_recv<'a>(
    env: Env<'a>,
    tv: ResourceArc<VividTv>,
    timeout_ms: u64,
) -> NifResult<Option<Binary<'a>>> {
    let fd = tv.fd()?;
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLIN | libc::POLLPRI,
            revents: 0,
        };
        let ms = remaining.as_millis().min(i32::MAX as u128) as i32;
        // SAFETY: one valid pollfd.
        let n = unsafe { libc::poll(&mut pfd, 1, ms) };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(err("poll", e));
        }
        if n == 0 {
            return Ok(None);
        }
        if pfd.revents & libc::POLLPRI != 0 {
            let mut ev = CecEvent::default();
            // SAFETY: CEC_DQEVENT reads and writes a struct cec_event.
            let _ = unsafe { ioctl(fd, CEC_DQEVENT, &mut ev) };
        }
        if pfd.revents & libc::POLLIN != 0 {
            let mut cm = CecMsg::default();
            // SAFETY: CEC_RECEIVE reads and writes a struct cec_msg.
            unsafe { ioctl(fd, CEC_RECEIVE, &mut cm) }.map_err(|e| err("receive", e))?;
            let len = (cm.len as usize).min(CEC_MAX_MSG_SIZE);
            if len > 0 {
                return Ok(Some(NewBinary::from_slice(env, &cm.msg[..len]).into()));
            }
        }
    }
}

/// Releases the fd.
#[rustler::nif]
fn vivid_close(tv: ResourceArc<VividTv>) -> Atom {
    lock(&tv.file).take();
    rustler::types::atom::ok()
}

/// Sets a V4L2 control: vivid's `hdmi_000_0_is_connected_to` on the
/// input's capture node does the hotplug.
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_set_control(video: String, id: u32, value: i32) -> NifResult<Atom> {
    let f = OpenOptions::new()
        .read(true)
        .write(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&video)
        .map_err(|e| err(&format!("open {video}"), e))?;
    let mut c = V4l2Control { id, value };
    // SAFETY: VIDIOC_S_CTRL reads and writes a struct v4l2_control.
    unsafe { ioctl(f.as_raw_fd(), VIDIOC_S_CTRL, &mut c) }
        .map_err(|e| err(&format!("VIDIOC_S_CTRL {id:#x}={value}"), e))?;
    Ok(rustler::types::atom::ok())
}

/// Unconfigures a CEC adapter (no logical addresses), e.g. the playback
/// side, which keeps what an earlier test claimed after its fd is closed.
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_clear_log_addrs(path: String) -> NifResult<Atom> {
    let f = OpenOptions::new()
        .read(true)
        .write(true)
        .open(&path)
        .map_err(|e| err(&format!("open {path}"), e))?;
    let mut none = CecLogAddrs::default();
    // SAFETY: CEC_ADAP_S_LOG_ADDRS reads and writes a struct cec_log_addrs.
    unsafe { ioctl(f.as_raw_fd(), CEC_ADAP_S_LOG_ADDRS, &mut none) }
        .map_err(|e| err("clear addrs", e))?;
    Ok(rustler::types::atom::ok())
}

/// A CEC adapter's claimed logical addresses, as a bitmask.
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_log_addr_mask(path: String) -> NifResult<u16> {
    let f = File::open(&path).map_err(|e| err(&format!("open {path}"), e))?;
    let mut la = CecLogAddrs::default();
    // SAFETY: CEC_ADAP_G_LOG_ADDRS writes a struct cec_log_addrs.
    unsafe { ioctl(f.as_raw_fd(), CEC_ADAP_G_LOG_ADDRS, &mut la) }
        .map_err(|e| err("get addrs", e))?;
    Ok(la.log_addr_mask)
}

/// A CEC adapter's configuration: `{vendor_id | nil, [logical_address]}`.
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_log_addrs(path: String) -> NifResult<(Option<u32>, Vec<u8>)> {
    let f = File::open(&path).map_err(|e| err(&format!("open {path}"), e))?;
    let mut la = CecLogAddrs::default();
    // SAFETY: CEC_ADAP_G_LOG_ADDRS writes a struct cec_log_addrs.
    unsafe { ioctl(f.as_raw_fd(), CEC_ADAP_G_LOG_ADDRS, &mut la) }
        .map_err(|e| err("get addrs", e))?;
    let n = usize::from(la.num_log_addrs).min(la.log_addr.len());
    Ok((
        (la.vendor_id != CEC_VENDOR_ID_NONE).then_some(la.vendor_id),
        la.log_addr[..n].to_vec(),
    ))
}

/// Leaves the playback adapter at `path` claimed as logical address 4 with
/// no vendor ID and `osd_name`, the configuration `Adapter::open` asks for,
/// after a test that re-claimed it with a vendor ID. Claiming right after
/// an address was dropped can find vivid still answering polls for it, so
/// the claim falls back to the next playback address (8): claim again
/// until it lands on 4. The kernel refuses with EBUSY while it is still
/// claiming; that is retried too. The fd is blocking, so each
/// `CEC_ADAP_S_LOG_ADDRS` waits for its claim. (Go's `restorePlayback`.)
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_restore_playback(path: String, osd_name: String, timeout_ms: u64) -> NifResult<Atom> {
    let f = OpenOptions::new()
        .read(true)
        .write(true)
        .open(&path)
        .map_err(|e| err(&format!("open {path}"), e))?;
    let fd = f.as_raw_fd();
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    loop {
        let mut cur = CecLogAddrs::default();
        // SAFETY: CEC_ADAP_G_LOG_ADDRS writes a struct cec_log_addrs.
        unsafe { ioctl(fd, CEC_ADAP_G_LOG_ADDRS, &mut cur) }.map_err(|e| err("get addrs", e))?;
        if cur.num_log_addrs == 1 && cur.log_addr[0] == 4 && cur.vendor_id == CEC_VENDOR_ID_NONE {
            return Ok(rustler::types::atom::ok());
        }
        if Instant::now() > deadline {
            return Err(fail(format!(
                "playback: could not restore logical address 4 with no vendor ID (have {}, vendor {:#x})",
                cur.log_addr[0], cur.vendor_id
            )));
        }
        let mut none = CecLogAddrs::default();
        let mut la = CecLogAddrs {
            log_addr: [CEC_LOG_ADDR_INVALID; 4],
            cec_version: CEC_OP_CEC_VERSION_1_4,
            num_log_addrs: 1,
            vendor_id: CEC_VENDOR_ID_NONE,
            flags: CEC_LOG_ADDRS_FL_ALLOW_UNREG_FALLBACK,
            ..CecLogAddrs::default()
        };
        let name = osd_name.as_bytes();
        let n = name.len().min(14);
        la.osd_name[..n].copy_from_slice(&name[..n]);
        la.primary_device_type[0] = CEC_OP_PRIM_DEVTYPE_PLAYBACK;
        la.log_addr_type[0] = CEC_LOG_ADDR_TYPE_PLAYBACK;
        la.all_device_types[0] = CEC_OP_ALL_DEVTYPE_PLAYBACK;
        // SAFETY: CEC_ADAP_S_LOG_ADDRS reads and writes a struct cec_log_addrs.
        let r = unsafe { ioctl(fd, CEC_ADAP_S_LOG_ADDRS, &mut none) }
            // SAFETY: as above.
            .and_then(|()| unsafe { ioctl(fd, CEC_ADAP_S_LOG_ADDRS, &mut la) });
        match r {
            Ok(()) => {}
            Err(e) if e.raw_os_error() == Some(libc::EBUSY) => {}
            Err(e) => return Err(err("set addrs", e)),
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}
