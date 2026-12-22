//! `gpu` (26 §4.3): NVIDIA through NVML ([`super::nvml`], where the build can load it), AMD through the Linux sysfs of
//! the `amdgpu` driver, macOS through the `IOAccelerator` statistics.

use std::fs;
use std::path::Path;
use std::sync::Arc;

use super::host::{Gpu, Host};
use super::linux::{file_name, num, sorted_dir};
use super::{CollectError, Collector, Due, Sample, cap, ioreg, note};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

/// Processes reported per GPU, by memory.
const DEFAULT_MAX_PROCESSES: u32 = 50;

/// The GPUs of a Linux machine: AMD cards from sysfs, NVIDIA cards from NVML.
pub fn linux(root: &Path) -> (Vec<Gpu>, Option<CollectError>) {
    let mut gpus = amd(root);
    let driver = root.join("proc/driver/nvidia/version").exists();
    let (more, why) = nvidia(root, driver);
    gpus.extend(more);
    (gpus, why.filter(|_| driver))
}

#[cfg(all(target_os = "linux", target_env = "gnu"))]
fn nvidia(root: &Path, driver: bool) -> (Vec<Gpu>, Option<CollectError>) {
    if !driver && root != Path::new("/") {
        return (Vec::new(), None);
    }
    super::nvml::read()
}

#[cfg(not(all(target_os = "linux", target_env = "gnu")))]
fn nvidia(_: &Path, _: bool) -> (Vec<Gpu>, Option<CollectError>) {
    let arch = if std::env::consts::ARCH == "x86_64" { "amd64" } else { "arm64" };
    let why = CollectError::Unavailable(format!(
        "NVIDIA GPUs need the GPU build of KRM (this one is static and cannot load the driver's library): install \
         krm-{}-linux-{arch}-gpu",
        crate::VERSION
    ));
    (Vec::new(), Some(why))
}

/// `sys/class/drm/card*/device` of AMD cards. Values the card or driver does not have stay empty.
pub fn amd(root: &Path) -> Vec<Gpu> {
    let mut out = Vec::new();
    for card in sorted_dir(&root.join("sys/class/drm")) {
        let id = file_name(&card);
        // connectors are card0-DP-1
        if !id.strip_prefix("card").is_some_and(|n| n.bytes().all(|b| b.is_ascii_digit())) {
            continue;
        }
        let dev = card.join("device");
        let text = |f: &str| fs::read_to_string(dev.join(f)).ok().map(|s| s.trim().to_string());
        if text("vendor").as_deref() != Some("0x1002") {
            continue;
        }
        let hwmon = sorted_dir(&dev.join("hwmon")).into_iter().next();
        let sensor = |f: &str| num::<f64>(&fs::read_to_string(hwmon.as_ref()?.join(f)).ok()?);
        let ratio = |a: Option<f64>, b: Option<f64>| a.zip(b.filter(|b| *b > 0.0)).map(|(a, b)| a / b);
        let bytes = |f: &str| text(f).and_then(|s| num::<u64>(&s));
        out.push(Gpu {
            name: text("product_name")
                .filter(|n| !n.is_empty())
                .unwrap_or_else(|| format!("AMD {}", text("device").unwrap_or_default()).trim().to_string()),
            utilization: text("gpu_busy_percent").and_then(|s| num::<f64>(&s)).map(|p| p / 100.0),
            mem_used: bytes("mem_info_vram_used"),
            mem_total: bytes("mem_info_vram_total"),
            celsius: sensor("temp1_input").map(|t| t / 1000.0),
            power_w: sensor("power1_average").or_else(|| sensor("power1_input")).map(|p| p / 1e6),
            power_limit_w: sensor("power1_cap").map(|p| p / 1e6),
            fan: ratio(sensor("pwm1"), sensor("pwm1_max").or(Some(255.0))),
            core_hz: sensor("freq1_input"),
            memory_hz: sensor("freq2_input"),
            processes: Vec::new(),
            id,
        });
    }
    out
}

/// macOS `ioreg -r -d 1 -w 0 -c IOAccelerator`.
pub fn parse_ioreg(src: &str) -> Vec<Gpu> {
    ioreg::entries(src)
        .into_iter()
        .filter(|e| e.contains("\"PerformanceStatistics\""))
        .enumerate()
        .map(|(i, e)| Gpu {
            id: i.to_string(),
            name: ioreg::get(e, "model").unwrap_or("GPU").to_string(),
            utilization: ioreg::num(e, "Device Utilization %")
                .or_else(|| ioreg::num(e, "GPU Activity(%)"))
                .map(|p| p / 100.0),
            mem_used: ioreg::num(e, "In use system memory").map(|b| b as u64),
            ..Gpu::default()
        })
        .collect()
}

pub struct GpuCollector {
    host: Arc<dyn Host>,
    ids: Filter,
    models: Filter,
    max: usize,
    max_processes: usize,
}

impl GpuCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        Self {
            host,
            ids: rc.filter("gpus"),
            models: rc.filter("models"),
            max: rc.max_items,
            max_processes: rc.options.gpu.max_processes.unwrap_or(DEFAULT_MAX_PROCESSES) as usize,
        }
    }
}

impl Collector for GpuCollector {
    fn name(&self) -> &'static str {
        "gpu"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let (mut gpus, mut why) = self.host.gpus();
        if gpus.is_empty() && why.is_none() {
            return Err(CollectError::Unavailable("no GPU found".into()));
        }
        gpus.retain(|g| self.ids.allows(&g.id) && self.models.allows(&g.name));
        let how = "filter with gpus or models, or raise collectors.gpu.max_items";
        note(&mut why, cap(&mut gpus, self.max, "GPUs", how));
        for mut g in gpus {
            let s = |metric: &'static str, v: f64| {
                Sample::new(metric, v).label("gpu", g.id.clone()).label("hw.name", g.name.clone())
            };
            let (used, total) = (g.mem_used.map(|v| v as f64), g.mem_total.map(|v| v as f64).filter(|t| *t > 0.0));
            for (metric, v) in [
                ("hw.gpu.utilization", g.utilization),
                ("hw.gpu.memory.usage", used),
                ("hw.gpu.memory.limit", total),
                ("hw.gpu.memory.utilization", used.zip(total).map(|(u, t)| u / t)),
                ("hw.gpu.temperature", g.celsius),
                ("hw.gpu.power", g.power_w),
                ("hw.gpu.power.limit", g.power_limit_w),
                ("hw.gpu.fan.speed", g.fan),
            ] {
                if let (true, Some(v)) = (due.has(metric), v) {
                    out.push(s(metric, v));
                }
            }
            if due.has("hw.gpu.clock") {
                for (clock, v) in [("core", g.core_hz), ("memory", g.memory_hz)] {
                    if let Some(v) = v {
                        out.push(s("hw.gpu.clock", v).label("clock", clock));
                    }
                }
            }
            if due.has("krm.gpu.process.memory.usage") {
                g.processes.sort_by(|a, b| b.2.cmp(&a.2).then(a.0.cmp(&b.0)));
                let what = format!("processes of GPU {}", g.id);
                note(&mut why, cap(&mut g.processes, self.max_processes, &what, "raise collectors.gpu.max_processes"));
                for (pid, name, bytes) in g.processes {
                    out.push(
                        Sample::new("krm.gpu.process.memory.usage", bytes as f64)
                            .label("gpu", g.id.clone())
                            .label("process.pid", pid.to_string())
                            .label("process.name", name),
                    );
                }
            }
        }
        why.map_or(Ok(()), Err)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn macos_accelerator_statistics() {
        let src = "+-o AGXAcceleratorG14X  <class AGXAcceleratorG14X, id 0x100000568, registered, matched>\n    {\n      \
            \"model\" = \"Apple M2 Pro\"\n      \"PerformanceStatistics\" = {\"In use system memory (driver)\"=0,\
            \"Alloc system memory\"=8110931968,\"Tiler Utilization %\"=12,\"Renderer Utilization %\"=15,\
            \"Device Utilization %\"=17,\"In use system memory\"=1073741824}\n      \"gpu-core-count\" = 19\n    }\n\n";
        let g = parse_ioreg(src);
        assert_eq!(g.len(), 1);
        assert_eq!((g[0].name.as_str(), g[0].utilization, g[0].mem_used), ("Apple M2 Pro", Some(0.17), Some(1 << 30)));
        assert!(parse_ioreg("").is_empty());
    }
}
