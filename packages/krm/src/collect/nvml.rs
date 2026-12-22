//! NVIDIA GPUs through the driver's NVML library, loaded at runtime (26 §4.3).

use std::sync::Mutex;

use nvml_wrapper::enum_wrappers::device::{Clock, TemperatureSensor};
use nvml_wrapper::enums::device::UsedGpuMemory;
use nvml_wrapper::error::NvmlError;
use nvml_wrapper::{Device, Nvml};

use super::host::{Gpu, R};
use super::{CollectError, note};

/// Loading and initializing the library takes a while, so it stays open.
static NVML: Mutex<Option<Nvml>> = Mutex::new(None);

fn err(e: NvmlError) -> CollectError {
    match e {
        NvmlError::NoPermission => CollectError::PermissionDenied(
            "the NVIDIA driver refuses KRM's user: reinstall with `krm service install --group video` (Windows: \
             `--run-as LocalSystem`)"
                .into(),
        ),
        NvmlError::LibloadingError(_) => CollectError::Unavailable(
            "the NVIDIA driver's NVML library cannot be loaded: install the driver, or in a container start KRM with the \
             NVIDIA container runtime (`--gpus all`)"
                .into(),
        ),
        NvmlError::DriverNotLoaded => CollectError::Unavailable("the NVIDIA driver is not loaded".into()),
        e => CollectError::Failed(format!("NVML: {e}")),
    }
}

/// A reading the card may not have (a laptop GPU without fan control, a vGPU): only real failures are errors.
fn opt<T>(r: Result<T, NvmlError>) -> R<Option<T>> {
    match r {
        Ok(v) => Ok(Some(v)),
        Err(e @ (NvmlError::NoPermission | NvmlError::GpuLost | NvmlError::Uninitialized)) => Err(err(e)),
        Err(_) => Ok(None),
    }
}

fn gpu(nvml: &Nvml, i: u32, d: &Device) -> R<Gpu> {
    let mem = opt(d.memory_info())?;
    let mut processes: Vec<(u32, String, u64)> = Vec::new();
    for p in [opt(d.running_compute_processes())?, opt(d.running_graphics_processes())?].into_iter().flatten().flatten()
    {
        // Windows does not tell the memory of a process
        if let UsedGpuMemory::Used(bytes) = p.used_gpu_memory
            && !processes.iter().any(|(pid, ..)| *pid == p.pid)
        {
            let path = nvml.sys_process_name(p.pid, 256).unwrap_or_default();
            processes.push((p.pid, path.rsplit(['/', '\\']).next().unwrap_or("").to_string(), bytes));
        }
    }
    let hz = |c| Ok::<_, CollectError>(opt(d.clock_info(c))?.map(|mhz| f64::from(mhz) * 1e6));
    let watts = |mw: Option<u32>| mw.map(|v| f64::from(v) / 1000.0);
    Ok(Gpu {
        id: i.to_string(),
        name: opt(d.name())?.unwrap_or_else(|| "NVIDIA GPU".into()),
        utilization: opt(d.utilization_rates())?.map(|u| f64::from(u.gpu) / 100.0),
        mem_used: mem.as_ref().map(|m| m.used),
        mem_total: mem.as_ref().map(|m| m.total),
        celsius: opt(d.temperature(TemperatureSensor::Gpu))?.map(f64::from),
        power_w: watts(opt(d.power_usage())?),
        power_limit_w: watts(opt(d.power_management_limit())?),
        fan: opt(d.fan_speed(0))?.map(|p| f64::from(p) / 100.0),
        core_hz: hz(Clock::Graphics)?,
        memory_hz: hz(Clock::Memory)?,
        processes,
    })
}

/// The cards that can be read; the error names the ones that cannot (one that fell off the bus must not hide the others).
fn each(count: u32, read: impl Fn(u32) -> R<Gpu>) -> (Vec<Gpu>, Option<CollectError>) {
    let (mut gpus, mut why) = (Vec::new(), None);
    for i in 0..count {
        match read(i) {
            Ok(g) => gpus.push(g),
            Err(mut e) => {
                e.reason_mut().insert_str(0, &format!("GPU {i}: "));
                note(&mut why, e);
            }
        }
    }
    (gpus, why)
}

pub fn read() -> (Vec<Gpu>, Option<CollectError>) {
    let mut slot = NVML.lock().unwrap_or_else(|p| p.into_inner());
    if slot.is_none() {
        match Nvml::init() {
            Ok(nvml) => *slot = Some(nvml),
            Err(e) => return (Vec::new(), Some(err(e))),
        }
    }
    let nvml = slot.as_ref().expect("initialized above");
    let (gpus, why) = match nvml.device_count() {
        Ok(n) => each(n, |i| gpu(nvml, i, &nvml.device_by_index(i).map_err(err)?)),
        Err(e) => (Vec::new(), Some(err(e))),
    };
    if gpus.is_empty() && matches!(why, Some(CollectError::Failed(_))) {
        // a driver update invalidates the library: load it again next time
        *slot = None;
    }
    (gpus, why)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_lost_card_does_not_hide_the_others() {
        let (gpus, why) = each(4, |i| match i {
            1 | 3 => Err(err(NvmlError::GpuLost)),
            i => Ok(Gpu { id: i.to_string(), ..Gpu::default() }),
        });
        assert_eq!(gpus.iter().map(|g| g.id.as_str()).collect::<Vec<_>>(), ["0", "2"]);
        assert!(
            matches!(&why, Some(CollectError::Failed(m)) if m.contains("GPU 1: ") && m.contains("GPU 3: ")),
            "{why:?}"
        );
    }
}
