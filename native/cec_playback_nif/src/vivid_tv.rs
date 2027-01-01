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
    CEC_DQEVENT, CEC_LOG_ADDR_INVALID, CEC_LOG_ADDR_TYPE_AUDIOSYSTEM, CEC_LOG_ADDR_TYPE_TV,
    CEC_MAX_MSG_SIZE, CEC_MODE_FOLLOWER, CEC_MODE_INITIATOR, CEC_OP_ALL_DEVTYPE_AUDIOSYSTEM,
    CEC_OP_ALL_DEVTYPE_TV, CEC_OP_CEC_VERSION_1_4, CEC_OP_PRIM_DEVTYPE_AUDIOSYSTEM,
    CEC_OP_PRIM_DEVTYPE_TV, CEC_RECEIVE, CEC_S_MODE, CEC_TRANSMIT, CEC_TX_STATUS_OK,
    CEC_VENDOR_ID_NONE, VIDIOC_S_CTRL,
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

/// Claims logical address 0 as a TV (and, with `audio_system`, 5 as an
/// audio system on the same adapter), starting from scratch so that the
/// test doesn't depend on what an earlier run left configured.
fn claim(fd: RawFd, audio_system: bool) -> NifResult<()> {
    let mut mode = CEC_MODE_INITIATOR | CEC_MODE_FOLLOWER;
    // SAFETY: CEC_S_MODE takes a __u32.
    unsafe { ioctl(fd, CEC_S_MODE, &mut mode) }.map_err(|e| err("set mode", e))?;
    let mut none = CecLogAddrs::default();
    // SAFETY: CEC_ADAP_S_LOG_ADDRS reads and writes a struct cec_log_addrs.
    unsafe { ioctl(fd, CEC_ADAP_S_LOG_ADDRS, &mut none) }.map_err(|e| err("clear addrs", e))?;
    let mut la = CecLogAddrs {
        log_addr: [CEC_LOG_ADDR_INVALID; 4],
        cec_version: CEC_OP_CEC_VERSION_1_4,
        num_log_addrs: 1,
        vendor_id: CEC_VENDOR_ID_NONE,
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
    unsafe { ioctl(fd, CEC_ADAP_S_LOG_ADDRS, &mut la) }.map_err(|e| err("claim", e))?;
    if la.log_addr[0] != 0 {
        return Err(fail(format!(
            "vivid TV: got logical address {}, not 0",
            la.log_addr[0]
        )));
    }
    if audio_system && la.log_addr[1] != 5 {
        return Err(fail(format!(
            "vivid TV: got audio system address {}, not 5",
            la.log_addr[1]
        )));
    }
    Ok(())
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
/// as an audio system too, with `audio_system`).
#[rustler::nif(schedule = "DirtyIo")]
fn vivid_open(path: String, audio_system: bool) -> NifResult<ResourceArc<VividTv>> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .open(&path)
        .map_err(|e| err(&format!("open {path}"), e))?;
    claim(file.as_raw_fd(), audio_system)?;
    Ok(ResourceArc::new(VividTv {
        file: Mutex::new(Some(file)),
    }))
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
