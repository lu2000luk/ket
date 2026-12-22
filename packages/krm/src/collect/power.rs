//! `battery`: charge, state, health, cycles and time left (26 §4.3): Linux `/sys/class/power_supply`, macOS
//! `ioreg` (`AppleSmartBattery`), Windows `GetSystemPowerStatus`, FreeBSD `hw.acpi.battery`.

use std::fs;
use std::path::Path;
use std::sync::Arc;

use super::freebsd::SysctlDump;
use super::host::{Battery, Host};
use super::linux::{file_name, num, sorted_dir};
use super::{CollectError, Collector, Due, Sample, States, ioreg};

fn state_name(s: &str) -> &'static str {
    match s.trim().to_ascii_lowercase().as_str() {
        "charging" => "charging",
        "discharging" => "discharging",
        "full" => "full",
        "not charging" => "not_charging",
        _ => "unknown",
    }
}

/// Every system battery under `sys/class/power_supply` (a mouse's or a headset's has `scope` `Device`).
pub fn sysfs(root: &Path) -> Vec<Battery> {
    let mut out = Vec::new();
    for dir in sorted_dir(&root.join("sys/class/power_supply")) {
        let text = |f: &str| fs::read_to_string(dir.join(f)).ok().map(|s| s.trim().to_string());
        let n = |f: &str| text(f).and_then(|s| num::<f64>(&s));
        if text("type").as_deref() != Some("Battery") || text("scope").as_deref() == Some("Device") {
            continue;
        }
        // µWh/µW, or µAh/µA on batteries that report charge
        let unit = |energy: &str, charge: &str| n(energy).or_else(|| n(charge));
        let (now, full) = (unit("energy_now", "charge_now"), unit("energy_full", "charge_full"));
        let design = unit("energy_full_design", "charge_full_design");
        let rate = unit("power_now", "current_now").map(f64::abs).filter(|r| *r > 0.0);
        let state = state_name(&text("status").unwrap_or_default());
        let left = match state {
            "discharging" => now,
            "charging" => full.zip(now).map(|(f, n)| (f - n).max(0.0)),
            _ => None,
        };
        out.push(Battery {
            name: file_name(&dir),
            charge: n("capacity").map(|c| c / 100.0).or_else(|| Some(now? / full.filter(|f| *f > 0.0)?)),
            state: state.into(),
            health: full.zip(design.filter(|d| *d > 0.0)).map(|(f, d)| f / d),
            cycles: text("cycle_count").and_then(|s| num::<u64>(&s)).filter(|c| *c > 0),
            time_left_s: left.zip(rate).map(|(l, r)| l / r * 3600.0),
        });
    }
    out
}

/// `ioreg -r -w 0 -c AppleSmartBattery`.
pub fn parse_ioreg(src: &str) -> Vec<Battery> {
    ioreg::entries(src)
        .into_iter()
        .filter(|e| ioreg::get(e, "BatteryInstalled") != Some("No"))
        .enumerate()
        .map(|(i, e)| {
            let yes = |k: &str| ioreg::get(e, k) == Some("Yes");
            let state = if yes("FullyCharged") {
                "full"
            } else if yes("IsCharging") {
                "charging"
            } else if yes("ExternalConnected") {
                "not_charging"
            } else {
                "discharging"
            };
            let ratio = |a: Option<f64>, b: Option<f64>| a.zip(b.filter(|b| *b > 0.0)).map(|(a, b)| a / b);
            Battery {
                name: i.to_string(),
                charge: ratio(ioreg::num(e, "CurrentCapacity"), ioreg::num(e, "MaxCapacity")),
                state: state.into(),
                // MaxCapacity is a percentage on Apple Silicon; the raw key is mAh everywhere
                health: ratio(
                    ioreg::num(e, "AppleRawMaxCapacity").or_else(|| ioreg::num(e, "MaxCapacity")),
                    ioreg::num(e, "DesignCapacity"),
                ),
                cycles: ioreg::num(e, "CycleCount").map(|c| c as u64),
                // minutes; 65535 while macOS still estimates
                time_left_s: ioreg::num(e, "TimeRemaining").filter(|m| *m > 0.0 && *m < 65_535.0).map(|m| m * 60.0),
            }
        })
        .collect()
}

/// FreeBSD `hw.acpi.battery`: all batteries as one; `state` is 1 discharging, 2 charging, 7 not present.
pub fn acpi(d: &SysctlDump) -> Vec<Battery> {
    let n = |k: &str| d.get(&format!("hw.acpi.battery.{k}")).and_then(num::<i64>);
    let (Some(life), state) = (n("life"), n("state").unwrap_or(0)) else { return Vec::new() };
    if life < 0 || state == 7 {
        return Vec::new();
    }
    let state = match state {
        0 if life == 100 => "full",
        s if s & 1 != 0 => "discharging",
        s if s & 2 != 0 => "charging",
        _ => "not_charging",
    };
    vec![Battery {
        name: "0".into(),
        charge: Some(life as f64 / 100.0),
        state: state.into(),
        // minutes, -1 while charging or unknown
        time_left_s: n("time").filter(|m| *m > 0).map(|m| m as f64 * 60.0),
        ..Battery::default()
    }]
}

pub struct BatteryCollector {
    host: Arc<dyn Host>,
    states: States,
}

impl BatteryCollector {
    pub fn new(host: Arc<dyn Host>) -> Self {
        Self { host, states: States::default() }
    }
}

impl Collector for BatteryCollector {
    fn name(&self) -> &'static str {
        "battery"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let all = self.host.batteries()?;
        if all.is_empty() {
            return Err(CollectError::Unavailable("no battery".into()));
        }
        for b in all {
            let s = |metric: &'static str, v: f64| Sample::new(metric, v).label("battery", b.name.clone());
            for (metric, v) in [
                ("hw.battery.charge", b.charge),
                ("krm.battery.health", b.health),
                ("krm.battery.cycles", b.cycles.map(|c| c as f64)),
            ] {
                if let (true, Some(v)) = (due.has(metric), v) {
                    out.push(s(metric, v));
                }
            }
            if let (true, Some(t)) = (due.has("hw.battery.time_left"), b.time_left_s) {
                out.push(s("hw.battery.time_left", t).label("state", b.state.clone()));
            }
            if due.has("krm.battery.state") {
                self.states.emit(s("krm.battery.state", 1.0), &b.name, &b.state, out);
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn freebsd_acpi() {
        let read = |s: &str| acpi(&SysctlDump::parse(s));
        let b = read("hw.acpi.battery.life: 74\nhw.acpi.battery.time: 185\nhw.acpi.battery.state: 1\n");
        assert_eq!((b[0].charge, b[0].time_left_s, b[0].state.as_str()), (Some(0.74), Some(11_100.0), "discharging"));
        assert!(read("hw.acpi.battery.life: -1\nhw.acpi.battery.state: 7\n").is_empty());
        assert!(read("").is_empty());
    }

    #[test]
    fn macos_smart_battery() {
        let src = "+-o AppleSmartBattery  <class AppleSmartBattery, id 0x1000003ab, registered>\n    {\n      \
            \"TimeRemaining\" = 214\n      \"DesignCapacity\" = 4382\n      \"CurrentCapacity\" = 81\n      \
            \"MaxCapacity\" = 100\n      \"AppleRawMaxCapacity\" = 3944\n      \"IsCharging\" = No\n      \
            \"FullyCharged\" = No\n      \"ExternalConnected\" = No\n      \"CycleCount\" = 212\n      \
            \"BatteryInstalled\" = Yes\n    }\n";
        let b = &parse_ioreg(src)[0];
        assert_eq!((b.charge, b.cycles, b.time_left_s), (Some(0.81), Some(212), Some(12_840.0)));
        assert_eq!(b.state, "discharging");
        assert!((b.health.unwrap() - 0.9).abs() < 0.001);
        assert!(parse_ioreg("").is_empty());
        assert!(parse_ioreg(&src.replace("\"BatteryInstalled\" = Yes", "\"BatteryInstalled\" = No")).is_empty());
    }
}
