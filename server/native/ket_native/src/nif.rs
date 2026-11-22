//! `Ket.Native`: the kernels as NIFs (01 §11.4). Matrices travel as packed little-endian `f32`
//! binaries, accumulator states as packed `f64`, labels as packed `u32`; every call answers
//! `{:ok, ...}` or `{:error, reason}`. Row kernels come in a normal-scheduler variant (the wrapper
//! uses it only for work ≤ 1 ms) and a `_dirty` one on a dirty CPU scheduler.

use crate::{
    Error, affine, f32s, kmeans_accumulate, kmeans_finalize, logreg_accumulate, logreg_predict,
    logreg_step, min_dist, moments_accumulate, moments_finalize, nearest, power_iterate,
    weighted_pick,
};
use rustler::types::tuple::make_tuple;
use rustler::{Binary, Encoder, Env, NewBinary, Term};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        bad_length,
        bad_shape,
        non_finite,
        too_much_work,
        bad_argument,
        singular,
        bad_pdf,
    }
}

fn packed<'a, const N: usize>(env: Env<'a>, n: usize, f: impl Fn(usize) -> [u8; N]) -> Term<'a> {
    let mut bin = NewBinary::new(env, n * N);
    for (i, dst) in bin
        .as_mut_slice()
        .as_chunks_mut::<N>()
        .0
        .iter_mut()
        .enumerate()
    {
        *dst = f(i);
    }
    bin.into()
}

fn f32_bin<'a>(env: Env<'a>, v: &[f32]) -> Term<'a> {
    packed(env, v.len(), |i| {
        v.get(i).copied().unwrap_or(0.0).to_le_bytes()
    })
}

fn f64_bin<'a>(env: Env<'a>, v: &[f64]) -> Term<'a> {
    packed(env, v.len(), |i| {
        v.get(i).copied().unwrap_or(0.0).to_le_bytes()
    })
}

fn u32_bin<'a>(env: Env<'a>, v: &[u32]) -> Term<'a> {
    packed(env, v.len(), |i| {
        v.get(i).copied().unwrap_or(0).to_le_bytes()
    })
}

fn reply<'a, T>(env: Env<'a>, r: Result<T, Error>, f: impl FnOnce(T) -> Vec<Term<'a>>) -> Term<'a> {
    match r {
        Ok(v) => {
            let mut items = vec![atoms::ok().encode(env)];
            items.extend(f(v));
            make_tuple(env, &items)
        }
        Err(e) => {
            let reason = match e {
                Error::BadLength => atoms::bad_length(),
                Error::BadShape => atoms::bad_shape(),
                Error::NonFinite => atoms::non_finite(),
                Error::TooMuchWork => atoms::too_much_work(),
                Error::BadArgument => atoms::bad_argument(),
                Error::Singular => atoms::singular(),
            };
            make_tuple(env, &[atoms::error().encode(env), reason.encode(env)])
        }
    }
}

// --- affine (batch scoring, projection) ---

fn affine_run(x: &[u8], d: usize, w: &[u8], b: &[u8], c: &[u8]) -> Result<Vec<f32>, Error> {
    affine(&f32s(x)?, d, &f32s(w)?, &f32s(b)?, &f32s(c)?)
}

fn affine_term<'a>(env: Env<'a>, x: &[u8], d: usize, w: &[u8], b: &[u8], c: &[u8]) -> Term<'a> {
    reply(env, affine_run(x, d, w, b, c), |v| vec![f32_bin(env, &v)])
}

#[rustler::nif(name = "affine")]
fn affine_nif<'a>(env: Env<'a>, x: Binary, d: usize, w: Binary, b: Binary, c: Binary) -> Term<'a> {
    affine_term(env, &x, d, &w, &b, &c)
}

#[rustler::nif(name = "affine_dirty", schedule = "DirtyCpu")]
fn affine_dirty_nif<'a>(
    env: Env<'a>,
    x: Binary,
    d: usize,
    w: Binary,
    b: Binary,
    c: Binary,
) -> Term<'a> {
    affine_term(env, &x, d, &w, &b, &c)
}

// --- nearest centroid ---

fn nearest_run(x: &[u8], d: usize, c: &[u8]) -> Result<(Vec<u32>, Vec<f32>), Error> {
    nearest(&f32s(x)?, d, &f32s(c)?)
}

fn nearest_term<'a>(env: Env<'a>, x: &[u8], d: usize, c: &[u8]) -> Term<'a> {
    reply(env, nearest_run(x, d, c), |(l, s)| {
        vec![u32_bin(env, &l), f32_bin(env, &s)]
    })
}

#[rustler::nif(name = "nearest")]
fn nearest_nif<'a>(env: Env<'a>, x: Binary, d: usize, c: Binary) -> Term<'a> {
    nearest_term(env, &x, d, &c)
}

#[rustler::nif(name = "nearest_dirty", schedule = "DirtyCpu")]
fn nearest_dirty_nif<'a>(env: Env<'a>, x: Binary, d: usize, c: Binary) -> Term<'a> {
    nearest_term(env, &x, d, &c)
}

// --- k-means++ seeding ---

fn min_dist_run(x: &[u8], d: usize, prev: &[u8], c: &[u8]) -> Result<(Vec<f32>, f64), Error> {
    min_dist(&f32s(x)?, d, &f32s(prev)?, &f32s(c)?)
}

fn min_dist_term<'a>(env: Env<'a>, x: &[u8], d: usize, prev: &[u8], c: &[u8]) -> Term<'a> {
    reply(env, min_dist_run(x, d, prev, c), |(v, t)| {
        vec![f32_bin(env, &v), t.encode(env)]
    })
}

#[rustler::nif(name = "min_dist")]
fn min_dist_nif<'a>(env: Env<'a>, x: Binary, d: usize, prev: Binary, c: Binary) -> Term<'a> {
    min_dist_term(env, &x, d, &prev, &c)
}

#[rustler::nif(name = "min_dist_dirty", schedule = "DirtyCpu")]
fn min_dist_dirty_nif<'a>(env: Env<'a>, x: Binary, d: usize, prev: Binary, c: Binary) -> Term<'a> {
    min_dist_term(env, &x, d, &prev, &c)
}

fn pick_run(w: &[u8], target: f64) -> Result<usize, Error> {
    weighted_pick(&f32s(w)?, target)
}

#[rustler::nif(name = "weighted_pick")]
fn weighted_pick_nif<'a>(env: Env<'a>, w: Binary, target: f64) -> Term<'a> {
    reply(env, pick_run(&w, target), |i| vec![i.encode(env)])
}

#[rustler::nif(name = "weighted_pick_dirty", schedule = "DirtyCpu")]
fn weighted_pick_dirty_nif<'a>(env: Env<'a>, w: Binary, target: f64) -> Term<'a> {
    reply(env, pick_run(&w, target), |i| vec![i.encode(env)])
}

// --- moments (PCA covariance) ---

fn moments_run(st: &[u8], x: &[u8], d: usize) -> Result<Vec<f64>, Error> {
    moments_accumulate(st, &f32s(x)?, d)
}

#[rustler::nif(name = "moments_accumulate")]
fn moments_accumulate_nif<'a>(env: Env<'a>, st: Binary, x: Binary, d: usize) -> Term<'a> {
    reply(env, moments_run(&st, &x, d), |s| vec![f64_bin(env, &s)])
}

#[rustler::nif(name = "moments_accumulate_dirty", schedule = "DirtyCpu")]
fn moments_accumulate_dirty_nif<'a>(env: Env<'a>, st: Binary, x: Binary, d: usize) -> Term<'a> {
    reply(env, moments_run(&st, &x, d), |s| vec![f64_bin(env, &s)])
}

#[rustler::nif(name = "moments_finalize", schedule = "DirtyCpu")]
fn moments_finalize_nif<'a>(env: Env<'a>, st: Binary, d: usize) -> Term<'a> {
    reply(env, moments_finalize(&st, d), |(m, c, n)| {
        vec![f32_bin(env, &m), f32_bin(env, &c), n.encode(env)]
    })
}

// --- power iteration (PCA components) ---

fn power_run(
    cov: &[u8],
    d: usize,
    prev: &[u8],
    vals: &[u8],
    v0: &[u8],
    iters: usize,
    tol: f64,
) -> Result<(Vec<f32>, f64, bool, usize), Error> {
    power_iterate(
        &f32s(cov)?,
        d,
        &f32s(prev)?,
        &f32s(vals)?,
        &f32s(v0)?,
        iters,
        tol,
    )
}

#[allow(clippy::too_many_arguments)]
fn power_term<'a>(
    env: Env<'a>,
    cov: &[u8],
    d: usize,
    prev: &[u8],
    vals: &[u8],
    v0: &[u8],
    iters: usize,
    tol: f64,
) -> Term<'a> {
    reply(
        env,
        power_run(cov, d, prev, vals, v0, iters, tol),
        |(v, l, c, s)| {
            vec![
                f32_bin(env, &v),
                l.encode(env),
                c.encode(env),
                s.encode(env),
            ]
        },
    )
}

#[rustler::nif(name = "power_iterate")]
#[allow(clippy::too_many_arguments)]
fn power_iterate_nif<'a>(
    env: Env<'a>,
    cov: Binary,
    d: usize,
    prev: Binary,
    vals: Binary,
    v0: Binary,
    iters: usize,
    tol: f64,
) -> Term<'a> {
    power_term(env, &cov, d, &prev, &vals, &v0, iters, tol)
}

#[rustler::nif(name = "power_iterate_dirty", schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn power_iterate_dirty_nif<'a>(
    env: Env<'a>,
    cov: Binary,
    d: usize,
    prev: Binary,
    vals: Binary,
    v0: Binary,
    iters: usize,
    tol: f64,
) -> Term<'a> {
    power_term(env, &cov, d, &prev, &vals, &v0, iters, tol)
}

// --- Lloyd iterations ---

fn kmeans_run(st: &[u8], x: &[u8], d: usize, c: &[u8]) -> Result<Vec<f64>, Error> {
    kmeans_accumulate(st, &f32s(x)?, d, &f32s(c)?)
}

#[rustler::nif(name = "kmeans_accumulate")]
fn kmeans_accumulate_nif<'a>(env: Env<'a>, st: Binary, x: Binary, d: usize, c: Binary) -> Term<'a> {
    reply(env, kmeans_run(&st, &x, d, &c), |s| vec![f64_bin(env, &s)])
}

#[rustler::nif(name = "kmeans_accumulate_dirty", schedule = "DirtyCpu")]
fn kmeans_accumulate_dirty_nif<'a>(
    env: Env<'a>,
    st: Binary,
    x: Binary,
    d: usize,
    c: Binary,
) -> Term<'a> {
    reply(env, kmeans_run(&st, &x, d, &c), |s| vec![f64_bin(env, &s)])
}

fn kmeans_finalize_run(
    st: &[u8],
    c: &[u8],
    d: usize,
) -> Result<(Vec<f32>, f64, f64, usize), Error> {
    kmeans_finalize(st, &f32s(c)?, d)
}

#[rustler::nif(name = "kmeans_finalize", schedule = "DirtyCpu")]
fn kmeans_finalize_nif<'a>(env: Env<'a>, st: Binary, c: Binary, d: usize) -> Term<'a> {
    reply(env, kmeans_finalize_run(&st, &c, d), |(c, s, i, e)| {
        vec![
            f32_bin(env, &c),
            s.encode(env),
            i.encode(env),
            e.encode(env),
        ]
    })
}

// --- L2 logistic regression (propensity models, 05 §8.6.3) ---

fn logreg_run(st: &[u8], x: &[u8], d: usize, y: &[u8], w: &[u8]) -> Result<Vec<f64>, Error> {
    logreg_accumulate(st, &f32s(x)?, d, &f32s(y)?, &f32s(w)?)
}

#[rustler::nif(name = "logreg_accumulate")]
fn logreg_accumulate_nif<'a>(
    env: Env<'a>,
    st: Binary,
    x: Binary,
    d: usize,
    y: Binary,
    w: Binary,
) -> Term<'a> {
    reply(env, logreg_run(&st, &x, d, &y, &w), |s| {
        vec![f64_bin(env, &s)]
    })
}

#[rustler::nif(name = "logreg_accumulate_dirty", schedule = "DirtyCpu")]
fn logreg_accumulate_dirty_nif<'a>(
    env: Env<'a>,
    st: Binary,
    x: Binary,
    d: usize,
    y: Binary,
    w: Binary,
) -> Term<'a> {
    reply(env, logreg_run(&st, &x, d, &y, &w), |s| {
        vec![f64_bin(env, &s)]
    })
}

fn logreg_step_run(st: &[u8], w: &[u8], d: usize, l2: f64) -> Result<(Vec<f32>, f64, f64), Error> {
    logreg_step(st, &f32s(w)?, d, l2)
}

#[rustler::nif(name = "logreg_step", schedule = "DirtyCpu")]
fn logreg_step_nif<'a>(env: Env<'a>, st: Binary, w: Binary, d: usize, l2: f64) -> Term<'a> {
    reply(env, logreg_step_run(&st, &w, d, l2), |(w, n, o)| {
        vec![f32_bin(env, &w), n.encode(env), o.encode(env)]
    })
}

fn predict_run(x: &[u8], d: usize, w: &[u8]) -> Result<Vec<f32>, Error> {
    logreg_predict(&f32s(x)?, d, &f32s(w)?)
}

#[rustler::nif(name = "logreg_predict")]
fn logreg_predict_nif<'a>(env: Env<'a>, x: Binary, d: usize, w: Binary) -> Term<'a> {
    reply(env, predict_run(&x, d, &w), |p| vec![f32_bin(env, &p)])
}

#[rustler::nif(name = "logreg_predict_dirty", schedule = "DirtyCpu")]
fn logreg_predict_dirty_nif<'a>(env: Env<'a>, x: Binary, d: usize, w: Binary) -> Term<'a> {
    reply(env, predict_run(&x, d, &w), |p| vec![f32_bin(env, &p)])
}

// --- pdf_text (AI file-parser plugin, 04 §25.2) ---

#[rustler::nif(name = "pdf_text", schedule = "DirtyCpu")]
fn pdf_text_nif<'a>(env: Env<'a>, pdf: Binary, max_pages: u32, max_bytes: usize) -> Term<'a> {
    match crate::pdf::pdf_text(&pdf, max_pages, max_bytes) {
        Ok(p) => make_tuple(
            env,
            &[
                atoms::ok().encode(env),
                p.text.encode(env),
                p.pages.encode(env),
                p.read.encode(env),
                p.truncated.encode(env),
            ],
        ),
        Err(crate::pdf::PdfError::BadPdf) => {
            make_tuple(env, &[atoms::error().encode(env), atoms::bad_pdf().encode(env)])
        }
    }
}

rustler::init!("Elixir.Ket.Native");
