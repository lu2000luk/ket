# ket_native

Rust NIF (rustler) for `Ket.Native` (docs/plan/01-architecture.md §11.4, R-17): numeric kernels written in Rust from
the start, and later the measured-hot pure functions that pass the offload rule (#149). `mix compile` builds it, in
the Docker image and through `scripts/dmix` on Windows. `ket_wire` keeps the wire codec and its own audited
dependency set; nothing here may widen it.

Callers never use `Ket.Native` directly: owning contexts wrap it (`Ket.Behavior.Kernels`), chunk the rows so one
call does at most `MAX_WORK` (25M) multiply-adds (≤ 100 ms), pick the normal scheduler only for work ≤ 1 ms, and loop
between calls. Matrices are packed little-endian `f32`, accumulator states packed `f64`, labels packed `u32`.

Kernels (`src/lib.rs`, pure; `src/nif.rs`, terms):

| Kernel | Use |
|---|---|
| `affine` | batch linear scoring `b + (x − center) · Wᵀ` (policy scorers, 05 §8.6.2) and PCA projection |
| `nearest` | nearest centroid and squared distance (cluster assignment) |
| `min_dist`, `weighted_pick` | k-means++ D² seeding steps |
| `kmeans_accumulate`, `kmeans_finalize` | Lloyd iterations |
| `moments_accumulate`, `moments_finalize` | mean and covariance with a pairwise (Chan) merge across chunks |
| `power_iterate` | PCA: power iteration with deflation on the D × D covariance |
| `logreg_accumulate`, `logreg_step`, `logreg_predict` | L2 logistic regression by Newton steps (propensity, 05 §8.6.3) |
| `pdf_text` (`src/pdf.rs`) | text of a PDF's first pages, capped, on lopdf (MIT): the AI `file-parser` plugin's `pdf-text` engine (04 §25.2) |

Rules (same as `ket_wire`): `#![forbid(unsafe_code)]`, `panic = "unwind"`, no `unwrap`/`expect`/`panic!` outside
tests, `cargo deny` (`deny.toml`), `cargo audit`, `clippy -D warnings`, a fuzz target over every input parser
(`kernels`, `pdf_text`). The
Elixir oracle `server/test/support/behavior_kernels_oracle.ex` mirrors every kernel; `server/test/ket/behavior/
kernels_test.exs` compares them on StreamData properties.

Checks, run from this directory (on Windows inside the `ket-dev` image that `scripts/dmix` uses):

```sh
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test && cargo audit && cargo deny check
# fuzz: cargo-fuzz 0.13.2; RUSTC_BOOTSTRAP=1 lets the pinned stable toolchain take -Z flags
mkdir -p fuzz/corpus/kernels && RUSTC_BOOTSTRAP=1 cargo fuzz run kernels fuzz/corpus/kernels fuzz/seeds -- -max_total_time=300
```
