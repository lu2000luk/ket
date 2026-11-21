//! Any input binaries and shapes either fail with an `Error` or return outputs of the documented
//! sizes; no kernel ever panics (01 §11.4: fuzz targets for every parser).
//!
//! Layout: `[kernel, d, k, iters, ...]` then the rest split into up to four binaries at the
//! offsets in bytes 4..8 (scaled to the remaining length).
#![no_main]

use ket_native::*;
use libfuzzer_sys::fuzz_target;

type Case<'a> = (u8, usize, usize, usize, [&'a [u8]; 4]);

fn split(data: &[u8]) -> Option<Case<'_>> {
    let (head, rest) = data.split_first_chunk::<8>()?;
    let len = rest.len();
    let mut cuts = [0usize; 3];
    for (c, &b) in cuts.iter_mut().zip(&head[4..7]) {
        *c = len * usize::from(b) / 255;
    }
    cuts.sort_unstable();
    let (a, r) = rest.split_at(cuts[0]);
    let (b, r) = r.split_at(cuts[1] - cuts[0]);
    let (c, e) = r.split_at(cuts[2] - cuts[1]);
    Some((
        head[0],
        usize::from(head[1] % 17),
        usize::from(head[2] % 9),
        usize::from(head[3]),
        [a, b, c, e],
    ))
}

fn floats(b: &[u8]) -> Vec<f32> {
    // keep whole values only; NaN/inf survive here on purpose so every kernel sees them via f32s
    f32s(&b[..b.len() / 4 * 4]).unwrap_or_default()
}

fuzz_target!(|data: &[u8]| {
    let Some((kernel, d, k, iters, [a, b, c, e])) = split(data) else {
        return;
    };
    let _ = f32s(a);
    let _ = f64s(b);
    match kernel % 11 {
        0 => {
            if let Ok(out) = affine(&floats(a), d, &floats(b), &floats(c), &floats(e)) {
                let n = floats(a).len() / d.max(1);
                let m = floats(b).len() / d.max(1);
                assert_eq!(out.len(), n * m);
            }
        }
        1 => {
            if let Ok((l, s)) = nearest(&floats(a), d, &floats(b)) {
                assert_eq!(l.len(), s.len());
                let k = floats(b).len() / d.max(1);
                assert!(l.iter().all(|&j| (j as usize) < k));
            }
        }
        2 => {
            if let Ok((v, t)) = min_dist(&floats(a), d, &floats(b), &floats(c)) {
                assert_eq!(v.len(), floats(a).len() / d.max(1));
                assert!(t >= 0.0 || t.is_nan());
            }
        }
        3 => {
            let w = floats(a);
            if let Ok(i) = weighted_pick(&w, f64::from(k as u8) * 0.37) {
                assert!(i < w.len());
            }
        }
        4 => {
            let _ = moments_accumulate(b, &floats(a), d);
        }
        5 => {
            let _ = moments_finalize(b, d);
        }
        6 => {
            if let Ok((v, _, _, steps)) = power_iterate(
                &floats(a),
                d,
                &floats(b),
                &floats(c),
                &floats(e),
                iters,
                1e-9,
            ) {
                assert_eq!(v.len(), d);
                assert!(steps <= iters);
            }
        }
        7 => {
            let _ = kmeans_accumulate(b, &floats(a), d, &floats(c));
        }
        8 => {
            if let Ok((c2, _, _, empty)) = kmeans_finalize(b, &floats(c), d) {
                assert_eq!(c2.len(), floats(c).len());
                assert!(empty <= c2.len() / d.max(1));
            }
        }
        9 => {
            let _ = logreg_accumulate(b, &floats(a), d, &floats(c), &floats(e));
        }
        _ => {
            let _ = logreg_step(b, &floats(a), d, f64::from(k as u8));
            let _ = logreg_predict(&floats(c), d, &floats(a));
        }
    }
});
