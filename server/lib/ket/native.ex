defmodule Ket.Native do
  @moduledoc """
  The `ket_native` Rust NIF (native/ket_native, 01 §11.4, R-17): numeric kernels and, once measured hot (#149),
  offloaded pure functions. Owning contexts call it only through their wrappers (`Ket.Behavior.Kernels`), which
  pick the scheduler, chunk the rows so one call is ≤ 100 ms and loop between calls.

  Matrices are packed little-endian `f32` binaries in row-major order, accumulator states packed `f64` (an empty
  binary starts a fresh one), labels packed `u32`. Every function answers `{:ok, ...}` or `{:error, reason}` with
  `reason` in `:bad_length | :bad_shape | :non_finite | :too_much_work | :bad_argument | :singular`. A call
  above `max_work/0` multiply-adds answers `:too_much_work`. Each row kernel has a `_dirty` twin on a dirty CPU
  scheduler; the plain one is for work ≤ 1 ms.

  Added (#163): `pdf_text/3` extracts the text of a PDF's first pages (lopdf) on a dirty CPU scheduler for the AI
  `file-parser` plugin (`Ket.AI.Plugins.FileParser`); `reason` is then `:bad_pdf`.
  """
  use Boundary, deps: [], exports: []
  use Rustler, otp_app: :ket, crate: "ket_native"

  @doc "The multiply-add cap of one call (`MAX_WORK` in the crate)."
  def max_work, do: 25_000_000

  @doc "The widest row the kernels take (`MAX_DIM`)."
  def max_dim, do: 4096

  # {:ok, scores}: b[j] + Σ_k (x[i,k] − center[k]) · w[j,k]; b and center may be <<>>
  def affine(_x, _d, _w, _b, _center), do: nif()
  def affine_dirty(_x, _d, _w, _b, _center), do: nif()
  # {:ok, labels_u32, sq_distances}
  def nearest(_x, _d, _centroids), do: nif()
  def nearest_dirty(_x, _d, _centroids), do: nif()
  # {:ok, min(prev, ‖x − center‖²), f64 sum}; prev <<>> for the first center
  def min_dist(_x, _d, _prev, _center), do: nif()
  def min_dist_dirty(_x, _d, _prev, _center), do: nif()
  # {:ok, index} of the first positive weight whose running sum exceeds target (a float)
  def weighted_pick(_weights, _target), do: nif()
  def weighted_pick_dirty(_weights, _target), do: nif()
  # {:ok, state} with state [n, mean(d), M2(d×d)]
  def moments_accumulate(_state, _x, _d), do: nif()
  def moments_accumulate_dirty(_state, _x, _d), do: nif()
  # {:ok, mean, covariance, n}
  def moments_finalize(_state, _d), do: nif()
  # {:ok, v, lambda, converged, steps}
  def power_iterate(_cov, _d, _prev, _vals, _v0, _iters, _tol), do: nif()
  def power_iterate_dirty(_cov, _d, _prev, _vals, _v0, _iters, _tol), do: nif()
  # {:ok, state} with state [inertia, counts(k), sums(k×d)]
  def kmeans_accumulate(_state, _x, _d, _centroids), do: nif()
  def kmeans_accumulate_dirty(_state, _x, _d, _centroids), do: nif()
  # {:ok, centroids, max_sq_shift, inertia, empty}
  def kmeans_finalize(_state, _centroids, _d), do: nif()
  # {:ok, state} with state [n, loss, grad(d+1), H((d+1)²)]; w has the intercept last
  def logreg_accumulate(_state, _x, _d, _y, _w), do: nif()
  def logreg_accumulate_dirty(_state, _x, _d, _y, _w), do: nif()
  # {:ok, w_next, step_norm, objective_at_w}
  def logreg_step(_state, _w, _d, _l2), do: nif()
  # {:ok, probabilities}
  def logreg_predict(_x, _d, _w), do: nif()
  def logreg_predict_dirty(_x, _d, _w), do: nif()

  # {:ok, text, pages, pages_read, truncated} | {:error, :bad_pdf}; dirty CPU (AI file-parser plugin, 04 §25.2)
  def pdf_text(_pdf, _max_pages, _max_bytes), do: nif()

  defp nif, do: :erlang.nif_error(:nif_not_loaded)
end
