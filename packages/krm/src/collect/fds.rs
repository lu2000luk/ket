//! `fds`: open files system wide and the limit (Windows: open handles).

use std::sync::Arc;

use super::host::Host;
use super::{CollectError, Collector, Due, Sample};

pub struct FdsCollector {
    host: Arc<dyn Host>,
}

impl FdsCollector {
    pub fn new(host: Arc<dyn Host>) -> Self {
        Self { host }
    }
}

impl Collector for FdsCollector {
    fn name(&self) -> &'static str {
        "fds"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let f = self.host.fds()?;
        if due.has("krm.fds.open") {
            out.push(Sample::new("krm.fds.open", f.open as f64));
        }
        if let (true, Some(max)) = (due.has("krm.fds.max"), f.max) {
            out.push(Sample::new("krm.fds.max", max as f64));
        }
        Ok(())
    }
}
