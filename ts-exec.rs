// SPDX-License-Identifier: GPL-3.0-or-later
// SPDX-FileCopyrightText: 2026 the tool-sandbox authors

// ts-exec — session executor for tool-sandbox: one shared PID namespace per session.
//
// Modes:
//   ts-exec serve --socket PATH              run as pid1 inside the master bwrap
//   ts-exec run --socket PATH \              host side (spawned by tool-sandbox)
//           [--leaf CGROUP_DIR] -- ARGV...
//   ts-exec gate -- ARGV...                  internal: block on fd 3, then exec
//
// Frame: "TSX1" | type u32 LE | payload len u32 LE | payload   (+ SCM_RIGHTS fds)
//   RUN   payload v2 = "TSX2"\0 cwd\0 nenv\0 env...\0 nargs\0 argv...\0
//                      ; SCM: stdin stdout stderr
//         Element counts are explicit because the old payload (still accepted:
//         decode_v1) delimited argv with "\0\0" and therefore TRUNCATED argv at
//         the first empty element. A single `--setenv KEY ""` (what a bare
//         `--env=KEY=` turns into) silently cut argv there, and bwrap then died
//         with "--setenv takes two arguments" before exec'ing anything.
//   PIDFD payload = gatepid u32 LE               ; SCM: pidfd
//   GO    payload empty
//   EXIT  payload = code u32 LE | sig u32 LE
//   PING  payload empty -> PING payload "TSX2"   ; capability probe. An old
//         master does not know the type and drops the connection, which is
//         exactly the "legacy master" answer `run` needs to pick the codec.
//   ERR   payload = message                      ; call rejected
//
// Zero dependencies: libc FFI declared by hand, build = plain rustc.
#![allow(non_camel_case_types)]

use std::collections::HashSet;
use std::ffi::{c_int, c_long, c_void};
use std::fs;
use std::io::{self, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::process::CommandExt;
use std::process::{exit, Command, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

// ------------------------------------------------------------------ consts

const MAGIC: &[u8; 4] = b"TSX1";
/// RUN payload v2 marker / PING reply. Empty argv elements are only
/// representable in v2, hence the capability probe.
const RUN_V2: &[u8] = b"TSX2";
const T_RUN: u32 = 1;
const T_GO: u32 = 2;
const T_EXIT: u32 = 3;
const T_PIDFD: u32 = 4;
const T_PING: u32 = 6;
const T_ERR: u32 = 7;

const AF_UNIX: c_int = 1;
const SOCK_STREAM: c_int = 1;
const SOL_SOCKET: c_int = 1;
const SCM_RIGHTS: c_int = 1;
const SO_RCVTIMEO: c_int = 20;
const MSG_CMSG_CLOEXEC: c_int = 0x4000_0000;
const O_CLOEXEC: c_int = 0o2000000;
const WNOHANG: c_int = 1;
const WNOWAIT: c_int = 0x0100_0000;

const SYS_PIDFD_OPEN: c_long = 434;
const T_SIG: u32 = 5;

const POLLIN: i16 = 1;
const SHUT_RD: c_int = 0;
const SIG_BLOCK: c_int = 0;
const SIG_UNBLOCK: c_int = 1;

const EINTR: i32 = 4;
const EAGAIN: i32 = 11;

// --------------------------------------------------------------------- ffi

#[repr(C)]
struct Iovec {
    base: *mut c_void,
    len: usize,
}

#[repr(C)]
struct Msghdr {
    name: *mut c_void,
    namelen: u32,
    _pad1: u32,
    iov: *mut Iovec,
    iovlen: usize,
    ctl: *mut c_void,
    ctllen: usize,
    flags: i32,
    _pad2: i32,
}

#[repr(C)]
struct Cmsghdr {
    len: usize,
    level: c_int,
    kind: c_int,
}

#[repr(C)]
struct SockaddrUn {
    family: u16,
    path: [u8; 108],
}

#[repr(C)]
struct Timeval {
    sec: i64,
    usec: i64,
}

extern "C" {
    fn socket(domain: c_int, ty: c_int, proto: c_int) -> c_int;
    fn bind(fd: c_int, addr: *const SockaddrUn, len: u32) -> c_int;
    fn listen(fd: c_int, backlog: c_int) -> c_int;
    fn accept(fd: c_int, addr: *mut c_void, len: *mut u32) -> c_int;
    fn connect(fd: c_int, addr: *const SockaddrUn, len: u32) -> c_int;
    fn sendmsg(fd: c_int, msg: *const Msghdr, flags: c_int) -> isize;
    fn recvmsg(fd: c_int, msg: *mut Msghdr, flags: c_int) -> isize;
    fn setsockopt(
        fd: c_int,
        level: c_int,
        optname: c_int,
        optval: *const c_void,
        optlen: u32,
    ) -> c_int;
    fn close(fd: c_int) -> c_int;
    fn kill(pid: c_int, sig: c_int) -> c_int;
    fn setpgid(pid: c_int, pgid: c_int) -> c_int;
    fn dup2(old: c_int, new: c_int) -> c_int;
    fn wait4(pid: c_int, status: *mut c_int, opts: c_int, ru: *mut c_void) -> c_int;
    fn pipe2(fds: *mut c_int, flags: c_int) -> c_int;
    fn signal(sig: c_int, handler: usize) -> usize;
    fn syscall(num: c_long, a0: c_long, a1: c_long, a2: c_long) -> c_long;
    fn read(fd: c_int, buf: *mut c_void, n: usize) -> isize;
    fn write(fd: c_int, buf: *const c_void, n: usize) -> isize;
    fn shutdown(fd: c_int, how: c_int) -> c_int;
    fn setsid() -> c_int;
    fn waitpid(pid: c_int, status: *mut c_int, opts: c_int) -> c_int;
    fn unshare(op: c_int) -> c_int;
    fn mount(
        src: *const std::ffi::c_char,
        dst: *const std::ffi::c_char,
        fs: *const std::ffi::c_char,
        flags: u64,
        data: *const std::ffi::c_void,
    ) -> c_int;
    fn fork() -> c_int;
    fn prctl(opt: c_int, a1: c_ulong, a2: c_ulong, a3: c_ulong, a4: c_ulong) -> c_int;
    fn _exit(code: c_int) -> !;
    fn getuid() -> u32;
    fn getgid() -> u32;
    fn open(path: *const std::ffi::c_char, flags: c_int, ...) -> c_int;
    fn poll(fds: *mut Pollfd, nfds: u64, timeout: c_int) -> c_int;
    fn accept4(fd: c_int, addr: *mut c_void, len: *mut u32, flags: c_int) -> c_int;
    fn sigemptyset(set: *mut sigset_t) -> c_int;
    fn sigaddset(set: *mut sigset_t, sig: c_int) -> c_int;
    fn sigprocmask(how: c_int, set: *const sigset_t, old: *mut sigset_t) -> c_int;
}

#[repr(C)]
struct Pollfd {
    fd: c_int,
    events: i16,
    revents: i16,
}

// glibc sigset_t = __sigset_t = kernel_sigset_t padded to 1024 bits
#[repr(C)]
struct sigset_t {
    mask: [c_ulong; 16],
}

use std::ffi::c_ulong;

fn last_err() -> io::Error {
    io::Error::last_os_error()
}

fn sockaddr_un(path: &str) -> (SockaddrUn, u32) {
    let mut sa = SockaddrUn {
        family: AF_UNIX as u16,
        path: [0; 108],
    };
    let pb = path.as_bytes();
    assert!(pb.len() < 108, "socket path too long");
    sa.path[..pb.len()].copy_from_slice(pb);
    let len = 2 + pb.len() as u32 + 1;
    (sa, len)
}

// ---------------------------------------------------------------- transport

enum Recv {
    Frame { typ: u32, body: Vec<u8>, fds: Vec<i32> },
    Eof,
    Again,
}

fn send_frame(fd: RawFd, typ: u32, payload: &[u8], fds: &[RawFd]) -> io::Result<()> {
    let mut buf = Vec::with_capacity(12 + payload.len());
    buf.extend_from_slice(MAGIC);
    buf.extend_from_slice(&typ.to_le_bytes());
    buf.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    buf.extend_from_slice(payload);

    let mut ctl: Vec<u8> = Vec::new();
    if !fds.is_empty() {
        let dlen = 4 * fds.len();
        let clen = (16 + dlen + 7) & !7; // CMSG_SPACE
        ctl.resize(clen, 0);
        let hdr = Cmsghdr {
            level: SOL_SOCKET,
            kind: SCM_RIGHTS,
            len: 16 + dlen, // CMSG_LEN
        };
        unsafe {
            std::ptr::write(ctl.as_mut_ptr() as *mut Cmsghdr, hdr);
            let data = ctl.as_mut_ptr().add(16) as *mut i32;
            for (i, f) in fds.iter().enumerate() {
                std::ptr::write(data.add(i), *f);
            }
        }
    }

    let mut off = 0usize;
    while off < buf.len() {
        let base = unsafe { buf.as_mut_ptr().add(off) } as *mut c_void;
        let iov = Iovec {
            base,
            len: buf.len() - off,
        };
        let mut msg = Msghdr {
            name: std::ptr::null_mut(),
            namelen: 0,
            _pad1: 0,
            iov: &iov as *const Iovec as *mut Iovec,
            iovlen: 1,
            ctl: if ctl.is_empty() || off > 0 {
                std::ptr::null_mut()
            } else {
                ctl.as_mut_ptr() as *mut c_void
            },
            ctllen: if ctl.is_empty() || off > 0 {
                0
            } else {
                ctl.len()
            },
            flags: 0,
            _pad2: 0,
        };
        let n = unsafe { sendmsg(fd, &mut msg, 0) };
        if n < 0 {
            let e = last_err();
            if e.raw_os_error() == Some(EINTR) {
                continue;
            }
            return Err(e);
        }
        off += n as usize;
    }
    Ok(())
}

fn recv_frame(fd: RawFd) -> io::Result<Recv> {
    let mut head = [0u8; 12];
    let mut fds: Vec<i32> = Vec::new();
    // SCM_RIGHTS rides on the FIRST bytes of the sender's sendmsg — must parse ctl here too
    match recv_exact(fd, &mut head, &mut fds, true)? {
        false => return Ok(Recv::Eof),
        true => {}
    }
    if &head[..4] != MAGIC {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "bad magic"));
    }
    let typ = u32::from_le_bytes(head[4..8].try_into().unwrap());
    let n = u32::from_le_bytes(head[8..12].try_into().unwrap()) as usize;
    let mut body = vec![0u8; n];
    if n > 0 && !recv_exact(fd, &mut body, &mut fds, true)? {
        return Ok(Recv::Eof);
    }
    Ok(Recv::Frame { typ, body, fds })
}

// returns false on EOF
fn recv_exact(fd: RawFd, dst: &mut [u8], fds: &mut Vec<i32>, want_fds: bool) -> io::Result<bool> {
    let mut off = 0usize;
    while off < dst.len() {
        let base = unsafe { dst.as_mut_ptr().add(off) } as *mut c_void;
        let mut iov = Iovec {
            base,
            len: dst.len() - off,
        };
        let mut ctlbuf = vec![0u8; 4096];
        let mut msg = Msghdr {
            name: std::ptr::null_mut(),
            namelen: 0,
            _pad1: 0,
            iov: &mut iov as *mut Iovec,
            iovlen: 1,
            ctl: ctlbuf.as_mut_ptr() as *mut c_void,
            ctllen: ctlbuf.len(),
            flags: 0,
            _pad2: 0,
        };
        let n = unsafe { recvmsg(fd, &mut msg, MSG_CMSG_CLOEXEC) };
        if n < 0 {
            let e = last_err();
            match e.raw_os_error() {
                Some(EINTR) => continue,
                Some(EAGAIN) => return Err(e),
                _ => return Err(e),
            }
        }
        if n == 0 {
            return Ok(false);
        }
        if want_fds && msg.ctllen > 0 {
            parse_scm_fds(&ctlbuf, msg.ctllen, fds);
        }
        off += n as usize;
    }
    Ok(true)
}

fn parse_scm_fds(buf: &[u8], ctllen: usize, out: &mut Vec<i32>) {
    let align = |x: usize| (x + 7) & !7;
    let mut off = 0usize;
    while off + std::mem::size_of::<Cmsghdr>() <= ctllen && off < buf.len() {
        let hdr = unsafe { &*(buf.as_ptr().add(off) as *const Cmsghdr) };
        if hdr.len < std::mem::size_of::<Cmsghdr>() {
            break;
        }
        if hdr.level == SOL_SOCKET && hdr.kind == SCM_RIGHTS {
            let nfds = (hdr.len - std::mem::size_of::<Cmsghdr>()) / 4;
            let base = off + align(std::mem::size_of::<Cmsghdr>());
            for i in 0..nfds {
                let p = base + 4 * i;
                if p + 4 <= ctllen && p + 4 <= buf.len() {
                    out.push(i32::from_le_bytes(buf[p..p + 4].try_into().unwrap()));
                }
            }
        }
        off += align(hdr.len);
    }
}

// ------------------------------------------------------------- body codec

fn put_item(b: &mut Vec<u8>, s: &[u8]) {
    b.extend_from_slice(s);
    b.push(0);
}

/// RUN payload v2: every element is counted, so empty strings round-trip.
fn encode_body(cwd: &str, env: &[String], argv: &[String]) -> Vec<u8> {
    let mut b = Vec::new();
    put_item(&mut b, RUN_V2);
    put_item(&mut b, cwd.as_bytes());
    put_item(&mut b, env.len().to_string().as_bytes());
    for e in env {
        put_item(&mut b, e.as_bytes());
    }
    put_item(&mut b, argv.len().to_string().as_bytes());
    for a in argv {
        put_item(&mut b, a.as_bytes());
    }
    b
}

/// Pre-v2 payload, kept so a new master keeps serving an old `run` client.
fn encode_body_v1(cwd: &str, env: &[String], argv: &[String]) -> Vec<u8> {
    let mut b = Vec::new();
    b.extend_from_slice(cwd.as_bytes());
    b.push(0);
    for e in env {
        b.extend_from_slice(e.as_bytes());
        b.push(0);
    }
    b.push(0);
    for a in argv {
        b.extend_from_slice(a.as_bytes());
        b.push(0);
    }
    b.push(0);
    b
}

fn to_strings(parts: &[&[u8]]) -> Vec<String> {
    parts
        .iter()
        .map(|p| String::from_utf8_lossy(p).into_owned())
        .collect()
}

fn decode_body(b: &[u8]) -> Option<(String, Vec<String>, Vec<String>)> {
    let parts: Vec<&[u8]> = b.split(|c| *c == 0).collect();
    if parts.first() == Some(&RUN_V2) {
        decode_v2(&parts)
    } else {
        decode_v1(&parts)
    }
}

/// ["TSX2", cwd, nenv, env*nenv, nargs, argv*nargs, ""]
fn decode_v2(parts: &[&[u8]]) -> Option<(String, Vec<String>, Vec<String>)> {
    if parts.len() < 5 || parts[0] != RUN_V2 {
        return None;
    }
    let cwd = String::from_utf8_lossy(parts[1]).into_owned();
    let nenv: usize = std::str::from_utf8(parts[2]).ok()?.parse().ok()?;
    let idx_nargs = 3 + nenv;
    let nargs: usize = std::str::from_utf8(*parts.get(idx_nargs)?).ok()?.parse().ok()?;
    // layout: + nenv env items + nargs item + nargs argv items + the empty tail
    // left by the final separator
    if nargs == 0 || parts.len() != idx_nargs + 2 + nargs {
        return None;
    }
    let env = to_strings(parts.get(3..idx_nargs)?);
    let argv = to_strings(parts.get(idx_nargs + 1..idx_nargs + 1 + nargs)?);
    Some((cwd, env, argv))
}

/// Legacy payload: cwd\0 env...\0\0 argv...\0\0. argv stops at the first empty
/// element — a limitation of the format itself, not something we can fix here.
fn decode_v1(parts: &[&[u8]]) -> Option<(String, Vec<String>, Vec<String>)> {
    if parts.len() < 3 {
        return None;
    }
    let cwd = String::from_utf8_lossy(parts[0]).into_owned();
    // parts now: [cwd, env..., "", argv..., "", ""] handled as before
    let sepcnt = parts[1..].iter().take_while(|p| !p.is_empty()).count();
    let env: Vec<String> = parts[1..]
        .iter()
        .take(sepcnt)
        .map(|p| String::from_utf8_lossy(p).into_owned())
        .collect();
    // after env: one empty, then argv items until next empty
    let mut argv: Vec<String> = Vec::new();
    for p in parts.get(1 + sepcnt + 1..).unwrap_or(&[]) {
        if p.is_empty() {
            break;
        }
        argv.push(String::from_utf8_lossy(p).into_owned());
    }
    if argv.is_empty() {
        return None;
    }
    Some((cwd, env, argv))
}

// ------------------------------------------------------------------ serve

fn default_sock() -> String {
    let d = std::env::var("XDG_RUNTIME_DIR").unwrap_or_else(|_| "/tmp".into());
    format!("{d}/tool-sandbox/session.sock")
}

fn get_flag(args: &[String], name: &str, def: &str) -> String {
    let mut i = 0;
    while i < args.len() {
        if args[i] == name && i + 1 < args.len() {
            return args[i + 1].clone();
        }
        if let Some(v) = args[i].strip_prefix(&format!("{name}=")) {
            return v.to_string();
        }
        i += 1;
    }
    def.to_string()
}

fn pidfd_open(pid: c_int) -> io::Result<OwnedFd> {
    let r = unsafe { syscall(SYS_PIDFD_OPEN, pid as c_long, 0, 0) };
    if r < 0 {
        return Err(last_err());
    }
    Ok(unsafe { OwnedFd::from_raw_fd(r as RawFd) })
}

fn serve(sock: &str) -> io::Result<()> {
    if let Some(i) = sock.rfind('/') {
        fs::create_dir_all(&sock[..i])?;
    }
    let _ = fs::remove_file(sock);
    let lfd = unsafe { socket(AF_UNIX, SOCK_STREAM | O_CLOEXEC, 0) };
    if lfd < 0 {
        return Err(last_err());
    }
    let (sa, slen) = sockaddr_un(sock);
    if unsafe { bind(lfd, &sa, slen) } < 0 {
        return Err(last_err());
    }
    unsafe {
        let c = std::ffi::CString::new(sock).unwrap();
        libc_chmod(c.as_ptr());
    }
    if unsafe { listen(lfd, 128) } < 0 {
        return Err(last_err());
    }

    let known: Arc<Mutex<HashSet<i32>>> = Arc::new(Mutex::new(HashSet::new()));

    // reaper for adopted orphans (dev servers that outlived their call)
    {
        let known = known.clone();
        thread::spawn(move || loop {
            thread::sleep(Duration::from_secs(2));
            loop {
                let mut st: c_int = 0;
                let pid = unsafe { wait4(-1, &mut st, WNOHANG | WNOWAIT, std::ptr::null_mut()) };
                if pid <= 0 {
                    break;
                }
                let owned = known.lock().unwrap().contains(&pid);
                if owned {
                    break; // the owner thread will claim it
                }
                unsafe {
                    wait4(pid, std::ptr::null_mut(), WNOHANG, std::ptr::null_mut());
                }
            }
        });
    }

    eprintln!("ts-exec serve: {sock}");
    loop {
        let cfd = unsafe { accept4(lfd, std::ptr::null_mut(), std::ptr::null_mut(), O_CLOEXEC) };
        if cfd < 0 {
            let e = last_err();
            if e.raw_os_error() == Some(EINTR) {
                continue;
            }
            return Err(e);
        }
        let known = known.clone();
        thread::spawn(move || {
            if let Err(e) = handle_call(cfd, &known) {
                eprintln!("ts-exec serve: call: {e}");
            }
            unsafe { close(cfd) };
        });
    }
}

extern "C" {
    fn chmod(path: *const std::ffi::c_char, mode: u32) -> c_int;
}
fn libc_chmod(p: *const std::ffi::c_char) {
    unsafe {
        chmod(p, 0o700);
    }
}

fn handle_call(cfd: RawFd, known: &Arc<Mutex<HashSet<i32>>>) -> io::Result<()> {
    let (typ, body, mut fds) = match recv_frame(cfd)? {
        Recv::Frame { typ, body, fds } => (typ, body, fds),
        _ => return Ok(()),
    };
    if typ == T_PING {
        // capability probe: our presence answers "this master speaks payload v2"
        return send_frame(cfd, T_PING, RUN_V2, &[]);
    }
    if typ != T_RUN || fds.len() < 3 {
        return Ok(());
    }
    let (_cwd, env, argv) = match decode_body(&body) {
        Some(x) => x,
        None => {
            // never run a half-parsed call: say so and let `run` fail loudly
            let _ = send_frame(
                cfd,
                T_ERR,
                b"unparsable RUN payload (master/run version mismatch? restart the session: tool-sandbox --kill-session=NAME)",
                &[],
            );
            return Ok(());
        }
    };
    let (stdin_fd, stdout_fd, stderr_fd) = (fds[0], fds[1], fds[2]);

    // gate pipe: child blocks before exec until we say GO
    let mut pfd2 = [0 as c_int; 2];
    if unsafe { pipe2(pfd2.as_mut_ptr(), O_CLOEXEC) } < 0 {
        return Err(last_err());
    }
    let (gate_r, gate_w) = (pfd2[0], pfd2[1]);

    let self_exe = std::env::current_exe().unwrap_or_else(|_| "/proc/self/exe".into());
    let mut cmd = Command::new(self_exe);
    cmd.arg("gate").arg("--");
    cmd.args(&argv);
    cmd.env_clear();
    cmd.envs(env.iter().map(|s| {
        let mut it = s.splitn(2, '=');
        (it.next().unwrap_or("").to_string(), it.next().unwrap_or("").to_string())
    }));
    unsafe {
        cmd.stdin(Stdio::from_raw_fd(stdin_fd));
        cmd.stdout(Stdio::from_raw_fd(stdout_fd));
        cmd.stderr(Stdio::from_raw_fd(stderr_fd));
        cmd.pre_exec(move || {
            if setpgid(0, 0) < 0 {
                return Err(last_err());
            }
            if dup2(gate_r, 3) < 0 {
                return Err(last_err());
            }
            Ok(())
        });
    }
    let child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            unsafe {
                close(gate_r);
                close(gate_w);
            }
            return Err(e);
        }
    };
    unsafe { close(gate_r) }; // child has its copy via dup2
    let pid = child.id() as c_int;
    known.lock().unwrap().insert(pid);

    // pidfd is for host-side cgroup migration ONLY. Signal delivery goes over
    // this socket instead: `run` lives in the init userns and the kernel refuses
    // signals from it into the sandbox userns (EPERM on pidfd_send_signal).
    let pf = match pidfd_open(pid) {
        Ok(p) => p,
        Err(e) => {
            unsafe { close(gate_w) };
            known.lock().unwrap().remove(&pid);
            return Err(e);
        }
    };
    send_frame(cfd, T_PIDFD, &pid.to_le_bytes(), &[pf.as_raw_fd()])?;
    // keep our own pidfd: EOF-kill must not hit a recycled pid after reap
    let held_pf = pf.as_raw_fd();
    std::mem::forget(pf);

    // wait for GO; if the caller vanished, kill the blocked gate
    let go = match recv_frame(cfd)? {
        Recv::Frame { typ, .. } => typ == T_GO,
        Recv::Again => false,
        Recv::Eof => false,
    };
    if !go {
        unsafe {
            kill(pid, 9);
            kill(-pid, 9);
        }
    }

    // relay thread: run queues signals as T_SIG frames (it cannot signal us
    // directly across userns). EOF = run died: kill the call (pidfd-checked).
    {
        std::thread::spawn(move || loop {
            match recv_frame(cfd) {
                Ok(Recv::Frame { typ, body, .. }) => {
                    if typ == T_SIG && body.len() >= 4 {
                        let sig = i32::from_le_bytes(body[0..4].try_into().unwrap());
                        // group kill: the call's launcher is a session
                        // leader (gate setsid), so the whole call tree gets
                        // it — while properly detached daemons (own setsid)
                        // escape, exactly like terminal semantics
                        unsafe {
                            kill(-pid, sig);
                            kill(pid, sig);
                        }
                    }
                }
                Ok(Recv::Eof) => {
                    // pidfd becomes readable when the process is gone
                    let mut p = Pollfd { fd: held_pf, events: 1, revents: 0 };
                    let rev = unsafe { poll(&mut p, 1, 0) };
                    if rev == 0 {
                        // SIGUSR2 = internal "client gone": gate wipes the
                        // call's whole session group (we cannot do it here:
                        // the command tree hangs off gate's child, and a
                        // hard kill of gate would orphan it via pdeathsig
                        // only one level deep)
                        unsafe {
                            kill(pid, 12);
                        }
                    }
                    unsafe { close(held_pf) };
                    break;
                }
                _ => {
                    unsafe { close(held_pf) };
                    break;
                }
            }
        });
    }
    {
        let mut gw = unsafe { std::fs::File::from_raw_fd(gate_w) };
        let _ = gw.write_all(b"g");
    } // closes gate_w; gate spawns the call and unblocks our held signals

    let mut st: c_int = 0;
    loop {
        let r = unsafe { wait4(pid, &mut st, 0, std::ptr::null_mut()) };
        if r < 0 && last_err().raw_os_error() == Some(EINTR) {
            continue;
        }
        if r < 0 {
            eprintln!("ts-exec serve: wait4({pid}) failed: {} (st={st})", last_err());
        }
        break;
    }
    known.lock().unwrap().remove(&pid);

    let (code, sig) = if st & 0x7f == 0 {
        (st >> 8, 0)
    } else {
        (128 + (st & 0x7f), st & 0x7f)
    };
    let mut payload = Vec::new();
    payload.extend_from_slice(&(code as u32).to_le_bytes());
    payload.extend_from_slice(&(sig as u32).to_le_bytes());
    let _ = send_frame(cfd, T_EXIT, &payload, &[]);
    unsafe { shutdown(cfd, SHUT_RD) }; // unblock the relay thread
    Ok(())
}

// -------------------------------------------------------------------- run

static PENDING_SIG: AtomicI32 = AtomicI32::new(0);

extern "C" fn on_signal(s: c_int) {
    PENDING_SIG.store(s, Ordering::Relaxed);
}

fn host_pid_from_pidfd(pfd: RawFd) -> Result<u32, String> {
    let data = fs::read_to_string(format!("/proc/self/fdinfo/{pfd}"))
        .map_err(|e| format!("fdinfo: {e}"))?;
    for line in data.lines() {
        if let Some(rest) = line.strip_prefix("Pid:") {
            return rest
                .trim()
                .parse::<u32>()
                .map_err(|e| format!("pid: {e}"));
        }
    }
    Err("no Pid line in pidfd fdinfo".into())
}

/// Does the session master speak payload v2 (i.e. can it carry empty argv
/// elements)? A master predating the probe does not know T_PING and drops the
/// connection — that EOF is the "legacy master" answer.
fn probe_v2(sock_path: &str) -> bool {
    let fd = unsafe { socket(AF_UNIX, SOCK_STREAM, 0) };
    if fd < 0 {
        return false;
    }
    let tv = Timeval { sec: 2, usec: 0 };
    unsafe {
        setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &tv as *const Timeval as *const c_void,
            std::mem::size_of::<Timeval>() as u32,
        )
    };
    let (sa, slen) = sockaddr_un(sock_path);
    if unsafe { connect(fd, &sa, slen) } != 0 || send_frame(fd, T_PING, &[], &[]).is_err() {
        unsafe { close(fd) };
        return false;
    }
    let ok = match recv_frame(fd) {
        Ok(Recv::Frame { typ, body, .. }) => typ == T_PING && body == RUN_V2,
        _ => false,
    };
    unsafe { close(fd) };
    ok
}

fn run_full(sock_path: &str, leaf: &str, argv: &[String]) -> io::Result<i32> {
    let dbg = std::env::var("TSX_DEBUG").is_ok();
    let d = |m: &str| if dbg { eprintln!("[tsx run] {m}"); };
    let v2 = probe_v2(sock_path);
    d(&format!("master payload v2={v2}"));
    // parent (tool-sandbox wrapper) died suddenly -> die too, so serve sees
    // the socket EOF and gate wipes the call instead of orphaning it
    unsafe { prctl(PR_SET_PDEATHSIG, 9, 0, 0, 0) };
    let cfd = unsafe { socket(AF_UNIX, SOCK_STREAM, 0) };
    if cfd < 0 {
        return Err(last_err());
    }
    let (sa, slen) = sockaddr_un(sock_path);
    if unsafe { connect(cfd, &sa, slen) } < 0 {
        return Err(last_err());
    }
    d("connected");

    let cwd = std::env::current_dir()
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|_| "/".into());
    let env: Vec<String> = std::env::vars()
        .map(|(k, v)| format!("{k}={v}"))
        .collect();
    let body = if v2 {
        encode_body(&cwd, &env, argv)
    } else {
        if argv.iter().any(|a| a.is_empty()) {
            return Err(io::Error::other(
                "session master is too old to carry empty arguments (it would \
                 truncate argv and bwrap would die on the scraps); restart it: \
                 tool-sandbox --kill-session=NAME",
            ));
        }
        encode_body_v1(&cwd, &env, argv)
    };
    send_frame(cfd, T_RUN, &body, &[0, 1, 2])?;
    d("RUN sent");

    let (typ, rbody, fds) = match recv_frame(cfd)? {
        Recv::Frame { typ, body, fds } => (typ, body, fds),
        Recv::Eof => return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "master gone")),
        Recv::Again => return Err(io::Error::other("master slow")),
    };
    d(&format!("rsp typ={typ} fds={:?}", fds));
    if typ == T_ERR {
        return Err(io::Error::other(format!(
            "master: {}",
            String::from_utf8_lossy(&rbody)
        )));
    }
    if typ != T_PIDFD || fds.is_empty() {
        return Err(io::Error::other("expected pidfd frame"));
    }
    let pfd = fds[0];

    if !leaf.is_empty() {
        match host_pid_from_pidfd(pfd) {
            Ok(hp) => {
                if let Err(e) = fs::write(format!("{leaf}/cgroup.procs"), hp.to_string()) {
                    eprintln!("ts-exec run: cgroup migrate to {leaf}: {e}");
                }
            }
            Err(e) => eprintln!("ts-exec run: host pid: {e}"),
        }
    }
    send_frame(cfd, T_GO, &[], &[])?;
    unsafe { close(pfd) }; // migration done; signals go as frames, not pidfd

    for s in [2, 15, 1, 3] {
        unsafe { signal(s, on_signal as usize) };
    }
    d("signals armed");
    let tv = Timeval {
        sec: 0,
        usec: 200_000,
    };
    unsafe {
        setsockopt(
            cfd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &tv as *const Timeval as *const c_void,
            std::mem::size_of::<Timeval>() as u32,
        )
    };

    loop {
        match recv_frame(cfd) {
            Err(e) if e.raw_os_error() == Some(EAGAIN) => {
                let s = PENDING_SIG.swap(0, Ordering::Relaxed);
                if s != 0 {
                    d(&format!("forwarding sig {s}"));
                    let _ = send_frame(cfd, T_SIG, &(s as u32).to_le_bytes(), &[]);
                }
            }
            Err(e) => return Err(e),
            Ok(Recv::Again) => {}
            Ok(Recv::Eof) => return Err(io::Error::other("lost master")),
            Ok(Recv::Frame { typ, body, .. }) => {
                if typ != T_EXIT || body.len() < 8 {
                    continue;
                }
                let code = u32::from_le_bytes(body[0..4].try_into().unwrap()) as i32;
                return Ok(code);
            }
        }
    }
}

// --------------------------------------------------------------- master
//
// master: long-lived session supervisor, NO mount/user namespace of its own
// (nested bwrap from gate then binds host paths exactly as today).
//   master (subreaper, host ns)
//     └─ C1 (host ns): unshare(CLONE_NEWPID); fork -> C2 is pid1 of the fresh
//        pid ns and runs the serve loop. pdeathsig chain: master dies -> C1
//        dies -> C2 (pid ns init) dies -> kernel wipes the whole session ns.
// On crash of C2 the master respawns it in a brand-new pid ns.

const CLONE_NEWPID: c_int = 0x2000_0000;
const CLONE_NEWUSER: c_int = 0x1000_0000;
const CLONE_NEWNS: c_int = 0x0002_0000;
const MS_NOSUID: u64 = 0x2;
const MS_NODEV: u64 = 0x4;
const MS_NOEXEC: u64 = 0x8;
const MS_REC: u64 = 0x4000;
// NB: on recent kernels the legacy MS_MGC_VAL bit (0x800, baked into the
// old glibc MS_PRIVATE=0x40800) makes the propagation op EINVAL. Modern
// uapi/util-linux use the bare bit: 1<<18.
const MS_PRIVATE: u64 = 1 << 18;
const PR_SET_PDEATHSIG: c_int = 1;
const PR_SET_CHILD_SUBREAPER: c_int = 36;

static mut G_C1: c_int = 0;
static mut G_STOP: bool = false;

extern "C" fn master_sig(_s: c_int) {
    unsafe {
        G_STOP = true;
        if G_C1 > 0 {
            kill(G_C1, 9);
        }
    }
}

fn pidfile_of(sock: &str) -> String {
    format!("{sock}.pid")
}

fn master(sock: &str) -> ! {
    unsafe {
        prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
        signal(15, master_sig as usize); // SIGTERM
        signal(2, master_sig as usize);  // SIGINT
        signal(1, 1);                    // SIG_IGN: SIGHUP (daemon)
        let _ = setsid();
        let pf = pidfile_of(sock);
        let pid = std::process::id().to_string();
        if fs::write(&pf, pid.as_bytes()).is_err() {
            eprintln!("master: cannot write pidfile {pf}");
            exit(1);
        }
    }
    eprintln!("ts-exec master: pid={} sock={sock}", std::process::id());
    loop {
        let stop = unsafe { G_STOP };
        if stop {
            break;
        }
        // capture ids BEFORE the new userns: once unshared and unmapped,
        // getuid() reads 65534 and the self-map would be rejected
        let my_uid = unsafe { getuid() };
        let my_gid = unsafe { getgid() };
        let c1 = unsafe { fork() };
        if c1 == 0 {
            // C1: create the session pid ns (owned by a fresh self-mapped
            // user ns — unprivileged CLONE_NEWPID alone is EPERM), run serve
            // as the ns init, and wait.
            unsafe { setsid() };
            if unsafe { unshare(CLONE_NEWUSER) } < 0 {
                eprintln!("master: unshare(CLONE_NEWUSER): {}", last_err());
                unsafe { _exit(120) };
            }
            // single self-mapping: ns-root <-> our host uid/gid
            // (NB: must be plain open(O_WRONLY) — std fs::write uses
            // O_CREAT|O_TRUNC which procfs rejects with EINVAL)
            let uid = my_uid;
            let gid = my_gid;
            fn proc_write(path: &str, data: &[u8]) -> io::Result<()> {
                use std::ffi::CString;
                let p = CString::new(path).unwrap();
                let fd = unsafe { open(p.as_ptr(), 1 /*O_WRONLY*/) };
                if fd < 0 {
                    return Err(last_err());
                }
                let n = unsafe { write(fd, data.as_ptr() as *const c_void, data.len()) };
                unsafe { close(fd) };
                if n < 0 {
                    return Err(last_err());
                }
                Ok(())
            }
            proc_write("/proc/self/setgroups", b"deny").ok();
            if let Err(e) = proc_write("/proc/self/uid_map", format!("0 {uid} 1").as_bytes()) {
                eprintln!("master: uid_map: {e}");
            }
            if let Err(e) = proc_write("/proc/self/gid_map", format!("0 {gid} 1").as_bytes()) {
                eprintln!("master: gid_map: {e}");
            }
            // pid ns AFTER mapping: an unprivileged uid_map write is refused
            // once the userns has pid_ns_for_children != the writer's active pidns
            if unsafe { unshare(CLONE_NEWPID) } < 0 {
                eprintln!("master: unshare(CLONE_NEWPID): {}", last_err());
                unsafe { _exit(121) };
            }
            // Own mount ns with procfs bound to the new pid ns. Without it,
            // session pids would resolve through the HOST /proc (pids
            // disagree with the filesystem view and break every pid->ns
            // consumer, e.g. nested bwrap's namespace_ids_read).
            if unsafe { unshare(CLONE_NEWNS) } < 0 {
                eprintln!("master: unshare(CLONE_NEWNS): {}", last_err());
                unsafe { _exit(122) };
            }
            // Detach mount propagation FIRST: NixOS mounts /proc shared, and
            // without this the fresh procfs would propagate back onto the
            // host and hide the real /proc.
            // (NB: no MS_SILENT here — for propagation changes the kernel
            // rejects any bit outside MS_{PRIVATE,SHARED,SLAVE,UNBINDABLE,REC})
            let src_none = std::ffi::CString::new("none").unwrap();
            let mp_root = std::ffi::CString::new("/").unwrap();
            if unsafe {
                mount(
                    src_none.as_ptr(),
                    mp_root.as_ptr(),
                    std::ptr::null(),
                    MS_REC | MS_PRIVATE,
                    std::ptr::null(),
                )
            } < 0
            {
                eprintln!("master: mount(/ , private): {}", last_err());
                unsafe { _exit(123) };
            }
            unsafe { prctl(PR_SET_PDEATHSIG, 9, 0, 0, 0) };
            let c2 = unsafe { fork() };
            if c2 == 0 {
                unsafe { prctl(PR_SET_PDEATHSIG, 9, 0, 0, 0) };
                // procfs must be mounted INSIDE the new pid ns: the kernel
                // binds a fresh proc superblock to the mounter's active pid
                // ns, and C1 still lives in the host one. This /proc is what
                // keeps pid numbers and the filesystem view consistent for
                // everything in the session (incl. nested bwrap).
                let fs_proc = std::ffi::CString::new("proc").unwrap();
                let mp_proc = std::ffi::CString::new("/proc").unwrap();
                if unsafe {
                    mount(
                        fs_proc.as_ptr(),
                        mp_proc.as_ptr(),
                        fs_proc.as_ptr(),
                        MS_NOSUID | MS_NODEV | MS_NOEXEC,
                        std::ptr::null(),
                    )
                } < 0
                {
                    eprintln!("master: serve: mount(/proc): {}", last_err());
                    unsafe { _exit(124) };
                }
                let _ = serve(sock);
                unsafe { _exit(1) };
            }
            if c2 < 0 {
                eprintln!("master: fork: {}", last_err());
                unsafe { _exit(122) };
            }
            let mut st: c_int = 0;
            unsafe { waitpid(c2, &mut st, 0) };
            unsafe { _exit(0) };
        }
        if c1 < 0 {
            eprintln!("master: fork: {}", last_err());
            exit(1);
        }
        unsafe { G_C1 = c1 };
        let mut st: c_int = 0;
        loop {
            let r = unsafe { waitpid(c1, &mut st, 0) };
            if r == c1 || (r < 0 && last_err().raw_os_error() != Some(EINTR)) {
                break;
            }
        }
        unsafe { G_C1 = 0 };
        if unsafe { G_STOP } {
            unsafe {
                kill(c1, 9);
                let _ = fs::remove_file(pidfile_of(sock));
                let _ = fs::remove_file(sock);
            }
            eprintln!("master: stopped");
            unsafe { _exit(0) };
        }
        eprintln!("master: session init died; respawning in a fresh pid ns");
        thread::sleep(Duration::from_millis(100));
    }
    unsafe {
        let _ = fs::remove_file(pidfile_of(sock));
        let _ = fs::remove_file(sock);
    }
    exit(0);
}

fn stop(sock: &str) -> ! {
    let pf = pidfile_of(sock);
    let txt = match fs::read_to_string(&pf) {
        Ok(t) => t,
        Err(_) => {
            let _ = fs::remove_file(sock); // no master: drop stale socket
            exit(0);
        }
    };
    let pid: c_int = txt.trim().parse().unwrap_or(0);
    if pid <= 0 {
        eprintln!("stop: pidfile {pf} has no usable pid");
        exit(1);
    }
    // Idempotent by contract: callers run `--kill-session` under `set -e`, and
    // "already gone" is exactly what they asked for.  A master that ignored
    // SIGTERM is worth a warning, not a failure.
    unsafe { kill(pid, 15) };
    for _ in 0..50 {
        thread::sleep(Duration::from_millis(100));
        if unsafe { kill(pid, 0) } < 0 {
            let _ = fs::remove_file(&pf);
            let _ = fs::remove_file(sock);
            exit(0);
        }
    }
    eprintln!("stop: master {pid} ignored SIGTERM, escalating to SIGKILL");
    unsafe { kill(pid, 9) };
    for _ in 0..20 {
        thread::sleep(Duration::from_millis(50));
        if unsafe { kill(pid, 0) } < 0 {
            break;
        }
    }
    let _ = fs::remove_file(&pf);
    let _ = fs::remove_file(sock);
    exit(0);
}

fn ping(sock: &str) -> ! {
    let cfd = unsafe { socket(AF_UNIX, SOCK_STREAM, 0) };
    if cfd < 0 {
        exit(1);
    }
    let (sa, slen) = sockaddr_un(sock);
    let ok = unsafe { connect(cfd, &sa, slen) } == 0;
    unsafe { close(cfd) };
    exit(if ok { 0 } else { 1 });
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let Some(mode) = args.first() else {
        eprintln!("usage: ts-exec serve|run|gate ...");
        exit(2);
    };
    match mode.as_str() {
        "serve" => {
            let sock = get_flag(&args, "--socket", &default_sock());
            if let Err(e) = serve(&sock) {
                eprintln!("serve: {e}");
                exit(1);
            }
        }
        "master" => {
            let sock = get_flag(&args, "--socket", &default_sock());
            master(&sock);
        }
        "stop" => {
            let sock = get_flag(&args, "--socket", &default_sock());
            stop(&sock);
        }
        "ping" => {
            let sock = get_flag(&args, "--socket", &default_sock());
            ping(&sock);
        }
        "run" => {
            let sock_path = get_flag(&args, "--socket", &default_sock());
            let leaf = get_flag(&args, "--leaf", "");
            let i = args.iter().position(|a| a == "--");
            if i.is_none() || i.unwrap() + 1 >= args.len() {
                eprintln!("run: missing -- argv");
                exit(2);
            }
            let argv: Vec<String> = args[i.unwrap() + 1..].to_vec();
            match run_full(&sock_path, &leaf, &argv) {
                Ok(code) => exit(code),
                Err(e) => {
                    eprintln!("run: {e}");
                    exit(125);
                }
            }
        }
        "gate" => {
            let i = args.iter().position(|a| a == "--");
            if i.is_none() || i.unwrap() + 1 >= args.len() {
                exit(2);
            }
            gate(&args[i.unwrap() + 1..]);
        }
        other => {
            eprintln!("unknown mode {other}");
            exit(2);
        }
    }
}

// --------------------------------------------------------------- supervisor

static mut G_SELFPIPE: [c_int; 2] = [0; 2];

extern "C" fn gate_relay_sig(s: c_int) {
    unsafe {
        let b = s as u8;
        write(G_SELFPIPE[1], &b as *const u8 as *const c_void, 1);
    }
}

// gate: block until serve says GO (fd 3), fork the call in its own session,
// relay forwarded signals to its process group, exit with its status.
fn gate(argv: &[String]) -> ! {
    use std::os::unix::process::CommandExt;
    let mut sp = [0 as c_int; 2];
    if unsafe { pipe2(sp.as_mut_ptr(), O_CLOEXEC) } < 0 {
        exit(125);
    }
    unsafe { G_SELFPIPE = sp };
    for s in [1, 2, 3, 12, 15] {
        unsafe { signal(s, gate_relay_sig as usize) };
    }
    // hold signals until the child exists
    unsafe {
        let mut set: sigset_t = std::mem::zeroed();
        sigemptyset(&mut set);
        for s in [1, 2, 3, 12, 15] {
            sigaddset(&mut set, s);
        }
        sigprocmask(SIG_BLOCK, &set, std::ptr::null_mut());
    }

    let mut b = [0u8; 1];
    let r = unsafe {
        let r = read(3, b.as_mut_ptr() as *mut c_void, 1); // GO / EOF
        close(3);
        r
    };
    if r <= 0 {
        exit(137); // serve died before GO
    }

    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..]);
    unsafe {
        cmd.pre_exec(|| {
            if setsid() < 0 {
                return Err(last_err());
            }
            syscall(157, 1, 0, 0); // PR_SET_PDEATHSIG(SIGKILL): gate dies -> call dies
            // we hold INT/TERM/HUP/QUIT blocked until the child exists;
            // the child must NOT inherit that mask (fork+exec preserve it!)
            let mut set: sigset_t = std::mem::zeroed();
            sigemptyset(&mut set);
            for s in [1, 2, 3, 12, 15] {
                sigaddset(&mut set, s);
            }
            sigprocmask(SIG_UNBLOCK, &set, std::ptr::null_mut());
            Ok(())
        });
    }
    let child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("ts-exec gate: spawn {}: {e}", argv[0]);
            exit(127);
        }
    };
    let cp = child.id() as c_int;
    std::mem::forget(child); // raw wait below

    unsafe {
        let mut set: sigset_t = std::mem::zeroed();
        sigemptyset(&mut set);
        for s in [1, 2, 3, 12, 15] {
            sigaddset(&mut set, s);
        }
        sigprocmask(SIG_UNBLOCK, &set, std::ptr::null_mut());
    }

    let mut st: c_int = 0;
    let mut wcode: c_int = 0;
    let mut reaped = false;
    let mut pend = [0u8; 16];
    while !reaped {
        let mut pfd = Pollfd {
            fd: sp[0],
            events: POLLIN,
            revents: 0,
        };
        let pr = unsafe { poll(&mut pfd, 1, 50) };
        if pr > 0 {
            let n = unsafe { read(sp[0], pend.as_mut_ptr() as *mut c_void, pend.len()) };
            for i in 0..n.max(0) as usize {
                let sig = pend[i] as c_int;
                if sig == 12 {
                    // internal teardown (serve saw run's EOF): kill the
                    // whole call session, then reap and leave
                    unsafe {
                        kill(-cp, 9);
                        kill(cp, 9);
                    }
                } else {
                    unsafe {
                        kill(-cp, sig); // whole call's session: bwrap + everything inside
                    }
                }
            }
        }
        let r = unsafe { waitpid(cp, &mut st, WNOHANG) };
        if r == cp {
            reaped = true;
            wcode = if st & 0x7f == 0 {
                (st >> 8) & 0xff
            } else {
                128 + (st & 0x7f)
            };
        } else if r < 0 && last_err().raw_os_error() != Some(EINTR) {
            wcode = 127; // child gone somehow (PDEATHSIG race?)
            break;
        }
    }
    exit(wcode)
}

// ------------------------------------------------------------- unit tests
//
// cargo-less: rustc --test --edition 2021 ts-exec.rs -o /tmp/tsx-test && /tmp/tsx-test
#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    fn rt(cwd: &str, env: &[&str], argv: &[&str]) -> Option<(String, Vec<String>, Vec<String>)> {
        decode_body(&encode_body(cwd, &s(env), &s(argv)))
    }

    #[test]
    fn roundtrip_plain() {
        let (cwd, env, argv) = rt("/w", &["PATH=/bin"], &["/bin/sh", "-c", "true"]).unwrap();
        assert_eq!(cwd, "/w");
        assert_eq!(env, s(&["PATH=/bin"]));
        assert_eq!(argv, s(&["/bin/sh", "-c", "true"]));
    }

    /// The regression this codec exists for: a bare `--env=K=` turns into
    /// `--setenv K ""`, the old "\0\0"-delimited payload cut argv at that empty
    /// element, and bwrap died on the scraps with
    /// "--setenv takes two arguments" — every tool call of the session, with no
    /// way for the caller to see that arguments had been thrown away.
    #[test]
    fn roundtrip_empty_argv_element() {
        let argv = [
            "bwrap",
            "--setenv",
            "OPENCODE_TERMINAL",
            "",
            "--setenv",
            "PATH",
            "/bin",
        ];
        let (_, _, got) = rt("/w", &["TERM=xterm"], &argv).unwrap();
        assert_eq!(got, s(&argv));
    }

    #[test]
    fn roundtrip_empty_everything() {
        let (cwd, env, argv) = rt("", &[""], &["", ""]).unwrap();
        assert_eq!(cwd, "");
        assert_eq!(env, vec!["".to_string()]);
        assert_eq!(argv, vec!["".to_string(), "".to_string()]);
    }

    /// An old `run` client against a new master must keep working exactly as
    /// before (the master is upgraded first, the client may not be).
    #[test]
    fn legacy_payload_still_decodes() {
        let body = encode_body_v1("/w", &s(&["PATH=/bin"]), &s(&["/bin/sh", "-c", "true"]));
        let (cwd, env, argv) = decode_body(&body).unwrap();
        assert_eq!(cwd, "/w");
        assert_eq!(env, s(&["PATH=/bin"]));
        assert_eq!(argv, s(&["/bin/sh", "-c", "true"]));
    }

    /// A half-parsed payload must never reach exec.
    #[test]
    fn garbage_payload_is_rejected_not_run() {
        assert!(decode_body(b"").is_none());
        assert!(decode_body(b"TSX2\0/w\0not-a-number\0\0").is_none());
        // promises 3 argv items, carries 1
        assert!(decode_body(b"TSX2\0/w\00\03\0true\0").is_none());
    }
}
