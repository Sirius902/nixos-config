use std::io;
use std::pin::Pin;
use std::time::Duration;

use tokio::sync::watch;
use tokio::time::{Instant, Sleep};

use crate::aap::{HANDSHAKE, HandshakeState};
use crate::l2cap::L2capSeqPacket;
use crate::log::log_debug;

pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
pub const FEATURES_FALLBACK_TIMEOUT: Duration = Duration::from_secs(1);
const RECV_BUF_LEN: usize = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SessionEnd {
    Cancelled,
    Eof,
}

async fn wait_cancelled(cancel: &mut watch::Receiver<bool>) {
    while !*cancel.borrow() {
        if cancel.changed().await.is_err() {
            break;
        }
    }
}

async fn send_or_cancel(
    sock: &L2capSeqPacket,
    data: &[u8],
    cancel: &mut watch::Receiver<bool>,
) -> io::Result<bool> {
    if *cancel.borrow() {
        return Ok(false);
    }
    tokio::select! {
        biased;
        () = wait_cancelled(cancel) => Ok(false),
        res = sock.send(data) => res.map(|()| true),
    }
}

pub async fn run_aap_session<F>(
    sock: &L2capSeqPacket,
    cancel: &mut watch::Receiver<bool>,
    mut on_battery: F,
) -> io::Result<SessionEnd>
where
    F: FnMut(u8),
{
    if !send_or_cancel(sock, &HANDSHAKE, cancel).await? {
        return Ok(SessionEnd::Cancelled);
    }

    let mut state = HandshakeState::AwaitingHandshakeAck;
    let handshake_deadline: Pin<Box<Sleep>> = Box::pin(tokio::time::sleep(HANDSHAKE_TIMEOUT));
    let mut handshake_deadline = Some(handshake_deadline);
    let mut features_fallback: Option<Pin<Box<Sleep>>> = None;
    let mut last_reported: Option<u8> = None;
    let mut buf = vec![0u8; RECV_BUF_LEN];

    loop {
        tokio::select! {
            biased;
            () = wait_cancelled(cancel) => {
                return Ok(SessionEnd::Cancelled);
            }
            () = async {
                match features_fallback.as_mut() {
                    Some(sleep) => sleep.as_mut().await,
                    None => std::future::pending().await,
                }
            } => {
                features_fallback = None;
                if let Some(pkt) = state.on_features_fallback_timeout() {
                    log_debug!("no FEATURES_ACK within fallback window; requesting notifications");
                    if !send_or_cancel(sock, pkt, cancel).await? {
                        return Ok(SessionEnd::Cancelled);
                    }
                    handshake_deadline = None;
                }
            }
            () = async {
                match handshake_deadline.as_mut() {
                    Some(sleep) => sleep.as_mut().await,
                    None => std::future::pending().await,
                }
            } => {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "AAP handshake timed out",
                ));
            }
            recv_res = sock.recv(&mut buf) => {
                let Some(n) = recv_res? else {
                    return Ok(SessionEnd::Eof);
                };
                let action = state.on_packet(&buf[..n]);
                if let Some(report) = action.battery
                    && let Some(pct) = report.aggregate_percentage()
                    && last_reported != Some(pct)
                {
                    last_reported = Some(pct);
                    on_battery(pct);
                }
                if let Some(pkt) = action.send
                    && !send_or_cancel(sock, pkt, cancel).await?
                {
                    return Ok(SessionEnd::Cancelled);
                }
                if action.start_features_fallback {
                    // Once HANDSHAKE_ACK arrives, features_fallback strictly
                    // bounds AwaitingFeaturesAck to FEATURES_FALLBACK_TIMEOUT.
                    handshake_deadline = None;
                    features_fallback = Some(Box::pin(tokio::time::sleep_until(
                        Instant::now() + FEATURES_FALLBACK_TIMEOUT,
                    )));
                }
                if state == HandshakeState::Subscribed {
                    features_fallback = None;
                    handshake_deadline = None;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::os::fd::{FromRawFd, OwnedFd};

    use super::*;
    use crate::aap::{
        BATTERY_STATUS_PREFIX, FEATURES_ACK_PREFIX, HANDSHAKE_ACK_PREFIX, REQUEST_NOTIFICATIONS,
        SET_SPECIFIC_FEATURES,
    };

    fn seqpacket_pair() -> (L2capSeqPacket, L2capSeqPacket) {
        let mut fds = [-1; 2];
        let rc = unsafe {
            libc::socketpair(
                libc::AF_UNIX,
                libc::SOCK_SEQPACKET | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC,
                0,
                fds.as_mut_ptr(),
            )
        };
        assert_eq!(rc, 0, "socketpair failed: {}", io::Error::last_os_error());
        let a = unsafe { OwnedFd::from_raw_fd(fds[0]) };
        let b = unsafe { OwnedFd::from_raw_fd(fds[1]) };
        (
            L2capSeqPacket::from_owned_fd(a).unwrap(),
            L2capSeqPacket::from_owned_fd(b).unwrap(),
        )
    }

    fn battery_pkt(left: u8, right: u8) -> Vec<u8> {
        let mut pkt = Vec::from(BATTERY_STATUS_PREFIX);
        pkt.push(2);
        pkt.extend_from_slice(&[0x04, 0x01, left, 0x02, 0x01]);
        pkt.extend_from_slice(&[0x02, 0x01, right, 0x02, 0x01]);
        pkt
    }

    #[tokio::test]
    async fn normal_handshake_streams_battery_until_eof() {
        let (client, peer) = seqpacket_pair();
        let (_tx, mut rx) = watch::channel(false);

        let peer_task = tokio::spawn(async move {
            let mut buf = [0u8; 64];
            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &HANDSHAKE);

            peer.send(&HANDSHAKE_ACK_PREFIX).await.unwrap();
            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &SET_SPECIFIC_FEATURES);

            // Early battery update before FEATURES_ACK should still be parsed.
            peer.send(&battery_pkt(95, 92)).await.unwrap();
            peer.send(&FEATURES_ACK_PREFIX).await.unwrap();

            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &REQUEST_NOTIFICATIONS);

            peer.send(&battery_pkt(80, 85)).await.unwrap();
            drop(peer);
        });

        let mut seen = Vec::new();
        let end = run_aap_session(&client, &mut rx, |pct| seen.push(pct))
            .await
            .unwrap();
        peer_task.await.unwrap();

        assert_eq!(end, SessionEnd::Eof);
        assert_eq!(seen, vec![92, 80]);
    }

    #[tokio::test(start_paused = true)]
    async fn fallback_requests_notifications_when_features_ack_is_absent() {
        let (client, peer) = seqpacket_pair();
        let (_tx, mut rx) = watch::channel(false);

        let peer_task = tokio::spawn(async move {
            let mut buf = [0u8; 64];
            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &HANDSHAKE);

            peer.send(&HANDSHAKE_ACK_PREFIX).await.unwrap();
            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &SET_SPECIFIC_FEATURES);

            // Omit FEATURES_ACK; wait for fallback REQUEST_NOTIFICATIONS.
            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &REQUEST_NOTIFICATIONS);

            peer.send(&battery_pkt(77, 79)).await.unwrap();
            drop(peer);
        });

        let mut seen = Vec::new();
        let end = run_aap_session(&client, &mut rx, |pct| seen.push(pct))
            .await
            .unwrap();
        peer_task.await.unwrap();

        assert_eq!(end, SessionEnd::Eof);
        assert_eq!(seen, vec![77]);
    }

    #[tokio::test(start_paused = true)]
    async fn handshake_times_out_when_peer_is_silent() {
        let (client, _peer) = seqpacket_pair();
        let (_tx, mut rx) = watch::channel(false);

        let err = run_aap_session(&client, &mut rx, |_| {}).await.unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::TimedOut);
    }

    #[tokio::test]
    async fn oversized_packet_is_dropped_and_cancellation_exits_cleanly() {
        let (client, peer) = seqpacket_pair();
        let (tx, mut rx) = watch::channel(false);

        let peer_task = tokio::spawn(async move {
            let mut buf = [0u8; 64];
            let _ = peer.recv(&mut buf).await.unwrap();
            peer.send(&HANDSHAKE_ACK_PREFIX).await.unwrap();
            let _ = peer.recv(&mut buf).await.unwrap();
            peer.send(&FEATURES_ACK_PREFIX).await.unwrap();
            let _ = peer.recv(&mut buf).await.unwrap();

            // Exceed RECV_BUF_LEN to verify MSG_TRUNC guard does not panic.
            let oversized = vec![0xaa; RECV_BUF_LEN + 128];
            peer.send(&oversized).await.unwrap();
            peer.send(&battery_pkt(61, 63)).await.unwrap();
            tokio::time::sleep(Duration::from_secs(60)).await;
        });

        let mut seen = Vec::new();
        let end = run_aap_session(&client, &mut rx, |pct| {
            seen.push(pct);
            let _ = tx.send(true);
        })
        .await
        .unwrap();
        peer_task.abort();

        assert_eq!(end, SessionEnd::Cancelled);
        assert_eq!(seen, vec![61]);
    }

    #[tokio::test(start_paused = true)]
    async fn late_handshake_ack_does_not_get_preempted_by_handshake_deadline() {
        let (client, peer) = seqpacket_pair();
        let (_tx, mut rx) = watch::channel(false);

        let peer_task = tokio::spawn(async move {
            let mut buf = [0u8; 64];
            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &HANDSHAKE);

            // Reply just before the 5s handshake timeout so the 1s fallback
            // extends past T=5s.
            tokio::time::sleep(Duration::from_millis(4500)).await;
            peer.send(&HANDSHAKE_ACK_PREFIX).await.unwrap();
            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &SET_SPECIFIC_FEATURES);

            let n = peer.recv(&mut buf).await.unwrap().unwrap();
            assert_eq!(&buf[..n], &REQUEST_NOTIFICATIONS);
            peer.send(&battery_pkt(70, 72)).await.unwrap();
            drop(peer);
        });

        let mut seen = Vec::new();
        let end = run_aap_session(&client, &mut rx, |pct| seen.push(pct))
            .await
            .unwrap();
        peer_task.await.unwrap();

        assert_eq!(end, SessionEnd::Eof);
        assert_eq!(seen, vec![70]);
    }

    #[tokio::test]
    async fn pre_cancelled_session_exits_without_sending_handshake() {
        let (client, peer) = seqpacket_pair();
        let (_tx, mut rx) = watch::channel(true);

        let end = run_aap_session(&client, &mut rx, |_| {}).await.unwrap();
        assert_eq!(end, SessionEnd::Cancelled);

        drop(client);
        let mut buf = [0u8; 64];
        assert_eq!(peer.recv(&mut buf).await.unwrap(), None);
    }

    #[tokio::test(start_paused = true)]
    async fn cancellation_while_idle_in_recv_exits_cleanly() {
        let (client, peer) = seqpacket_pair();
        let (tx, mut rx) = watch::channel(false);

        let peer_task = tokio::spawn(async move {
            let mut buf = [0u8; 64];
            let _ = peer.recv(&mut buf).await.unwrap();
            peer.send(&HANDSHAKE_ACK_PREFIX).await.unwrap();
            let _ = peer.recv(&mut buf).await.unwrap();
            peer.send(&FEATURES_ACK_PREFIX).await.unwrap();
            let _ = peer.recv(&mut buf).await.unwrap();

            tokio::time::sleep(Duration::from_secs(2)).await;
            let _ = tx.send(true);
            tokio::time::sleep(Duration::from_secs(60)).await;
        });

        let end = run_aap_session(&client, &mut rx, |_| {}).await.unwrap();
        peer_task.abort();
        assert_eq!(end, SessionEnd::Cancelled);
    }
}
