defmodule Ket.Policies.Targets do
  @moduledoc """
  The targets of a policy fit in the space model's units (05 §8.6.1) and the scoring seeds, from ClickHouse:

    * `conditioned`: the mean vector of users over the `lookback_days` before their latest `event` in the space's
      window (`Ket.Behavior.Compute.windowed/4` with the fit's space model; at most #{100_000} users, by hash), every
      dim defined;
    * `cohort`: the centroid of the cohort's members' current vectors (`coh_` id), every dim defined;
    * `manual`: the named dims (model dim names) at the given values, only those dims defined; unknown names are
      listed in `unknown_dims`;
    * `script`: skipped until the `policies.target` hook exists (roadmap #153).

  A target is `%{"key", "kind", "weight", "t" => [D] | nil, "m" => [D], "n" => users, "skipped" => reason | nil}`;
  skipped targets (`no_users`, `no_known_dims`, `cohort_id`, `hook_pending`) have `t: nil` and take no part in
  scoring. Seeds are `[{cluster, mean vector}]`: cluster 0 the population mean, then each cluster's.
  """
  alias Ket.Behavior.Compute

  @max_units 100_000

  @spec compute(map(), Ket.Behavior.Model.t(), Compute.ctx(), keyword()) ::
          {:ok, [map()], [{non_neg_integer(), [float()]}]} | {:error, Ket.Error.t()}
  def compute(definition, model, ctx, opts \\ []) do
    dims = model.stats["dim_names"] || []
    space = uuid(definition["space"], "bsp")
    today = opts[:today] || Date.utc_today()

    with {:ok, seeds} <- seeds(ctx, space, model.model_version, length(dims)),
         {:ok, targets} <- targets(definition["targets"], dims, model, ctx, space, today),
         do: {:ok, targets, seeds}
  end

  defp targets(list, dims, model, ctx, space, today) do
    Enum.reduce_while(list, {:ok, []}, fn t, {:ok, acc} ->
      case target(t, dims, model, ctx, space, today) do
        {:ok, out} -> {:cont, {:ok, acc ++ [Map.merge(base(t), out)]}}
        error -> {:halt, error}
      end
    end)
  end

  defp base(t), do: %{"key" => t["key"], "kind" => t["kind"], "weight" => t["weight"] * 1.0}

  defp skipped(dims, why),
    do: {:ok, %{"t" => nil, "m" => List.duplicate(0.0, length(dims)), "n" => 0, "skipped" => why}}

  defp full(dims, vec, n) when length(vec) == length(dims) and n > 0,
    do:
      {:ok,
       %{"t" => Enum.map(vec, &(&1 * 1.0)), "m" => List.duplicate(1.0, length(dims)), "n" => n}}

  defp full(dims, _vec, _n), do: skipped(dims, "no_users")

  defp target(%{"kind" => "manual", "dims" => named}, dims, _model, _ctx, _space, _today) do
    known = Enum.filter(dims, &Map.has_key?(named, &1))

    if known == [] do
      skipped(dims, "no_known_dims")
    else
      {:ok,
       %{
         "t" => Enum.map(dims, &((named[&1] || 0.0) * 1.0)),
         "m" => Enum.map(dims, &if(Map.has_key?(named, &1), do: 1.0, else: 0.0)),
         "n" => 0,
         "unknown_dims" => Map.keys(named) -- dims
       }}
    end
  end

  defp target(%{"kind" => "cohort", "cohort" => "coh_" <> _ = ref}, dims, model, ctx, space, _) do
    case Ket.ID.decode(ref, "coh") do
      {:ok, bin} ->
        {:ok, coh} = Ecto.UUID.load(bin)

        sql = """
        SELECT avgForEach(arrayMap(v -> toFloat64(v), vec)), count()
        FROM #{ctx.database}.user_behavior_vectors FINAL
        WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND model_version = {mv:UInt32}
          AND user_id IN (
            SELECT user_id FROM #{ctx.database}.cohort_members FINAL
            WHERE env_id = {env:UUID} AND cohort_id = {coh:UUID} AND is_deleted = 0
          )
        """

        params = %{
          "env" => ctx.env_id,
          "space" => space,
          "mv" => model.model_version,
          "coh" => coh
        }

        with {:ok, %{rows: [[vec, n]]}} <- Compute.query(ctx, sql, params), do: full(dims, vec, n)

      _ ->
        skipped(dims, "cohort_id")
    end
  end

  defp target(%{"kind" => "cohort"}, dims, _model, _ctx, _space, _today),
    do: skipped(dims, "cohort_id")

  defp target(%{"kind" => "conditioned"} = t, dims, model, ctx, _space, today) do
    stats = model.stats
    days = get_in(stats, ["definition", "window_days"]) || 28
    lb = t["lookback_days"] || 7
    thi = Date.add(today, 1)
    tlo = Date.add(thi, -days)
    {vecs, params} = Compute.windowed(stats, ctx, "tunits", %{lo: Date.add(tlo, -lb), hi: thi})

    sql = """
    WITH tunits AS (
      SELECT #{ctx.canon_fn}(user_id) AS u, toUInt32(0) AS wk, addDays(max(toDate(ts)), -{tlb:Int32}) AS s,
        max(toDate(ts)) AS e
      FROM #{ctx.database}.events
      WHERE env_id = {env:UUID} AND event = {tev:String} AND toDate(ts) >= {tlo:Date} AND toDate(ts) < {thi:Date}
        AND is_bot = 0
      GROUP BY u
      ORDER BY cityHash64(u), u
      LIMIT #{@max_units}
    ),
    tv AS (#{vecs})
    SELECT avgForEach(vec), count() FROM tv
    """

    params =
      Map.merge(params, %{"tev" => t["event"], "tlo" => tlo, "thi" => thi, "tlb" => lb})

    with {:ok, %{rows: [[vec, n]]}} <- Compute.query(ctx, sql, params), do: full(dims, vec, n)
  end

  # shortcut: script targets wait for the policies.target hook (#153); until then they take no part in scoring
  defp target(%{"kind" => "script"}, dims, _model, _ctx, _space, _today),
    do: skipped(dims, "hook_pending")

  defp seeds(ctx, space, mv, d) do
    sql = """
    SELECT cluster, avgForEach(arrayMap(v -> toFloat64(v), vec)), count()
    FROM #{ctx.database}.user_behavior_vectors FINAL
    WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND model_version = {mv:UInt32}
    GROUP BY cluster
    ORDER BY cluster
    """

    with {:ok, %{rows: rows}} <-
           Compute.query(ctx, sql, %{"env" => ctx.env_id, "space" => space, "mv" => mv}) do
      rows = for [c, vec, n] <- rows, length(vec) == d, n > 0, do: {c, vec, n}
      total = rows |> Enum.map(&elem(&1, 2)) |> Enum.sum()

      global =
        Enum.reduce(rows, List.duplicate(0.0, d), fn {_, vec, n}, acc ->
          Enum.zip_with(acc, vec, &(&1 + &2 * n / total))
        end)

      clusters = for {c, vec, _} <- rows, c > 0, do: {c, vec}
      {:ok, if(rows == [], do: [], else: [{0, global} | clusters])}
    end
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    {:ok, u} = Ecto.UUID.load(bin)
    u
  end
end
