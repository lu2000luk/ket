//! Go: `expvar` (`/debug/vars`) and `net/http/pprof` (`/debug/pprof/goroutine?debug=1`) (26 §6.2).

use serde_json::Value;

use super::{Reading, http};
use crate::collect::CollectError;

pub async fn expvar(client: &http::Client) -> Result<Reading, CollectError> {
    let body = client.get(client.url("/debug/vars"), "application/json").await?;
    let v: Value = serde_json::from_slice(&body)
        .map_err(|_| CollectError::Failed("the endpoint did not answer with expvar JSON: check its path".into()))?;
    from_expvar(&v)
}

/// `runtime.MemStats` as `expvar` publishes it.
pub fn from_expvar(v: &Value) -> Result<Reading, CollectError> {
    let m = &v["memstats"];
    let num = |k: &str| m[k].as_f64();
    let mut r = Reading::default();
    for (state, k) in
        [("alloc", "HeapAlloc"), ("inuse", "HeapInuse"), ("idle", "HeapIdle"), ("released", "HeapReleased")]
    {
        r.opt("go.memory.heap", &[("state", state)], num(k));
    }
    r.opt("krm.runtime.memory.heap", &[], num("HeapAlloc"));
    r.opt("go.memory.used", &[("go.memory.type", "stack")], num("StackInuse"));
    if let (Some(sys), Some(released), Some(stack)) = (num("Sys"), num("HeapReleased"), num("StackInuse")) {
        r.push("go.memory.used", &[("go.memory.type", "other")], (sys - released - stack).max(0.0));
    }
    r.opt("go.memory.allocated", &[], num("TotalAlloc"));
    r.opt("go.memory.allocations", &[], num("Mallocs"));
    r.opt("go.memory.gc.goal", &[], num("NextGC"));
    r.opt("go.gc.count", &[], num("NumGC"));
    r.opt("go.gc.pause.duration", &[], num("PauseTotalNs").map(|ns| ns / 1e9));
    // PauseNs is a ring of the last 256 pauses
    let taken = num("NumGC").unwrap_or(0.0).min(256.0) as usize;
    let mut pauses: Vec<f64> = m["PauseNs"].as_array().into_iter().flatten().filter_map(Value::as_f64).collect();
    pauses.sort_by(|a, b| b.total_cmp(a));
    pauses.truncate(taken);
    if let Some(last) = pauses.len().checked_sub(1) {
        // sorted longest first
        for (q, at) in [("0", last), ("0.5", last / 2), ("0.75", last / 4), ("1", 0)] {
            r.push("go.gc.pause", &[("quantile", q)], pauses[at] / 1e9);
        }
    }
    r.non_empty("the endpoint has no memstats: import expvar in the application")
}

pub async fn pprof(client: &http::Client) -> Result<Reading, CollectError> {
    let mut url = client.url("/debug/pprof/goroutine");
    if !url.path().ends_with("/goroutine") {
        url = client.at("/debug/pprof/goroutine");
    }
    url.set_query(Some("debug=1"));
    let body = client.get(url, "text/plain").await?;
    from_pprof(&String::from_utf8_lossy(&body))
}

/// The first line of the text profile: `goroutine profile: total 7`.
pub fn from_pprof(text: &str) -> Result<Reading, CollectError> {
    let mut r = Reading::default();
    let total = text.lines().next().and_then(|l| l.strip_prefix("goroutine profile: total ")?.trim().parse().ok());
    r.opt("go.goroutine.count", &[], total);
    r.non_empty("the endpoint did not answer with a goroutine profile: import net/http/pprof in the application")
}
