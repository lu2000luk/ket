use super::*;

fn bytes(v: &[f32]) -> Vec<u8> {
    v.iter().flat_map(|x| x.to_le_bytes()).collect()
}

fn state_bytes(v: &[f64]) -> Vec<u8> {
    v.iter().flat_map(|x| x.to_le_bytes()).collect()
}

fn close(a: f64, b: f64, tol: f64) -> bool {
    (a - b).abs() <= tol * (1.0 + a.abs().max(b.abs()))
}

#[test]
fn parse_rejects_bad_input() {
    assert_eq!(f32s(&[0, 0, 0]), Err(Error::BadLength));
    assert_eq!(f32s(&f32::NAN.to_le_bytes()), Err(Error::NonFinite));
    assert_eq!(f32s(&f32::INFINITY.to_le_bytes()), Err(Error::NonFinite));
    assert_eq!(f64s(&[0; 7]), Err(Error::BadLength));
    assert_eq!(f32s(&bytes(&[1.5, -2.0])), Ok(vec![1.5, -2.0]));
}

#[test]
fn affine_scores_and_projects() {
    // two rows of d = 2, two scorers
    let x = [1.0, 2.0, 3.0, 4.0];
    let w = [1.0, 0.0, 0.5, -1.0];
    assert_eq!(
        affine(&x, 2, &w, &[10.0, 0.0], &[]),
        Ok(vec![11.0, -1.5, 13.0, -2.5])
    );
    assert_eq!(
        affine(&x, 2, &w, &[], &[1.0, 2.0]),
        Ok(vec![0.0, 0.0, 2.0, -1.0])
    );
    assert_eq!(affine(&x, 3, &w, &[], &[]), Err(Error::BadShape));
    assert_eq!(affine(&x, 2, &[], &[], &[]), Err(Error::BadShape));
    assert_eq!(affine(&x, 0, &w, &[], &[]), Err(Error::BadShape));
}

#[test]
fn nearest_breaks_ties_low() {
    let c = [0.0, 0.0, 2.0, 0.0];
    let (l, s) = nearest(&[1.0, 0.0, 1.9, 0.0], 2, &c).unwrap();
    assert_eq!(l, vec![0, 1]);
    assert!(close(f64::from(s[0]), 1.0, 1e-6));
}

#[test]
fn seeding_and_pick() {
    let x = [0.0, 1.0, 3.0];
    let (d0, t0) = min_dist(&x, 1, &[], &[0.0]).unwrap();
    assert_eq!(d0, vec![0.0, 1.0, 9.0]);
    assert_eq!(t0, 10.0);
    let (d1, t1) = min_dist(&x, 1, &d0, &[3.0]).unwrap();
    assert_eq!(d1, vec![0.0, 1.0, 0.0]);
    assert_eq!(t1, 1.0);
    assert_eq!(weighted_pick(&d0, 0.5), Ok(1));
    assert_eq!(weighted_pick(&d0, 1.0), Ok(2));
    assert_eq!(weighted_pick(&d0, 10.0), Ok(2));
    assert_eq!(weighted_pick(&[0.0, 0.0], 0.0), Err(Error::BadArgument));
    assert_eq!(weighted_pick(&d0, -1.0), Err(Error::BadArgument));
}

#[test]
fn moments_merge_matches_one_pass() {
    let x: Vec<f32> = (0..40)
        .map(|i| ((i * 7919) % 31) as f32 / 3.0 - 4.0)
        .collect();
    let whole = moments_accumulate(&[], &x, 4).unwrap();
    let a = moments_accumulate(&[], &x[..12], 4).unwrap();
    let b = moments_accumulate(&state_bytes(&a), &x[12..], 4).unwrap();
    for (p, q) in whole.iter().zip(&b) {
        assert!(close(*p, *q, 1e-12), "{p} vs {q}");
    }
    let (mean, cov, n) = moments_finalize(&state_bytes(&b), 4).unwrap();
    assert_eq!(n, 10);
    assert_eq!(mean.len(), 4);
    assert_eq!(cov.len(), 16);
    assert_eq!(cov[1], cov[4]);
    assert_eq!(
        moments_finalize(
            &state_bytes(&moments_accumulate(&[], &x[..4], 4).unwrap()),
            4
        ),
        Err(Error::BadArgument)
    );
}

#[test]
fn power_iteration_finds_diagonal_spectrum() {
    let cov = [4.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 1.0];
    let (v1, l1, c1, _) = power_iterate(&cov, 3, &[], &[], &[1.0, 1.0, 1.0], 500, 1e-12).unwrap();
    assert!(c1);
    assert!(close(l1, 4.0, 1e-6));
    assert!(close(f64::from(v1[0]), 1.0, 1e-5));
    let (v2, l2, _, _) =
        power_iterate(&cov, 3, &v1, &[l1 as f32], &[1.0, 1.0, 1.0], 500, 1e-12).unwrap();
    assert!(close(l2, 2.0, 1e-5));
    assert!(close(f64::from(v2[1]), 1.0, 1e-4));
    assert_eq!(
        power_iterate(&cov, 3, &[], &[], &[0.0; 3], 5, 1e-9),
        Err(Error::BadArgument)
    );
    assert_eq!(
        power_iterate(&cov, 3, &[], &[], &[1.0; 3], 10_000_000, 1e-9),
        Err(Error::TooMuchWork)
    );
}

#[test]
fn lloyd_moves_centroids_to_means() {
    let x = [0.0, 1.0, 10.0, 12.0];
    let st = kmeans_accumulate(&[], &x[..2], 1, &[0.0, 9.0]).unwrap();
    let st = kmeans_accumulate(&state_bytes(&st), &x[2..], 1, &[0.0, 9.0]).unwrap();
    assert_eq!(st, vec![1.0 + 1.0 + 9.0, 2.0, 2.0, 1.0, 22.0]);
    let (c, shift, inertia, empty) = kmeans_finalize(&state_bytes(&st), &[0.0, 9.0], 1).unwrap();
    assert_eq!(c, vec![0.5, 11.0]);
    assert_eq!(shift, 4.0);
    assert_eq!(inertia, 11.0);
    assert_eq!(empty, 0);
    let st = kmeans_accumulate(&[], &x, 1, &[0.0, 100.0]).unwrap();
    let (c, _, _, empty) = kmeans_finalize(&state_bytes(&st), &[0.0, 100.0], 1).unwrap();
    assert_eq!(c[1], 100.0);
    assert_eq!(empty, 1);
}

#[test]
fn logistic_newton_fits_separable_with_penalty() {
    // y = 1 when x > 0, noisy at the boundary
    let x: Vec<f32> = (-20..20).map(|i| i as f32 / 10.0).collect();
    let y: Vec<f32> = x
        .iter()
        .enumerate()
        .map(|(i, &v)| {
            if v > 0.0 || i.is_multiple_of(9) {
                1.0
            } else {
                0.0
            }
        })
        .collect();
    let mut w = vec![0.0f32, 0.0];
    let mut objs = Vec::new();
    for _ in 0..30 {
        let st = logreg_accumulate(&[], &x, 1, &y, &w).unwrap();
        let (nw, step, obj) = logreg_step(&state_bytes(&st), &w, 1, 1.0).unwrap();
        objs.push(obj);
        w = nw;
        if step < 1e-10 {
            break;
        }
    }
    assert!(objs.last() < objs.first());
    assert!(w[0] > 1.0, "slope {w:?}");
    let p = logreg_predict(&[-2.0, 2.0], 1, &w).unwrap();
    assert!(p[0] < 0.2 && p[1] > 0.8);
    assert_eq!(
        logreg_accumulate(&[], &x, 1, &x, &w),
        Err(Error::BadArgument)
    );
}

#[test]
fn singular_newton_system_is_an_error() {
    // an indefinite Hessian (a corrupt state) and no penalty
    let st = vec![0.0, 0.0, 0.0, 0.0, -1.0, 0.0, 0.0, -1.0];
    assert_eq!(
        logreg_step(&state_bytes(&st), &[0.0, 0.0], 1, 0.0),
        Err(Error::Singular)
    );
}

#[test]
fn work_cap_rejects_oversized_calls() {
    let x = vec![0.0f32; 5000 * 10];
    let c = vec![0.0f32; 1000 * 10];
    assert_eq!(nearest(&x, 10, &c).err(), Some(Error::TooMuchWork));
    assert!(nearest(&x[..10], 10, &c).is_ok());
}
