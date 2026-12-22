//! `temperature`: every readable sensor, filtered by `sensors` and capped.

use std::sync::Arc;

use super::host::Host;
use super::{CollectError, Collector, Due, Sample, cap};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

pub struct TemperatureCollector {
    host: Arc<dyn Host>,
    sensors: Filter,
    max: usize,
}

impl TemperatureCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        Self { host, sensors: rc.filter("sensors"), max: rc.max_items }
    }
}

impl Collector for TemperatureCollector {
    fn name(&self) -> &'static str {
        "temperature"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        if !due.has("hw.temperature") {
            return Ok(());
        }
        let mut temps: Vec<_> =
            self.host.temperatures()?.into_iter().filter(|t| self.sensors.allows(&t.sensor)).collect();
        let how = "filter with sensors, or raise collectors.temperature.max_items";
        let cut = cap(&mut temps, self.max, "sensors", how);
        out.extend(temps.into_iter().map(|t| Sample::new("hw.temperature", t.celsius).label("sensor", t.sensor)));
        cut.map_or(Ok(()), Err)
    }
}
