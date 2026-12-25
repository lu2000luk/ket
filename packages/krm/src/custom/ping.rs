//! ICMP echo (26 §7.3): datagram ICMP sockets on Unix, raw ones where those are closed; `IcmpSendEcho` on Windows,
//! which needs no privilege.

use std::net::IpAddr;
use std::time::Duration;

/// One echo request; `Ok(None)` when no reply came within `wait`.
#[cfg(unix)]
pub struct Pinger {
    pinger: surge_ping::Pinger,
    /// Dropping it closes the socket under the pinger.
    _client: surge_ping::Client,
}

#[cfg(unix)]
impl Pinger {
    pub async fn new(ip: IpAddr) -> Result<Self, String> {
        let kind = if ip.is_ipv4() { surge_ping::ICMP::V4 } else { surge_ping::ICMP::V6 };
        // a datagram socket first, a raw one when the kernel refuses it
        let config = surge_ping::Config::builder().kind(kind).build();
        let client = surge_ping::Client::new(&config).map_err(|e| match e.kind() {
            std::io::ErrorKind::PermissionDenied => "KRM may not send ICMP: run `sysctl -w net.ipv4.ping_group_range=\
                \"0 2147483647\"` (and add it to /etc/sysctl.d), or reinstall with `krm service install --cap CAP_NET_RAW`"
                .to_string(),
            _ => format!("ICMP socket: {e}"),
        })?;
        let id = surge_ping::PingIdentifier(crate::proto::random_u64() as u16);
        Ok(Self { pinger: client.pinger(ip, id).await, _client: client })
    }

    pub async fn echo(&mut self, seq: u16, wait: Duration) -> Result<Option<Duration>, String> {
        self.pinger.timeout(wait);
        match self.pinger.ping(surge_ping::PingSequence(seq), &[0x4b; 32]).await {
            Ok((_, rtt)) => Ok(Some(rtt)),
            Err(surge_ping::SurgeError::Timeout { .. }) => Ok(None),
            Err(e) => Err(e.to_string()),
        }
    }
}

#[cfg(windows)]
pub struct Pinger(std::net::Ipv4Addr);

#[cfg(windows)]
impl Pinger {
    pub async fn new(ip: IpAddr) -> Result<Self, String> {
        match ip {
            IpAddr::V4(ip) => Ok(Self(ip)),
            // shortcut: IPv4 only on Windows; Icmp6SendEcho2 when someone monitors an IPv6-only host from Windows
            IpAddr::V6(ip) => Err(format!("{ip}: ping over IPv6 does not work on Windows; use a tcp check")),
        }
    }

    pub async fn echo(&mut self, _seq: u16, wait: Duration) -> Result<Option<Duration>, String> {
        let ip = self.0;
        tokio::task::spawn_blocking(move || send_echo(ip, wait)).await.map_err(|e| e.to_string())?
    }
}

#[cfg(windows)]
fn send_echo(ip: std::net::Ipv4Addr, wait: Duration) -> Result<Option<Duration>, String> {
    use windows::Win32::NetworkManagement::IpHelper::{ICMP_ECHO_REPLY, IcmpCloseHandle, IcmpCreateFile, IcmpSendEcho};
    const IP_REQ_TIMED_OUT: u32 = 11010;
    let data = [0x4bu8; 32];
    // u64s so the reply struct at the start is aligned; room for the reply, the echoed data and an ICMP error
    let mut reply = [0u64; 32];
    // SAFETY: the buffers outlive the synchronous call and their sizes are passed with them; the handle is closed once
    unsafe {
        let h = IcmpCreateFile().map_err(|e| format!("IcmpCreateFile: {e}"))?;
        let started = std::time::Instant::now();
        let n = IcmpSendEcho(
            h,
            u32::from_ne_bytes(ip.octets()),
            data.as_ptr().cast(),
            data.len() as u16,
            None,
            reply.as_mut_ptr().cast(),
            size_of_val(&reply) as u32,
            wait.as_millis().clamp(1, u128::from(u32::MAX)) as u32,
        );
        let rtt = started.elapsed();
        let code = windows::Win32::Foundation::GetLastError().0;
        let _ = IcmpCloseHandle(h);
        let status = if n == 0 { code } else { (*reply.as_ptr().cast::<ICMP_ECHO_REPLY>()).Status };
        match status {
            0 => Ok(Some(rtt)),
            IP_REQ_TIMED_OUT => Ok(None),
            11002 | 11003 => Err("the network or host is unreachable".into()),
            s => Err(format!("ICMP status {s}")),
        }
    }
}
