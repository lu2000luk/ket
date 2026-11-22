defmodule Ket.AI.Satisfaction.Learn do
  @moduledoc """
  The learned per-project model and the estimator's evaluation (04 §13.3, §13.4).

  `fit/2`: L2-regularized logistic regression (λ = 1, bias not penalized) by Newton–Raphson (IRLS) over the distinct
  input vectors, so training costs the number of distinct signal patterns, not of messages. Labels are binarised at
  0.5 (`sentiment_score ≥ 0.5` is positive) and weighted (explicit 1.0, judge 0.3).

  `metrics/2` on a holdout: `auc` (Mann–Whitney, ties averaged), `brier`, `ece` (10 equal-width bins), `spearman`
  (explicit vs predicted 1..5 rating), `coverage` (share with confidence ≥ threshold), `negative_precision` (of the
  confident negative flags, the share labelled negative), `n`, `positives`.

  `train/2` (nightly `Jobs.Train`, Op `ai_satisfaction.retrain`): labels of the project's last 90 days; the last 14
  days are the holdout, the older ones train. It trains with ≥ 500 labels and ≥ 50 per class (else the heuristic
  stays) and promotes the new version when its holdout AUC ≥ the current version's − 0.01 and its ECE ≤ 0.05
  (`gate/2`); every version is stored with its metrics and the verdict. `evaluate/2` (nightly `Jobs.Evaluate`, Op
  `ai_satisfaction.evaluate`) scores the version in use on the holdout and appends the result to its history
  (heuristic projects keep theirs in a `kind = 'heuristic'` row, never promoted).

  shortcut: plain Elixir instead of Scholar (04 §13.3 names `Scholar.Linear.LogisticRegression`): ~20 inputs need no
  Nx; switch if the model grows past a linear model.
  """
  import Ecto.Query

  alias Ket.AI.{Satisfaction, SatisfactionModel}
  alias Ket.AI.Satisfaction.Store
  alias Ket.{Error, Repo}

  @lambda 1.0
  @iterations 50
  @min_labels 500
  @min_class 50
  @min_holdout 20
  @train_days 90
  @holdout_days 14
  @history 90

  # --- fitting --------------------------------------------------------------------------------------------------------

  @doc """
  Fits `rows` (`%{inputs, label, weight}`; `inputs` a map of `Satisfaction.input_names/0`) into
  `%{"version", "bias", "weights"}`. Opts: `lambda`, `version`.
  """
  @spec fit([map()], keyword()) :: map()
  def fit(rows, opts \\ []) do
    names = Satisfaction.input_names()
    lambda = Keyword.get(opts, :lambda, @lambda)
    d = length(names) + 1

    # distinct vectors: {x (bias first), positive weight, total weight}
    groups =
      rows
      |> Enum.group_by(fn r -> [1.0 | Enum.map(names, &((r.inputs[&1] || 0) / 1))] end)
      |> Enum.map(fn {x, rs} ->
        {x, Enum.sum(for r <- rs, r.label >= 0.5, do: w(r)) / 1, Enum.sum(Enum.map(rs, &w/1)) / 1}
      end)

    beta = newton(groups, List.duplicate(0.0, d), lambda, @iterations)
    [b | ws] = beta

    %{
      "version" => Keyword.get(opts, :version, "logistic"),
      "bias" => Float.round(b, 6),
      "weights" => names |> Enum.zip(ws) |> Map.new(fn {k, v} -> {k, Float.round(v, 6)} end)
    }
  end

  defp w(r), do: Map.get(r, :weight, 1.0)

  defp newton(_groups, beta, _lambda, 0), do: beta

  defp newton(groups, beta, lambda, left) do
    d = length(beta)
    zero = List.duplicate(0.0, d)
    # the bias is not penalized
    pen = [0.0 | List.duplicate(lambda, d - 1)]

    {g, h} =
      Enum.reduce(groups, {zero, List.duplicate(zero, d)}, fn {x, pos, n}, {g, h} ->
        p = Satisfaction.sigmoid(dot(beta, x))
        r = n * p - pos
        s = n * p * (1 - p)
        g = Enum.zip_with(g, x, &(&1 + r * &2))
        h = Enum.zip_with(h, x, fn row, xi -> Enum.zip_with(row, x, &(&1 + s * xi * &2)) end)
        {g, h}
      end)

    g = Enum.zip_with([g, beta, pen], fn [gi, bi, li] -> gi + li * bi end)

    h =
      for {{row, li}, i} <- Enum.with_index(Enum.zip(h, pen)) do
        List.update_at(row, i, &(&1 + li + 1.0e-9))
      end

    step = solve(h, g)
    beta = Enum.zip_with(beta, step, &(&1 - &2))

    if Enum.all?(step, &(abs(&1) < 1.0e-7)),
      do: beta,
      else: newton(groups, beta, lambda, left - 1)
  end

  defp dot(a, b), do: Enum.zip_reduce(a, b, 0.0, fn x, y, acc -> acc + x * y end)

  @doc false
  # Gaussian elimination with partial pivoting: x with a·x = b (a positive definite here)
  def solve(a, b) do
    n = length(b)

    m =
      a
      |> Enum.zip(b)
      |> Enum.map(fn {row, bi} -> List.to_tuple(row ++ [bi]) end)
      |> List.to_tuple()

    m =
      Enum.reduce(0..(n - 1), m, fn col, m ->
        pivot = Enum.max_by(col..(n - 1), &abs(elem(elem(m, &1), col)))
        m = swap(m, col, pivot)
        prow = elem(m, col)
        pv = elem(prow, col)
        pv = if abs(pv) < 1.0e-12, do: 1.0e-12, else: pv

        eliminate(m, prow, pv, col, n)
      end)

    Enum.reduce((n - 1)..0//-1, %{}, fn r, xs ->
      row = elem(m, r)
      s = Enum.reduce((r + 1)..(n - 1)//1, elem(row, n), fn j, s -> s - elem(row, j) * xs[j] end)
      pv = elem(row, r)
      Map.put(xs, r, s / if(abs(pv) < 1.0e-12, do: 1.0e-12, else: pv))
    end)
    |> then(fn xs -> for i <- 0..(n - 1), do: xs[i] end)
  end

  # subtracts the pivot row `prow` (pivot value `pv` in column `col`) from every row below it
  defp eliminate(m, prow, pv, col, n) do
    Enum.reduce((col + 1)..(n - 1)//1, m, fn r, m ->
      row = elem(m, r)
      f = elem(row, col) / pv
      new = for j <- 0..n, into: [], do: elem(row, j) - f * elem(prow, j)
      put_elem(m, r, List.to_tuple(new))
    end)
  end

  defp swap(m, i, i), do: m
  defp swap(m, i, j), do: m |> put_elem(i, elem(m, j)) |> put_elem(j, elem(m, i))

  # --- metrics --------------------------------------------------------------------------------------------------------

  @doc """
  Holdout metrics of `preds` (`%{score, label, confidence}`; `label` 0..1). `threshold` is the env confidence
  threshold (0.7).
  """
  @spec metrics([map()], number()) :: map()
  def metrics(preds, threshold \\ 0.7) do
    ys = Enum.map(preds, &if(&1.label >= 0.5, do: 1, else: 0))
    ps = Enum.map(preds, & &1.score)
    n = length(preds)
    confident = Enum.filter(preds, &(&1.confidence >= threshold))
    flagged = Enum.filter(confident, &(&1.score < 0.5))

    %{
      "n" => n,
      "positives" => Enum.sum(ys),
      "auc" => round4(auc(ps, ys)),
      "brier" => round4(if n > 0, do: Enum.sum(Enum.zip_with(ps, ys, &((&1 - &2) ** 2))) / n),
      "ece" => round4(ece(ps, ys)),
      "spearman" =>
        round4(
          spearman(
            Enum.map(preds, &Satisfaction.rating(&1.label)),
            Enum.map(ps, &Satisfaction.rating/1)
          )
        ),
      "coverage" => round4(if n > 0, do: length(confident) / n),
      "negative_precision" =>
        round4(
          if flagged != [],
            do: Enum.count(flagged, &(&1.label < 0.5)) / length(flagged)
        )
    }
  end

  defp round4(nil), do: nil
  defp round4(x), do: Float.round(x / 1, 4)

  @doc "AUC-ROC of scores `ps` against 0/1 `ys` (nil without both classes)."
  def auc(ps, ys) do
    pos = Enum.sum(ys)
    neg = length(ys) - pos

    if pos == 0 or neg == 0 do
      nil
    else
      ranks = ranks(ps)

      rank_pos = Enum.zip_reduce(ranks, ys, 0.0, &add_positive_rank/3)

      (rank_pos - pos * (pos + 1) / 2) / (pos * neg)
    end
  end

  defp add_positive_rank(r, y, acc) when y == 1, do: acc + r
  defp add_positive_rank(_r, _y, acc), do: acc

  # 1-based ranks, ties get their average rank
  defp ranks(xs) do
    xs
    |> Enum.with_index()
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.reduce({%{}, 1}, fn chunk, {acc, at} ->
      k = length(chunk)
      avg = at + (k - 1) / 2
      {Enum.reduce(chunk, acc, fn {_, i}, acc -> Map.put(acc, i, avg) end), at + k}
    end)
    |> elem(0)
    |> then(fn m -> for i <- 0..(length(xs) - 1)//1, do: m[i] end)
  end

  defp ece([], _ys), do: nil

  defp ece(ps, ys) do
    n = length(ps)

    Enum.zip(ps, ys)
    |> Enum.group_by(fn {p, _} -> min(trunc(p * 10), 9) end)
    |> Enum.reduce(0.0, fn {_bin, items}, acc ->
      k = length(items)
      mp = Enum.sum(Enum.map(items, &elem(&1, 0))) / k
      my = Enum.sum(Enum.map(items, &elem(&1, 1))) / k
      acc + k / n * abs(mp - my)
    end)
  end

  defp spearman(a, b) when length(a) < 2 or length(a) != length(b), do: nil

  defp spearman(a, b) do
    ra = ranks(a)
    rb = ranks(b)
    n = length(ra)
    ma = Enum.sum(ra) / n
    mb = Enum.sum(rb) / n
    cov = Enum.zip_reduce(ra, rb, 0.0, fn x, y, acc -> acc + (x - ma) * (y - mb) end)
    va = Enum.reduce(ra, 0.0, &(&2 + (&1 - ma) ** 2))
    vb = Enum.reduce(rb, 0.0, &(&2 + (&1 - mb) ** 2))
    if va == 0 or vb == 0, do: nil, else: cov / :math.sqrt(va * vb)
  end

  @doc """
  The promotion gate (§13.4): the candidate's holdout AUC ≥ the current version's − 0.01 and its ECE ≤ 0.05.
  `{:ok, "promoted"}` or `{:error, reason}`.
  """
  @spec gate(map(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def gate(candidate, current) do
    cond do
      candidate["auc"] == nil or candidate["n"] < @min_holdout ->
        {:error, "holdout_too_small"}

      candidate["ece"] > 0.05 ->
        {:error, "ece_above_0.05"}

      current["auc"] != nil and candidate["auc"] < current["auc"] - 0.01 ->
        {:error, "auc_below_current"}

      true ->
        {:ok, "promoted"}
    end
  end

  @doc "Predictions of `model` on labelled rows (`%{features, label}`)."
  @spec predict(map(), [map()]) :: [map()]
  def predict(model, rows) do
    for r <- rows do
      s = Satisfaction.score(model, features(r))
      %{score: s.score, confidence: s.confidence, label: r.label}
    end
  end

  # a judge-labelled row (weight < 1) has its label as the judge input: drop it so neither training nor the gate
  # learns the label from itself (04 §13.3 excludes label features from the inputs)
  defp features(%{weight: w, features: f}) when w < 1.0, do: Map.put(f, "judge", 0)
  defp features(%{features: f}), do: f

  # --- per project ----------------------------------------------------------------------------------------------------

  @doc ~s[The promoted model of `project_id` (`%{"version", "bias", "weights"}`), else `heuristic-1`.]
  @spec current(String.t() | nil) :: map()
  def current(nil), do: Satisfaction.heuristic()

  def current(project_id) do
    case promoted(project_id) do
      %SatisfactionModel{} = m -> model(m)
      nil -> Satisfaction.heuristic()
    end
  end

  defp promoted(project_id),
    do:
      Repo.one(
        from m in SatisfactionModel,
          where: m.project_id == ^project_id and m.promoted == true,
          order_by: [desc: m.inserted_at],
          limit: 1
      )

  defp model(%SatisfactionModel{id: id, coefficients: c}),
    do: %{"version" => id, "bias" => c["bias"] || 0.0, "weights" => c["weights"] || %{}}

  @doc """
  Trains a candidate for `project_id` from its labelled estimates and promotes it through the gate. Opts: `now`
  (DateTime), `threshold`, `conn`/`database` (Store). Returns `{:ok, %{status, model, metrics, current_metrics,
  labels}}`: `status` `promoted`, `not_promoted` (`reason` set) or `too_few_labels`.
  """
  @spec train(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def train(project_id, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    thr = Keyword.get(opts, :threshold, 0.7)

    with {:ok, rows} <- Store.labelled(project_id, DateTime.add(now, -@train_days, :day), opts) do
      {train, holdout} = split(rows, DateTime.add(now, -@holdout_days, :day))
      counts = class_counts(train)

      if length(train) < @min_labels or counts.pos < @min_class or counts.neg < @min_class do
        {:ok,
         %{
           status: "too_few_labels",
           reason: "needs #{@min_labels} training labels with #{@min_class} per class",
           labels: Map.put(counts, :holdout, length(holdout)),
           model: nil,
           metrics: nil,
           current_metrics: nil
         }}
      else
        candidate =
          fit(
            Enum.map(
              train,
              &%{inputs: Satisfaction.inputs(features(&1)), label: &1.label, weight: &1.weight}
            )
          )

        cur = current(project_id)
        cand_m = metrics(predict(candidate, holdout), thr)
        cur_m = metrics(predict(cur, holdout), thr)
        verdict = gate(cand_m, cur_m)
        store(project_id, candidate, cand_m, cur, cur_m, verdict, counts, now)
      end
    end
  end

  defp store(project_id, candidate, cand_m, cur, cur_m, verdict, counts, now) do
    {promote?, reason} =
      case verdict do
        {:ok, r} -> {true, r}
        {:error, r} -> {false, r}
      end

    metrics =
      Map.merge(cand_m, %{
        "gate" => reason,
        "compared_to" => cur["version"],
        "compared_metrics" => cur_m,
        "train_labels" => counts.pos + counts.neg,
        "history" => [Map.put(cand_m, "at", DateTime.to_iso8601(now))]
      })

    Repo.transact_write(fn ->
      if promote?,
        do:
          Repo.update_all(
            from(m in SatisfactionModel,
              where: m.project_id == ^project_id and m.promoted == true
            ),
            set: [promoted: false]
          )

      Repo.insert!(%SatisfactionModel{
        project_id: project_id,
        kind: "logistic",
        coefficients: Map.take(candidate, ["bias", "weights"]),
        metrics: metrics,
        promoted: promote?,
        inserted_at: now
      })
      |> then(&{:ok, &1})
    end)
    |> case do
      {:ok, row} ->
        {:ok,
         %{
           status: if(promote?, do: "promoted", else: "not_promoted"),
           reason: if(promote?, do: nil, else: reason),
           model: row,
           metrics: cand_m,
           current_metrics: cur_m,
           labels: Map.put(counts, :holdout, cand_m["n"])
         }}

      {:error, _} = e ->
        e
    end
  end

  @doc """
  Evaluates the version `project_id` uses on its holdout (last 14 days of labels) and appends the metrics to that
  version's history (a heuristic project's history lives in a `heuristic` row). Returns `{:ok, %{version, metrics}}`.
  """
  @spec evaluate(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def evaluate(project_id, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    thr = Keyword.get(opts, :threshold, 0.7)

    with {:ok, rows} <- Store.labelled(project_id, DateTime.add(now, -@holdout_days, :day), opts) do
      cur = current(project_id)
      m = metrics(predict(cur, rows), thr)
      entry = Map.put(m, "at", DateTime.to_iso8601(now))

      row =
        case promoted(project_id) do
          %SatisfactionModel{} = r -> r
          nil -> heuristic_row(project_id, now)
        end

      history = Enum.take([entry | List.wrap(row.metrics["history"])], @history)

      {:ok, _} =
        row
        |> Ecto.Changeset.change(
          metrics: Map.merge(row.metrics, %{"history" => history, "last" => m})
        )
        |> Repo.update()

      {:ok, %{version: cur["version"], metrics: m}}
    end
  end

  defp heuristic_row(project_id, now) do
    case Repo.one(
           from m in SatisfactionModel,
             where: m.project_id == ^project_id and m.kind == "heuristic",
             limit: 1
         ) do
      %SatisfactionModel{} = r ->
        r

      nil ->
        h = Satisfaction.heuristic()

        Repo.insert!(%SatisfactionModel{
          project_id: project_id,
          kind: "heuristic",
          coefficients: Map.take(h, ["version", "bias", "weights"]),
          metrics: %{},
          promoted: false,
          inserted_at: now
        })
    end
  end

  @doc "The project's model versions, newest first (at most `limit`)."
  @spec versions(String.t(), pos_integer()) :: [SatisfactionModel.t()]
  def versions(project_id, limit \\ 10),
    do:
      Repo.all(
        from m in SatisfactionModel,
          where: m.project_id == ^project_id,
          order_by: [desc: m.inserted_at, desc: m.id],
          limit: ^limit
      )

  @doc false
  # time-based split: rows before `cut` train, the rest is the holdout
  def split(rows, cut), do: Enum.split_with(rows, &(DateTime.compare(&1.msg_ts, cut) == :lt))

  defp class_counts(rows) do
    pos = Enum.count(rows, &(&1.label >= 0.5))
    %{pos: pos, neg: length(rows) - pos}
  end
end
