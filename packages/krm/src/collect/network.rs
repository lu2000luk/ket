//! `network`: bytes, packets, errors and drops per interface (filter `interfaces`, ≤ 64 after filters).

use std::sync::Arc;

use super::host::Host;
use super::{CollectError, Collector, Due, Sample, cap};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

pub struct NetworkCollector {
    host: Arc<dyn Host>,
    interfaces: Filter,
    max: usize,
}

impl NetworkCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        Self { host, interfaces: rc.filter("interfaces"), max: rc.max_items }
    }
}

impl Collector for NetworkCollector {
    fn name(&self) -> &'static str {
        "network"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let mut nets: Vec<_> =
            self.host.net_io()?.into_iter().filter(|n| self.interfaces.allows(&n.interface)).collect();
        nets.sort_by(|a, b| a.interface.cmp(&b.interface));
        let how = "filter with interfaces, or raise collectors.network.max_items";
        let cut = cap(&mut nets, self.max, "interfaces", how);
        for n in nets {
            let mut pair = |metric: &'static str, rx: Option<u64>, tx: Option<u64>| {
                if !due.has(metric) {
                    return;
                }
                for (dir, v) in [("receive", rx), ("transmit", tx)] {
                    if let Some(v) = v {
                        out.push(
                            Sample::new(metric, v as f64)
                                .label("interface", n.interface.clone())
                                .label("direction", dir),
                        );
                    }
                }
            };
            pair("system.network.io", Some(n.rx_bytes), Some(n.tx_bytes));
            pair("system.network.packets", Some(n.rx_packets), Some(n.tx_packets));
            pair("system.network.errors", Some(n.rx_errors), Some(n.tx_errors));
            pair("system.network.dropped", n.rx_dropped, n.tx_dropped);
        }
        cut.map_or(Ok(()), Err)
    }
}
