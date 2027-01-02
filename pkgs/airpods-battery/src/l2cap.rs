use std::io;
use std::mem::{offset_of, size_of};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::time::Duration;

use tokio::io::unix::AsyncFd;

use crate::log::log_warn;

const AF_BLUETOOTH: libc::c_int = libc::AF_BLUETOOTH;
const BTPROTO_L2CAP: libc::c_int = 0;
const BDADDR_BREDR: u8 = 0;

#[repr(C)]
struct SockAddrL2 {
    l2_family: libc::sa_family_t,
    l2_psm: u16,
    l2_bdaddr: [u8; 6],
    l2_cid: u16,
    l2_bdaddr_type: u8,
    // Keep tail padding explicitly zeroed before passing across bind/connect.
    _pad: u8,
}

const _: () = {
    assert!(size_of::<SockAddrL2>() == 14);
    assert!(offset_of!(SockAddrL2, l2_family) == 0);
    assert!(offset_of!(SockAddrL2, l2_psm) == 2);
    assert!(offset_of!(SockAddrL2, l2_bdaddr) == 4);
    assert!(offset_of!(SockAddrL2, l2_cid) == 10);
    assert!(offset_of!(SockAddrL2, l2_bdaddr_type) == 12);
};

pub fn parse_bdaddr(mac: &str) -> Option<[u8; 6]> {
    let mut parts = mac.split(':');
    let mut out = [0u8; 6];
    for slot in out.iter_mut().rev() {
        let hex = parts.next()?;
        if hex.len() != 2 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        *slot = u8::from_str_radix(hex, 16).ok()?;
    }
    if parts.next().is_some() {
        return None;
    }
    Some(out)
}

pub fn is_non_retryable_connect_error(err: &io::Error) -> bool {
    matches!(
        err.raw_os_error(),
        Some(
            libc::EHOSTDOWN
                | libc::EHOSTUNREACH
                | libc::ENETUNREACH
                | libc::EACCES
                | libc::EPERM
                | libc::EAFNOSUPPORT
        )
    )
}

pub struct L2capSeqPacket {
    fd: AsyncFd<OwnedFd>,
}

impl L2capSeqPacket {
    pub async fn connect(
        local_bdaddr: [u8; 6],
        remote_bdaddr: [u8; 6],
        psm: u16,
        timeout: Duration,
    ) -> io::Result<Self> {
        // Leave default BT_SECURITY_LOW so we reuse the existing encrypted
        // paired BR/EDR ACL link without initiating kernel SSP/pairing.
        let raw_fd = unsafe {
            libc::socket(
                AF_BLUETOOTH,
                libc::SOCK_SEQPACKET | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
                BTPROTO_L2CAP,
            )
        };
        if raw_fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let owned_fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };

        let local = SockAddrL2 {
            l2_family: AF_BLUETOOTH as libc::sa_family_t,
            l2_psm: 0,
            l2_bdaddr: local_bdaddr,
            l2_cid: 0,
            l2_bdaddr_type: BDADDR_BREDR,
            _pad: 0,
        };
        let bind_rc = unsafe {
            libc::bind(
                owned_fd.as_raw_fd(),
                (&raw const local).cast::<libc::sockaddr>(),
                size_of::<SockAddrL2>() as libc::socklen_t,
            )
        };
        if bind_rc < 0 {
            return Err(io::Error::last_os_error());
        }

        let remote = SockAddrL2 {
            l2_family: AF_BLUETOOTH as libc::sa_family_t,
            l2_psm: psm.to_le(),
            l2_bdaddr: remote_bdaddr,
            l2_cid: 0,
            l2_bdaddr_type: BDADDR_BREDR,
            _pad: 0,
        };
        let connect_rc = unsafe {
            libc::connect(
                owned_fd.as_raw_fd(),
                (&raw const remote).cast::<libc::sockaddr>(),
                size_of::<SockAddrL2>() as libc::socklen_t,
            )
        };
        // Capture errno immediately before AsyncFd::register can touch it.
        let in_progress = if connect_rc < 0 {
            let err = io::Error::last_os_error();
            match err.raw_os_error() {
                Some(libc::EINPROGRESS | libc::EINTR) => true,
                _ => return Err(err),
            }
        } else {
            false
        };

        // SAFETY: `owned_fd` exclusively owns a valid open socket fd for the
        // entire lifetime of the returned `AsyncFd`.
        let async_fd = unsafe { AsyncFd::register(owned_fd) }?;
        if in_progress {
            let _guard = tokio::time::timeout(timeout, async_fd.writable())
                .await
                .map_err(|_| {
                    io::Error::new(io::ErrorKind::TimedOut, "L2CAP connect timed out")
                })??;

            let mut so_err: libc::c_int = 0;
            let mut len = size_of::<libc::c_int>() as libc::socklen_t;
            let opt_rc = unsafe {
                libc::getsockopt(
                    async_fd.as_raw_fd(),
                    libc::SOL_SOCKET,
                    libc::SO_ERROR,
                    (&raw mut so_err).cast::<libc::c_void>(),
                    &raw mut len,
                )
            };
            if opt_rc < 0 {
                return Err(io::Error::last_os_error());
            }
            if so_err != 0 {
                return Err(io::Error::from_raw_os_error(so_err));
            }
        }

        Ok(Self { fd: async_fd })
    }

    #[cfg(test)]
    pub fn from_owned_fd(fd: OwnedFd) -> io::Result<Self> {
        // SAFETY: `fd` exclusively owns a valid open socket fd for the entire
        // lifetime of the returned `AsyncFd`.
        Ok(Self {
            fd: unsafe { AsyncFd::register(fd) }?,
        })
    }

    pub async fn send(&self, data: &[u8]) -> io::Result<()> {
        loop {
            let mut guard = self.fd.writable().await?;
            match guard.try_io(|inner| {
                loop {
                    let rc = unsafe {
                        libc::send(
                            inner.as_raw_fd(),
                            data.as_ptr().cast::<libc::c_void>(),
                            data.len(),
                            libc::MSG_NOSIGNAL,
                        )
                    };
                    if rc < 0 {
                        let err = io::Error::last_os_error();
                        if err.kind() == io::ErrorKind::Interrupted {
                            continue;
                        }
                        return Err(err);
                    }
                    if rc as usize != data.len() {
                        return Err(io::Error::new(
                            io::ErrorKind::WriteZero,
                            "short L2CAP SEQPACKET write",
                        ));
                    }
                    return Ok(());
                }
            }) {
                Ok(result) => return result,
                Err(_would_block) => continue,
            }
        }
    }

    pub async fn recv(&self, buf: &mut [u8]) -> io::Result<Option<usize>> {
        loop {
            let mut guard = self.fd.readable().await?;
            match guard.try_io(|inner| {
                loop {
                    let rc = unsafe {
                        libc::recv(
                            inner.as_raw_fd(),
                            buf.as_mut_ptr().cast::<libc::c_void>(),
                            buf.len(),
                            libc::MSG_TRUNC,
                        )
                    };
                    if rc < 0 {
                        let err = io::Error::last_os_error();
                        if err.kind() == io::ErrorKind::Interrupted {
                            continue;
                        }
                        return Err(err);
                    }
                    return Ok(rc as usize);
                }
            }) {
                Ok(Ok(0)) => return Ok(None),
                Ok(Ok(n)) if n > buf.len() => {
                    log_warn!(
                        "dropping truncated L2CAP packet ({} bytes > {} byte buffer)",
                        n,
                        buf.len()
                    );
                    continue;
                }
                Ok(Ok(n)) => return Ok(Some(n)),
                Ok(Err(err)) => return Err(err),
                Err(_would_block) => continue,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_valid_bdaddr_in_little_endian_order() {
        assert_eq!(
            parse_bdaddr("CC:22:FE:5A:87:F3"),
            Some([0xF3, 0x87, 0x5A, 0xFE, 0x22, 0xCC])
        );
        assert_eq!(
            parse_bdaddr("aa:bb:cc:dd:ee:ff"),
            Some([0xFF, 0xEE, 0xDD, 0xCC, 0xBB, 0xAA])
        );
    }

    #[test]
    fn rejects_malformed_bdaddr() {
        assert_eq!(parse_bdaddr(""), None);
        assert_eq!(parse_bdaddr("CC:22:FE:5A:87"), None);
        assert_eq!(parse_bdaddr("CC:22:FE:5A:87:F3:00"), None);
        assert_eq!(parse_bdaddr("CC:2:FE:5A:87:F3"), None);
        assert_eq!(parse_bdaddr("GG:22:FE:5A:87:F3"), None);
        assert_eq!(parse_bdaddr("+1:22:FE:5A:87:F3"), None);
        assert_eq!(parse_bdaddr("CC-22-FE-5A-87-F3"), None);
    }

    #[test]
    fn classifies_non_retryable_connect_errors() {
        assert!(is_non_retryable_connect_error(
            &io::Error::from_raw_os_error(libc::EHOSTDOWN)
        ));
        assert!(is_non_retryable_connect_error(
            &io::Error::from_raw_os_error(libc::EHOSTUNREACH)
        ));
        assert!(!is_non_retryable_connect_error(
            &io::Error::from_raw_os_error(libc::ECONNREFUSED)
        ));
        assert!(!is_non_retryable_connect_error(&io::Error::new(
            io::ErrorKind::TimedOut,
            "timeout"
        )));
    }
}
