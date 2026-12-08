//! KetResourceMonitor (KRM): the agent that measures a machine and sends it to Ket (docs/plan/26).
//!
//! This crate core (#545) holds the configuration model, the metric catalog, the collector scheduler with local
//! aggregation, filters and cardinality caps, and the host collectors. Transport and the offline buffer (#546) plug in
//! behind [`scheduler::Sink`].

pub mod aggregate;
pub mod collect;
pub mod config;
pub mod filter;
pub mod scheduler;
pub mod semconv;
pub mod series;

/// Version of the agent (follows Ket's version, 26 §11.4).
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// Native protocol version the agent speaks (`krm.v1`, 26 §8.2).
pub const PROTOCOL: u32 = 1;

/// `<os>-<arch>` of this build in the names the download routes use (26 §11.4).
pub fn platform() -> (&'static str, &'static str) {
    (std::env::consts::OS, std::env::consts::ARCH)
}
