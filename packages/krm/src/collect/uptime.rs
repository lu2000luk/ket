//! `uptime`: seconds since boot and the boot time.

use std::sync::Arc;

use super::host::Host;
use super::{CollectError, Collector, Due, Sample};

pub struct UptimeCollector {
    host: Arc<dyn Host>,
}

impl UptimeCollector {
    pub fn new(host: Arc<dyn Host>) -> Self {
        Self { host }
    }
}

impl Collector for UptimeCollector {
    fn name(&self) -> &'static str {
        "uptime"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let u = self.host.uptime()?;
        if due.has("system.uptime") {
            out.push(Sample::new("system.uptime", u.seconds));
        }
        if let (true, Some(b)) = (due.has("krm.system.boot_time"), u.boot_time) {
            out.push(Sample::new("krm.system.boot_time", b as f64));
        }
        Ok(())
    }
}
