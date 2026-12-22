//! `tcp`: connections by state and by local port, retransmits and listen drops (26 §4.3). Linux `/proc/net`
//! ([`super::procfs`]), Windows the IP helper API, macOS and FreeBSD `netstat`.

use std::sync::Arc;

use super::host::{Host, R, TCP_STATES, TcpTable};
use super::{CollectError, Collector, Due, Sample};
use crate::config::server::ResolvedCollector;

/// `netstat -an -p tcp`: `tcp4 0 0 127.0.0.1.5432 *.* LISTEN`; the port follows the address's last dot.
pub fn parse_netstat(src: &str) -> Vec<(u16, u8)> {
    src.lines()
        .filter(|l| l.starts_with("tcp"))
        .filter_map(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            let port = f.get(3)?.rsplit(['.', ':']).next()?.parse().ok()?;
            let state = match f.get(5)?.to_ascii_uppercase().as_str() {
                "ESTABLISHED" => "established",
                "SYN_SENT" => "syn_sent",
                "SYN_RCVD" | "SYN_RECEIVED" => "syn_received",
                "FIN_WAIT_1" => "fin_wait_1",
                "FIN_WAIT_2" => "fin_wait_2",
                "TIME_WAIT" => "time_wait",
                "CLOSED" => "closed",
                "CLOSE_WAIT" => "close_wait",
                "LAST_ACK" => "last_ack",
                "LISTEN" => "listen",
                "CLOSING" => "closing",
                _ => return None,
            };
            Some((port, TCP_STATES.iter().position(|s| *s == state)? as u8))
        })
        .collect()
}

/// A counter line of `netstat -s -p tcp`: `42 data packets (1234 bytes) retransmitted`.
pub fn netstat_counter(src: &str, has: &[&str]) -> Option<u64> {
    let line = src.lines().find(|l| has.iter().all(|h| l.contains(h)))?;
    line.split_whitespace().next()?.parse().ok()
}

/// The BSD table (macOS, FreeBSD) from the two `netstat` calls.
pub fn netstat(run: impl Fn(&[&str]) -> R<String>) -> R<TcpTable> {
    let conns = parse_netstat(&run(&["netstat", "-an", "-p", "tcp"])?);
    let stats = run(&["netstat", "-s", "-p", "tcp"]).unwrap_or_default();
    Ok(TcpTable {
        conns,
        retransmits: netstat_counter(&stats, &["data packet", "retransmitted"]),
        listen_drops: netstat_counter(&stats, &["listen queue overflow"]),
    })
}

pub struct TcpCollector {
    host: Arc<dyn Host>,
    ports: Vec<u16>,
}

impl TcpCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        let mut ports = rc.options.tcp.ports.clone();
        ports.sort_unstable();
        ports.dedup();
        ports.truncate(rc.max_items);
        Self { host, ports }
    }
}

impl Collector for TcpCollector {
    fn name(&self) -> &'static str {
        "tcp"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let t = self.host.tcp()?;
        // a connection someone else ends is one series less: every state is sent, 0 included
        let mut count = |sample: &dyn Fn(f64) -> Sample, port: Option<u16>| {
            let mut n = vec![0u64; TCP_STATES.len()];
            for (p, state) in &t.conns {
                if port.is_none_or(|want| want == *p) {
                    n[*state as usize] += 1;
                }
            }
            out.extend(TCP_STATES.iter().zip(n).map(|(state, n)| sample(n as f64).label("state", *state)));
        };
        if due.has("system.network.connection.count") {
            count(&|v| Sample::new("system.network.connection.count", v), None);
        }
        if due.has("krm.tcp.port.connections") {
            for port in &self.ports {
                count(&|v| Sample::new("krm.tcp.port.connections", v).label("port", port.to_string()), Some(*port));
            }
        }
        for (metric, v) in [("krm.tcp.retransmits", t.retransmits), ("krm.tcp.listen.drops", t.listen_drops)] {
            if let (true, Some(v)) = (due.has(metric), v) {
                out.push(Sample::new(metric, v as f64));
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bsd_netstat() {
        let t = netstat(|argv| {
            Ok(if argv[1] == "-an" {
                "Active Internet connections (including servers)\n\
                 Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)\n\
                 tcp4       0      0  127.0.0.1.5432         127.0.0.1.50312        ESTABLISHED\n\
                 tcp6       0      0  *.443                  *.*                    LISTEN\n\
                 tcp46      0      0  *.80                   *.*                    LISTEN\n\
                 udp4       0      0  *.68                   *.*\n"
            } else {
                "tcp:\n\t991 packets sent\n\t\t120 data packets (90000 bytes)\n\t\t7 data packets (4096 bytes) \
                 retransmitted\n\t3 listen queue overflows\n"
            }
            .to_string())
        })
        .unwrap();
        let named: Vec<(u16, &str)> = t.conns.iter().map(|(p, s)| (*p, TCP_STATES[*s as usize])).collect();
        assert_eq!(named, vec![(5432, "established"), (443, "listen"), (80, "listen")]);
        assert_eq!((t.retransmits, t.listen_drops), (Some(7), Some(3)));
    }
}
