//! KetResourceMonitor (KRM): the agent that measures a machine and sends it to Ket (docs/plan/26).
//!
//! The crate core (#545) holds the configuration model, the metric catalog, the collector scheduler with local
//! aggregation, filters and cardinality caps, and the host collectors. #546 adds the native protocol ([`proto`]), the
//! transports and the shipper ([`transport`]), the offline buffer ([`buffer`]) and the agent loop with the agent API
//! ([`agent`]). #547 adds processes and watches, containers, GPUs, battery, services and TCP ([`collect`]). #548 adds the
//! language runtimes ([`runtime`]). #549 adds custom collection: commands, scrapes and checks ([`custom`]), log tailing
//! ([`logs`]) and the local OTLP receiver ([`otlp_local`]). #550 adds the service installers and `krm docker`
//! ([`service`]).

pub mod agent;
pub mod aggregate;
pub mod buffer;
pub mod collect;
pub mod config;
pub mod custom;
pub mod filter;
pub mod logs;
pub mod otlp_local;
pub mod hint;
pub mod proto;
pub mod runtime;
pub mod scheduler;
pub mod semconv;
pub mod series;
pub mod service;
pub mod transport;

/// Version of the agent (follows Ket's version, 26 §11.4).
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// Native protocol version the agent speaks (`krm.v1`, 26 §8.2).
pub const PROTOCOL: u32 = 1;

/// `<os>-<arch>` of this build in the names the download routes use (26 §11.4).
pub fn platform() -> (&'static str, &'static str) {
    (std::env::consts::OS, std::env::consts::ARCH)
}
