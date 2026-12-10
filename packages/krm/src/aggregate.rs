//! Local aggregation windows (26 §4.2): per series, samples within a window become one point carrying the asked
//! stats. The point's value is `avg` when asked, else `last`; counters always aggregate as `last` (cumulative) and
//! add a `<name>.rate` gauge when `rate` is asked.

use std::collections::HashMap;
use std::sync::Arc;

use crate::config::server::Stat;
use crate::semconv::Kind;
use crate::series::{Point, SeriesDef};

#[derive(Debug, Clone)]
struct Window {
    start_ms: i64,
    first: (i64, f64),
    last: (i64, f64),
    values: Vec<f64>,
}

/// Window length (ms) and stats of a series, `None` when it is not aggregated.
pub type WindowOf<'a> = &'a dyn Fn(&SeriesDef) -> Option<(i64, Vec<Stat>)>;

/// Summary of one window.
#[derive(Debug, Clone, PartialEq)]
pub struct Summary {
    pub min: f64,
    pub max: f64,
    pub avg: f64,
    pub p95: f64,
    pub last: f64,
    pub count: u64,
}

/// Nearest-rank percentile on a copy of `values` (`p` in 0..=1).
pub fn percentile(values: &[f64], p: f64) -> f64 {
    if values.is_empty() {
        return f64::NAN;
    }
    let mut v = values.to_vec();
    v.sort_by(f64::total_cmp);
    let rank = (p * v.len() as f64).ceil() as usize;
    v[rank.clamp(1, v.len()) - 1]
}

pub fn summarize(values: &[f64]) -> Summary {
    let count = values.len() as u64;
    let min = values.iter().copied().fold(f64::INFINITY, f64::min);
    let max = values.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    let avg = values.iter().sum::<f64>() / values.len() as f64;
    Summary { min, max, avg, p95: percentile(values, 0.95), last: *values.last().unwrap_or(&f64::NAN), count }
}

/// Aggregation state of every windowed series of a monitor.
#[derive(Debug, Default)]
pub struct Aggregator {
    windows: HashMap<u64, (Arc<SeriesDef>, Window)>,
}

impl Aggregator {
    /// Adds a sample; when it falls past the open window, the closed window's point is pushed to `out` first.
    /// Windows are aligned to multiples of `window_ms` so a fleet's points line up.
    pub fn add(
        &mut self,
        series: Arc<SeriesDef>,
        ts_ms: i64,
        value: f64,
        window_ms: i64,
        stats: &[Stat],
        out: &mut Vec<Point>,
    ) {
        let start = ts_ms - ts_ms.rem_euclid(window_ms.max(1));
        let hash = series.hash;
        match self.windows.get_mut(&hash) {
            Some((_, w)) if w.start_ms == start => {
                w.values.push(value);
                w.last = (ts_ms, value);
                return;
            }
            Some((s, w)) => close(s.clone(), w, window_ms, stats, out),
            None => {}
        }
        self.windows.insert(
            hash,
            (series, Window { start_ms: start, first: (ts_ms, value), last: (ts_ms, value), values: vec![value] }),
        );
    }

    /// Emits every window that ended at or before `now_ms` (a quiet series still reports its last window).
    pub fn flush_due(&mut self, now_ms: i64, window_ms_of: WindowOf<'_>, out: &mut Vec<Point>) {
        self.windows.retain(|_, (s, w)| match window_ms_of(s) {
            Some((wms, stats)) if w.start_ms + wms <= now_ms => {
                close(s.clone(), w, wms, &stats, out);
                false
            }
            Some(_) => true,
            None => false,
        });
    }

    pub fn open_windows(&self) -> usize {
        self.windows.len()
    }
}

fn close(series: Arc<SeriesDef>, w: &Window, window_ms: i64, stats: &[Stat], out: &mut Vec<Point>) {
    let s = summarize(&w.values);
    let has = |st: Stat| stats.contains(&st);
    // stamped at the window end, the moment every sample in it is known
    let ts = w.start_ms + window_ms;
    if series.kind == Kind::Counter {
        out.push(Point { count: has(Stat::Count).then_some(s.count), ..Point::raw(series.clone(), ts, s.last) });
        if has(Stat::Rate) {
            let secs = (w.last.0 - w.first.0) as f64 / 1000.0;
            let rate = if secs > 0.0 { ((w.last.1 - w.first.1) / secs).max(0.0) } else { 0.0 };
            let def = SeriesDef::new(&format!("{}.rate", series.name), Kind::Gauge, "1/s", series.labels.clone());
            out.push(Point::raw(Arc::new(def), ts, rate));
        }
        return;
    }
    out.push(Point {
        series,
        ts_ms: ts,
        value: if has(Stat::Avg) { s.avg } else { s.last },
        min: has(Stat::Min).then_some(s.min),
        max: has(Stat::Max).then_some(s.max),
        p95: has(Stat::P95).then_some(s.p95),
        count: has(Stat::Count).then_some(s.count),
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    fn gauge() -> Arc<SeriesDef> {
        Arc::new(SeriesDef::new("system.cpu.utilization", Kind::Gauge, "1", vec![("state".into(), "user".into())]))
    }

    #[test]
    fn closes_aligned_windows() {
        let mut a = Aggregator::default();
        let mut out = Vec::new();
        let st = [Stat::Avg, Stat::Min, Stat::Max, Stat::P95, Stat::Count];
        for (i, v) in [1.0, 3.0, 2.0, 10.0].iter().enumerate() {
            a.add(gauge(), 1_000 + i as i64 * 100, *v, 1_000, &st, &mut out);
        }
        assert!(out.is_empty());
        a.add(gauge(), 2_050, 5.0, 1_000, &st, &mut out);
        assert_eq!(out.len(), 1);
        let p = &out[0];
        assert_eq!(p.ts_ms, 2_000);
        assert_eq!(p.value, 4.0);
        assert_eq!((p.min, p.max, p.p95, p.count), (Some(1.0), Some(10.0), Some(10.0), Some(4)));

        out.clear();
        a.flush_due(3_000, &|_| Some((1_000, st.to_vec())), &mut out);
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].value, 5.0);
        assert_eq!(a.open_windows(), 0);
    }

    #[test]
    fn last_without_avg_and_counter_rate() {
        let mut a = Aggregator::default();
        let mut out = Vec::new();
        a.add(gauge(), 0, 1.0, 10_000, &[Stat::Last], &mut out);
        a.add(gauge(), 5_000, 7.0, 10_000, &[Stat::Last], &mut out);
        a.add(gauge(), 10_000, 0.0, 10_000, &[Stat::Last], &mut out);
        assert_eq!(out[0].value, 7.0);
        assert_eq!(out[0].min, None);

        let c = Arc::new(SeriesDef::new("system.network.io", Kind::Counter, "By", vec![]));
        let mut out = Vec::new();
        a.add(c.clone(), 0, 100.0, 10_000, &[Stat::Rate], &mut out);
        a.add(c.clone(), 5_000, 600.0, 10_000, &[Stat::Rate], &mut out);
        a.add(c, 10_000, 700.0, 10_000, &[Stat::Rate], &mut out);
        assert_eq!(out.len(), 2);
        assert_eq!(out[0].value, 600.0, "counters keep last");
        assert_eq!(out[1].series.name, "system.network.io.rate");
        assert_eq!(out[1].value, 100.0);
    }

    proptest! {
        // stats match a straightforward reference over any sample set
        #[test]
        fn summary_matches_reference(values in prop::collection::vec(-1e6f64..1e6, 1..400)) {
            let s = summarize(&values);
            let mut sorted = values.clone();
            sorted.sort_by(f64::total_cmp);
            prop_assert_eq!(s.min, sorted[0]);
            prop_assert_eq!(s.max, *sorted.last().unwrap());
            prop_assert_eq!(s.count, values.len() as u64);
            prop_assert_eq!(s.last, *values.last().unwrap());
            let avg = values.iter().sum::<f64>() / values.len() as f64;
            prop_assert!((s.avg - avg).abs() < 1e-9);
            // nearest rank: at least 95 % of values are ≤ p95, and fewer than 95 % are < p95
            let le = sorted.iter().filter(|v| **v <= s.p95).count() as f64;
            let lt = sorted.iter().filter(|v| **v < s.p95).count() as f64;
            prop_assert!(le >= 0.95 * values.len() as f64);
            prop_assert!(lt < 0.95 * values.len() as f64);
            prop_assert!(s.min <= s.p95 && s.p95 <= s.max);
        }

        // every sample lands in exactly one window: total count over emitted points equals samples added
        #[test]
        fn windows_partition_samples(gaps in prop::collection::vec(1i64..3_000, 1..200), window in 1_000i64..10_000) {
            let mut a = Aggregator::default();
            let mut out = Vec::new();
            let mut ts = 0;
            for g in &gaps {
                ts += g;
                a.add(gauge(), ts, 1.0, window, &[Stat::Count], &mut out);
            }
            a.flush_due(i64::MAX / 2, &|_| Some((window, vec![Stat::Count])), &mut out);
            let total: u64 = out.iter().map(|p| p.count.unwrap()).sum();
            prop_assert_eq!(total, gaps.len() as u64);
            prop_assert!(out.windows(2).all(|w| w[0].ts_ms < w[1].ts_ms));
            prop_assert!(out.iter().all(|p| p.ts_ms % window == 0));
        }
    }
}
