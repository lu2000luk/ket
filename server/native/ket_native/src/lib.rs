//! Numeric kernels behind `Ket.Native` (docs/plan/01-architecture.md §11.4, 02 §9.6, 05 §8.6).
//!
//! Every kernel is a pure function over row-major matrices of `f32` (packed little-endian in the
//! NIF binaries) that works on one chunk of rows. The Elixir wrappers (`Ket.Behavior.Kernels`)
//! slice the rows, loop, and carry accumulator state between calls, so one call does at most
//! [`MAX_WORK`] multiply-adds and the caller stays cancellable between chunks. Sums run in `f64`
//! in row order; accumulator states are packed `f64` so chunking does not lose precision.
//!
//! The Elixir oracle (`test/support/behavior_kernels_oracle.ex`) mirrors each kernel operation
//! for operation; the property tests compare the two.
#![forbid(unsafe_code)]
// Matrix code indexes rows and columns by position; iterator chains would hide the math.
#![allow(clippy::needless_range_loop)]
#![cfg_attr(
    not(test),
    deny(clippy::unwrap_used, clippy::expect_used, clippy::panic)
)]

#[cfg(feature = "nif")]
mod nif;
pub mod pdf;
#[cfg(test)]
mod tests;

/// Upper bound on multiply-adds per call. At a conservative 0.25 G multiply-adds/s on one core a
/// call stays within 100 ms (01 §11.4); the wrappers default to well under it.
pub const MAX_WORK: u64 = 25_000_000;
/// Widest row a kernel accepts (behavior spaces have D ≤ 256, 02 §9.6).
pub const MAX_DIM: usize = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    /// A binary's length is not a whole number of `f32` / `f64` values.
    BadLength,
    /// The values do not form the matrices the kernel needs (`d`, row counts, state size).
    BadShape,
    /// An input value is NaN or infinite.
    NonFinite,
    /// The call would exceed [`MAX_WORK`]; the caller must chunk.
    TooMuchWork,
    /// A scalar argument is out of range.
    BadArgument,
    /// The Newton system is not positive definite.
    Singular,
}

/// Decodes packed little-endian `f32`s, rejecting NaN and infinities.
pub fn f32s(bytes: &[u8]) -> Result<Vec<f32>, Error> {
    let (chunks, rest) = bytes.as_chunks::<4>();
    if !rest.is_empty() {
        return Err(Error::BadLength);
    }
    chunks
        .iter()
        .map(|&a| {
            let v = f32::from_le_bytes(a);
            if v.is_finite() {
                Ok(v)
            } else {
                Err(Error::NonFinite)
            }
        })
        .collect()
}

/// Decodes a packed little-endian `f64` accumulator state, rejecting NaN and infinities.
pub fn f64s(bytes: &[u8]) -> Result<Vec<f64>, Error> {
    let (chunks, rest) = bytes.as_chunks::<8>();
    if !rest.is_empty() {
        return Err(Error::BadLength);
    }
    chunks
        .iter()
        .map(|&a| {
            let v = f64::from_le_bytes(a);
            if v.is_finite() {
                Ok(v)
            } else {
                Err(Error::NonFinite)
            }
        })
        .collect()
}

fn check_dim(d: usize) -> Result<(), Error> {
    if d == 0 || d > MAX_DIM {
        Err(Error::BadShape)
    } else {
        Ok(())
    }
}

/// Row count of a `len`-value matrix with `d` columns.
fn rows(len: usize, d: usize) -> Result<usize, Error> {
    check_dim(d)?;
    if len.is_multiple_of(d) {
        Ok(len / d)
    } else {
        Err(Error::BadShape)
    }
}

fn work(parts: &[usize]) -> Result<(), Error> {
    let total = parts
        .iter()
        .fold(1u64, |acc, &p| acc.saturating_mul(p as u64));
    if total > MAX_WORK {
        Err(Error::TooMuchWork)
    } else {
        Ok(())
    }
}

/// Σ (a − b)² in f64, in index order.
fn sq_dist(a: &[f32], b: &[f32]) -> f64 {
    let mut s = 0.0f64;
    for (&x, &y) in a.iter().zip(b) {
        let t = f64::from(x) - f64::from(y);
        s += t * t;
    }
    s
}

fn state(bytes: &[u8], len: usize) -> Result<Vec<f64>, Error> {
    if bytes.is_empty() {
        return Ok(vec![0.0; len]);
    }
    let s = f64s(bytes)?;
    if s.len() == len {
        Ok(s)
    } else {
        Err(Error::BadShape)
    }
}

fn nearest_of(row: &[f32], c: &[f32], d: usize) -> (usize, f64) {
    let mut best = (0usize, f64::INFINITY);
    for (j, cr) in c.chunks_exact(d).enumerate() {
        let s = sq_dist(row, cr);
        if s < best.1 {
            best = (j, s);
        }
    }
    best
}

/// Batch linear scoring: `out[i, j] = b[j] + Σ_k (x[i, k] − center[k]) · w[j, k]` for `n × d`
/// rows `x` and `m × d` weights `w` (`b` and `center` may be empty). Serves policy scorers
/// (05 §8.6.2) and PCA projection.
pub fn affine(
    x: &[f32],
    d: usize,
    w: &[f32],
    b: &[f32],
    center: &[f32],
) -> Result<Vec<f32>, Error> {
    let n = rows(x.len(), d)?;
    let m = rows(w.len(), d)?;
    if m == 0 || (!b.is_empty() && b.len() != m) || (!center.is_empty() && center.len() != d) {
        return Err(Error::BadShape);
    }
    work(&[n, m, d])?;
    let mut out = Vec::with_capacity(n * m);
    let mut row = vec![0.0f64; d];
    for xr in x.chunks_exact(d) {
        for (k, r) in row.iter_mut().enumerate() {
            let x = xr.get(k).map_or(0.0, |&v| f64::from(v));
            *r = x - center.get(k).map_or(0.0, |&v| f64::from(v));
        }
        for (j, wr) in w.chunks_exact(d).enumerate() {
            let mut s = b.get(j).map_or(0.0, |&v| f64::from(v));
            for (&a, &c) in row.iter().zip(wr) {
                s += a * f64::from(c);
            }
            out.push(s as f32);
        }
    }
    Ok(out)
}

/// Nearest centroid of each row (ties go to the lower index) and its squared distance.
pub fn nearest(x: &[f32], d: usize, c: &[f32]) -> Result<(Vec<u32>, Vec<f32>), Error> {
    let n = rows(x.len(), d)?;
    let k = rows(c.len(), d)?;
    if k == 0 || u32::try_from(k).is_err() {
        return Err(Error::BadShape);
    }
    work(&[n, k, d])?;
    let mut labels = Vec::with_capacity(n);
    let mut dists = Vec::with_capacity(n);
    for xr in x.chunks_exact(d) {
        let (j, s) = nearest_of(xr, c, d);
        labels.push(u32::try_from(j).map_err(|_| Error::BadShape)?);
        dists.push(s as f32);
    }
    Ok((labels, dists))
}

/// k-means++ seeding step: `min(prev[i], ‖x[i] − center‖²)` per row (`prev` empty for the first
/// center) and the f64 sum of the returned (f32) values.
pub fn min_dist(
    x: &[f32],
    d: usize,
    prev: &[f32],
    center: &[f32],
) -> Result<(Vec<f32>, f64), Error> {
    let n = rows(x.len(), d)?;
    if center.len() != d || (!prev.is_empty() && prev.len() != n) {
        return Err(Error::BadShape);
    }
    work(&[n, d])?;
    let mut out = Vec::with_capacity(n);
    let mut total = 0.0f64;
    for (i, xr) in x.chunks_exact(d).enumerate() {
        let s = sq_dist(xr, center) as f32;
        let v = match prev.get(i) {
            Some(&p) if p <= s => p,
            _ => s,
        };
        total += f64::from(v);
        out.push(v);
    }
    Ok((out, total))
}

/// Index of the first positive weight whose running f64 sum exceeds `target`; the last positive
/// weight when rounding leaves the sum at or below it. Zero and negative weights are skipped.
pub fn weighted_pick(w: &[f32], target: f64) -> Result<usize, Error> {
    if !target.is_finite() || target < 0.0 {
        return Err(Error::BadArgument);
    }
    work(&[w.len()])?;
    let mut cum = 0.0f64;
    let mut last = None;
    for (i, &v) in w.iter().enumerate() {
        if v > 0.0 {
            cum += f64::from(v);
            last = Some(i);
            if cum > target {
                return Ok(i);
            }
        }
    }
    last.ok_or(Error::BadArgument)
}

/// Mean and co-moment accumulation (Chan et al. pairwise merge). State: `[n, mean(d), M2(d × d)]`
/// as f64, empty for a fresh start.
pub fn moments_accumulate(state_bytes: &[u8], x: &[f32], d: usize) -> Result<Vec<f64>, Error> {
    let n_b = rows(x.len(), d)?;
    let len = 1 + d + d * d;
    let mut st = state(state_bytes, len)?;
    work(&[n_b.max(1), d, d])?;
    if n_b == 0 {
        return Ok(st);
    }
    let mut mean_b = vec![0.0f64; d];
    for xr in x.chunks_exact(d) {
        for (m, &v) in mean_b.iter_mut().zip(xr) {
            *m += f64::from(v);
        }
    }
    let nb = n_b as f64;
    for m in mean_b.iter_mut() {
        *m /= nb;
    }
    let mut m2_b = vec![0.0f64; d * d];
    let mut dev = vec![0.0f64; d];
    for xr in x.chunks_exact(d) {
        for ((t, &v), &m) in dev.iter_mut().zip(xr).zip(&mean_b) {
            *t = f64::from(v) - m;
        }
        for i in 0..d {
            let di = dev[i];
            for j in i..d {
                m2_b[i * d + j] += di * dev[j];
            }
        }
    }
    let na = st[0];
    let n = na + nb;
    let mut delta = vec![0.0f64; d];
    for (k, t) in delta.iter_mut().enumerate() {
        *t = mean_b[k] - st[1 + k];
    }
    let f = na * nb / n;
    for i in 0..d {
        for j in i..d {
            let v = st[1 + d + i * d + j] + m2_b[i * d + j] + delta[i] * delta[j] * f;
            st[1 + d + i * d + j] = v;
            st[1 + d + j * d + i] = v;
        }
    }
    for (k, &t) in delta.iter().enumerate() {
        st[1 + k] += t * nb / n;
    }
    st[0] = n;
    Ok(st)
}

/// `(mean, sample covariance M2 / (n − 1), n)` of a moments state; needs n ≥ 2.
pub fn moments_finalize(state_bytes: &[u8], d: usize) -> Result<(Vec<f32>, Vec<f32>, u64), Error> {
    check_dim(d)?;
    let st = state(state_bytes, 1 + d + d * d)?;
    let n = st[0];
    if n < 2.0 || n.fract() != 0.0 {
        return Err(Error::BadArgument);
    }
    let mean = st[1..1 + d].iter().map(|&v| v as f32).collect();
    let cov = st[1 + d..]
        .iter()
        .map(|&v| (v / (n - 1.0)) as f32)
        .collect();
    Ok((mean, cov, n as u64))
}

/// `C v − Σ_i λ_i (u_i · v) u_i`: the covariance with the found components deflated.
fn deflated(cov: &[f32], prev: &[f32], vals: &[f32], v: &[f64], d: usize) -> Vec<f64> {
    let mut y: Vec<f64> = cov
        .chunks_exact(d)
        .map(|row| {
            let mut s = 0.0f64;
            for (&c, &x) in row.iter().zip(v) {
                s += f64::from(c) * x;
            }
            s
        })
        .collect();
    for (u, &lam) in prev.chunks_exact(d).zip(vals) {
        let mut p = 0.0f64;
        for (&a, &b) in u.iter().zip(v) {
            p += f64::from(a) * b;
        }
        let f = f64::from(lam) * p;
        for (t, &a) in y.iter_mut().zip(u) {
            *t -= f * f64::from(a);
        }
    }
    y
}

/// Removes from `y` its projection on each found component (Gram-Schmidt, two passes since the
/// f32 components are neither exactly unit nor exactly orthogonal): past the covariance's rank the
/// deflated operator is only rounding residue, which would otherwise pull `y` back into the span
/// of `prev`.
fn orthogonalize(y: &mut [f64], prev: &[f32], d: usize) {
    for _ in 0..2 {
        for u in prev.chunks_exact(d) {
            let (mut p, mut uu) = (0.0f64, 0.0f64);
            for (&a, &b) in u.iter().zip(y.iter()) {
                p += f64::from(a) * b;
                uu += f64::from(a) * f64::from(a);
            }
            if uu > 0.0 {
                let f = p / uu;
                for (t, &a) in y.iter_mut().zip(u) {
                    *t -= f * f64::from(a);
                }
            }
        }
    }
}

fn unit(v: &mut [f64]) -> bool {
    let norm = dot(v, v).sqrt();
    if norm == 0.0 {
        return false;
    }
    for t in v.iter_mut() {
        *t /= norm;
    }
    true
}

fn dot(a: &[f64], b: &[f64]) -> f64 {
    let mut s = 0.0f64;
    for (&x, &y) in a.iter().zip(b) {
        s += x * y;
    }
    s
}

/// Up to `iters` power-iteration steps for the next principal component of the `d × d`
/// covariance `cov`, deflated by the components found so far (`prev`, `k × d`, eigenvalues
/// `vals`), from `v0`. Returns `(v, Rayleigh quotient, converged, steps)`; `v` is unit length,
/// orthogonal to `prev` (each step re-orthogonalizes) and has its largest-magnitude entry positive. Converged when `1 − |v_t · v_{t−1}| ≤ tol`, or when the
/// deflated covariance maps `v` to (near) zero, at most `1e-5 · λ_1` (λ = 0).
pub fn power_iterate(
    cov: &[f32],
    d: usize,
    prev: &[f32],
    vals: &[f32],
    v0: &[f32],
    iters: usize,
    tol: f64,
) -> Result<(Vec<f32>, f64, bool, usize), Error> {
    check_dim(d)?;
    let k = rows(prev.len(), d)?;
    if cov.len() != d * d || vals.len() != k || v0.len() != d {
        return Err(Error::BadShape);
    }
    if iters == 0 || !tol.is_finite() || tol < 0.0 {
        return Err(Error::BadArgument);
    }
    work(&[iters.saturating_add(1), d, d + 6 * k])?;
    let mut v: Vec<f64> = v0.iter().map(|&x| f64::from(x)).collect();
    if !unit(&mut v) {
        return Err(Error::BadArgument);
    }
    orthogonalize(&mut v, prev, d);
    if !unit(&mut v) {
        return Err(Error::BadArgument);
    }
    // past the rank, what survives deflation and Gram-Schmidt is f32 rounding residue of λ_1
    let tiny = vals.first().map_or(0.0, |&l| 1e-5 * f64::from(l).abs());
    let mut converged = false;
    let mut steps = 0;
    let mut zero = false;
    while steps < iters {
        steps += 1;
        let mut y = deflated(cov, prev, vals, &v, d);
        orthogonalize(&mut y, prev, d);
        let n = dot(&y, &y).sqrt();
        if n <= tiny {
            converged = true;
            zero = true;
            break;
        }
        for t in y.iter_mut() {
            *t /= n;
        }
        let c = dot(&y, &v).abs();
        v = y;
        if 1.0 - c <= tol {
            converged = true;
            break;
        }
    }
    let lambda = if zero {
        0.0
    } else {
        dot(&v, &deflated(cov, prev, vals, &v, d))
    };
    let mut big = 0.0f64;
    let mut sign = 1.0f64;
    for &x in &v {
        if x.abs() > big {
            big = x.abs();
            sign = if x < 0.0 { -1.0 } else { 1.0 };
        }
    }
    Ok((
        v.iter().map(|&x| (x * sign) as f32).collect(),
        lambda,
        converged,
        steps,
    ))
}

/// One Lloyd pass over a chunk. State: `[inertia, counts(k), sums(k × d)]` as f64.
pub fn kmeans_accumulate(
    state_bytes: &[u8],
    x: &[f32],
    d: usize,
    c: &[f32],
) -> Result<Vec<f64>, Error> {
    let n = rows(x.len(), d)?;
    let k = rows(c.len(), d)?;
    if k == 0 {
        return Err(Error::BadShape);
    }
    let mut st = state(state_bytes, 1 + k + k * d)?;
    work(&[n.max(1), k, d])?;
    for xr in x.chunks_exact(d) {
        let (j, s) = nearest_of(xr, c, d);
        st[0] += s;
        st[1 + j] += 1.0;
        let base = 1 + k + j * d;
        for (t, &v) in st[base..base + d].iter_mut().zip(xr) {
            *t += f64::from(v);
        }
    }
    Ok(st)
}

/// New centroids from a Lloyd state (an empty cluster keeps its centroid), the largest squared
/// centroid move, the pass's inertia and the number of empty clusters.
pub fn kmeans_finalize(
    state_bytes: &[u8],
    c: &[f32],
    d: usize,
) -> Result<(Vec<f32>, f64, f64, usize), Error> {
    let k = rows(c.len(), d)?;
    if k == 0 {
        return Err(Error::BadShape);
    }
    let st = state(state_bytes, 1 + k + k * d)?;
    let mut out = Vec::with_capacity(k * d);
    let mut shift = 0.0f64;
    let mut empty = 0;
    for (j, old) in c.chunks_exact(d).enumerate() {
        let count = st[1 + j];
        if count > 0.0 {
            let base = 1 + k + j * d;
            let new: Vec<f32> = st[base..base + d]
                .iter()
                .map(|&s| (s / count) as f32)
                .collect();
            shift = shift.max(sq_dist(&new, old));
            out.extend(new);
        } else {
            empty += 1;
            out.extend_from_slice(old);
        }
    }
    Ok((out, shift, st[0], empty))
}

fn logit(x: &[f32], w: &[f32]) -> f64 {
    let mut z = 0.0f64;
    for (&a, &b) in x.iter().zip(w) {
        z += f64::from(a) * f64::from(b);
    }
    // intercept last (x̃ = [x, 1])
    z + w.get(x.len()).map_or(0.0, |&b| f64::from(b))
}

fn sigmoid(z: f64) -> f64 {
    if z >= 0.0 {
        1.0 / (1.0 + (-z).exp())
    } else {
        let e = z.exp();
        e / (1.0 + e)
    }
}

/// Newton (IRLS) sufficient statistics for L2 logistic regression over a chunk, at weights `w`
/// (`d + 1`, intercept last) and labels `y ∈ [0, 1]`. State: `[n, loss, grad(p), H(p × p)]` with
/// `p = d + 1`; only H's upper triangle is filled.
pub fn logreg_accumulate(
    state_bytes: &[u8],
    x: &[f32],
    d: usize,
    y: &[f32],
    w: &[f32],
) -> Result<Vec<f64>, Error> {
    let n = rows(x.len(), d)?;
    let p = d + 1;
    if y.len() != n || w.len() != p {
        return Err(Error::BadShape);
    }
    if y.iter().any(|&v| !(0.0..=1.0).contains(&v)) {
        return Err(Error::BadArgument);
    }
    let mut st = state(state_bytes, 2 + p + p * p)?;
    work(&[n.max(1), p, p])?;
    let mut xt = vec![0.0f64; p];
    for (xr, &yv) in x.chunks_exact(d).zip(y) {
        let z = logit(xr, w);
        let pr = sigmoid(z);
        let yv = f64::from(yv);
        st[0] += 1.0;
        st[1] += z.max(0.0) + (-z.abs()).exp().ln_1p() - yv * z;
        for (t, &v) in xt.iter_mut().zip(xr) {
            *t = f64::from(v);
        }
        xt[d] = 1.0;
        let r = pr - yv;
        let s = pr * (1.0 - pr);
        for i in 0..p {
            st[2 + i] += r * xt[i];
            let si = s * xt[i];
            for j in i..p {
                st[2 + p + i * p + j] += si * xt[j];
            }
        }
    }
    Ok(st)
}

/// One Newton step from a logistic state: solves `(H + l2·I′) Δ = g + l2·w′` (the intercept is
/// not penalized) by Cholesky and returns `(w − Δ, ‖Δ‖, objective at w)`, where the objective is
/// the mean-free sum `loss + l2/2 · ‖w′‖²`.
pub fn logreg_step(
    state_bytes: &[u8],
    w: &[f32],
    d: usize,
    l2: f64,
) -> Result<(Vec<f32>, f64, f64), Error> {
    check_dim(d)?;
    let p = d + 1;
    if w.len() != p {
        return Err(Error::BadShape);
    }
    if !l2.is_finite() || l2 < 0.0 {
        return Err(Error::BadArgument);
    }
    work(&[p, p, p])?;
    let st = state(state_bytes, 2 + p + p * p)?;
    let mut g: Vec<f64> = st[2..2 + p].to_vec();
    let mut h = vec![0.0f64; p * p];
    for i in 0..p {
        for j in i..p {
            let v = st[2 + p + i * p + j];
            h[i * p + j] = v;
            h[j * p + i] = v;
        }
    }
    let mut penalty = 0.0f64;
    for k in 0..d {
        let wk = f64::from(w[k]);
        g[k] += l2 * wk;
        h[k * p + k] += l2;
        penalty += wk * wk;
    }
    let mut trace = 0.0f64;
    for i in 0..p {
        trace += h[i * p + i];
    }
    let jitter = 1e-10 * trace / p as f64 + 1e-12;
    for i in 0..p {
        h[i * p + i] += jitter;
    }
    let delta = cholesky_solve(&h, &g, p)?;
    let norm = dot(&delta, &delta).sqrt();
    let out = w
        .iter()
        .zip(&delta)
        .map(|(&a, &b)| (f64::from(a) - b) as f32)
        .collect();
    Ok((out, norm, st[1] + 0.5 * l2 * penalty))
}

fn cholesky_solve(h: &[f64], g: &[f64], p: usize) -> Result<Vec<f64>, Error> {
    let mut l = vec![0.0f64; p * p];
    for i in 0..p {
        for j in 0..=i {
            let mut s = h[i * p + j];
            for k in 0..j {
                s -= l[i * p + k] * l[j * p + k];
            }
            if i == j {
                if s <= 0.0 || !s.is_finite() {
                    return Err(Error::Singular);
                }
                l[i * p + i] = s.sqrt();
            } else {
                l[i * p + j] = s / l[j * p + j];
            }
        }
    }
    let mut z = vec![0.0f64; p];
    for i in 0..p {
        let mut s = g[i];
        for k in 0..i {
            s -= l[i * p + k] * z[k];
        }
        z[i] = s / l[i * p + i];
    }
    let mut x = vec![0.0f64; p];
    for i in (0..p).rev() {
        let mut s = z[i];
        for k in i + 1..p {
            s -= l[k * p + i] * x[k];
        }
        x[i] = s / l[i * p + i];
    }
    if x.iter().all(|v| v.is_finite()) {
        Ok(x)
    } else {
        Err(Error::Singular)
    }
}

/// `σ(w · [x, 1])` per row.
pub fn logreg_predict(x: &[f32], d: usize, w: &[f32]) -> Result<Vec<f32>, Error> {
    let n = rows(x.len(), d)?;
    if w.len() != d + 1 {
        return Err(Error::BadShape);
    }
    work(&[n, d + 1])?;
    Ok(x.chunks_exact(d)
        .map(|xr| sigmoid(logit(xr, w)) as f32)
        .collect())
}
