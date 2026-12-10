defmodule Ket.Obs.ProductMetrics do
  @moduledoc """
  Product data as metrics (21 §5.4, R-40): admin-chosen metrics over the env's analytics data (`product_metrics`,
  `pdm_`; the sources are `Ket.Obs.ProductMetrics.Sources`), exported by a Prometheus scrape (`GET /obs/v1/metrics`,
  `Ket.Obs.ProductMetrics.Exposition`), by OTLP push to `otlp` installs whose signals include `ket_product_metrics`
  and, with `store`, as `otel_metrics` points of `service_name = 'ket.product'`.

  Computation (`tick/2`, the every-minute job `Ket.Obs.Jobs.ProductMetrics`): each enabled metric whose interval
  has passed runs one bounded statement on the analytics backend over
    * counters and histograms: the time since its last computation (≤ 1 day), added to the cumulative state, so
      counters are cumulative from `reset_at` (creation or the last definition change, exposed as `_created`);
    * gauges: the trailing `window_s` (default the interval).
  The cardinality guard (`guard/4`) keeps the top `max_series` label sets by the last interval's value and folds
  the rest into one `__other__` series (counters, histograms and additive gauges sum; ratio gauges average); the
  folded series are counted in `dropped_total`. The guarded state is the cache: it lives on the metric row, so a
  scrape on any node reads it from the app DB and never queries the backend. Label keys not chosen never leave.

  Limits: ≤ 200 metrics per env, `max_series` ≤ 50 000, `interval_s` 15..3600, and the env cap
  (`obs_api.product_series`, default 20 000): enabling a metric whose estimate (`estimate/1`: 1 label set without
  labels, else `max_series + 1`) would cross it is refused, and `product_metrics.preview` shows the numbers.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.{Error, Repo}
  alias Ket.Insights.Saved
  alias Ket.Integrations.Kinds.Otlp
  alias Ket.Obs.{ProductMetric, Settings}
  alias Ket.Obs.ProductMetrics.Sources
  alias Ket.Otel.Export

  @name ~r/\A[a-z][a-z0-9_]{0,99}\z/
  @reserved_suffixes ~w(_total _created _bucket _count _sum _info)
  @max_metrics 200
  @max_series 50_000
  @other "__other__"
  @masked "[masked]"
  @day_ms 86_400_000
  @fields ~w(name source measure kind params labels interval_s max_series store enabled description)a
  @definition ~w(source measure kind params labels)a

  @doc "The value of a folded label."
  def other, do: @other

  # --- CRUD -------------------------------------------------------------------------------------------------------

  @doc "A page of the env's metrics, by name (`limit`/`after`)."
  @spec list(String.t(), keyword()) ::
          {:ok, {[ProductMetric.t()], String.t() | nil}} | {:error, term()}
  def list(env_id, opts) do
    from(m in ProductMetric, where: m.env_id == ^env_id)
    |> Repo.Page.query([asc: :name], opts[:limit], opts[:after])
  end

  @doc "One metric of the env, by `pdm_` id or name, or `not_found`."
  @spec fetch(String.t(), String.t()) :: {:ok, ProductMetric.t()} | {:error, Error.t()}
  def fetch(env_id, id_or_name) do
    q =
      case Ket.ID.decode(id_or_name, "pdm") do
        {:ok, _} -> from(m in ProductMetric, where: m.env_id == ^env_id and m.id == ^id_or_name)
        _ -> from(m in ProductMetric, where: m.env_id == ^env_id and m.name == ^id_or_name)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "product metric not found")}
      m -> {:ok, m}
    end
  end

  @doc "Creates a metric in `target` (`%{env_id, env}`)."
  @spec create(map(), map(), String.t() | nil) :: {:ok, ProductMetric.t()} | {:error, Error.t()}
  def create(target, params, created_by) do
    env_id = target.env_id
    count = Repo.aggregate(from(m in ProductMetric, where: m.env_id == ^env_id), :count)

    with :ok <-
           if(count < @max_metrics,
             do: :ok,
             else: invalid("at most #{@max_metrics} metrics per environment")
           ),
         {:ok, attrs} <- validate(stringify(params)),
         :ok <- unique_name(env_id, attrs.name, nil),
         :ok <- cap(target, attrs, nil) do
      now = DateTime.utc_now()

      {:ok,
       Repo.insert!(
         struct(
           ProductMetric,
           Map.merge(attrs, %{env_id: env_id, created_by: created_by, reset_at: now})
         )
       )}
    end
  end

  @doc """
  Changes the given fields (the result is validated whole). A change of `source`, `measure`, `kind`, `params` or
  `labels` resets the metric: its state is cleared and `reset_at` (`_created`) is now.
  """
  @spec update(map(), String.t(), map()) :: {:ok, ProductMetric.t(), map()} | {:error, Error.t()}
  def update(target, id, params) do
    with {:ok, m} <- fetch(target.env_id, id),
         {:ok, attrs} <- validate(merged(m, stringify(params))),
         :ok <- unique_name(target.env_id, attrs.name, m.id),
         :ok <- cap(target, attrs, m.id) do
      changes = for {k, v} <- attrs, Map.get(m, k) != v, into: %{}, do: {k, v}

      reset =
        if Enum.any?(@definition, &Map.has_key?(changes, &1)),
          do: %{
            state: %{},
            reset_at: DateTime.utc_now(),
            computed_at: nil,
            series_count: 0,
            dropped_total: 0,
            last_error: nil
          },
          else: %{}

      m = m |> Ecto.Changeset.change(Map.merge(changes, reset)) |> Repo.update!()
      {:ok, m, changes}
    end
  end

  @doc "Deletes a metric."
  @spec delete(String.t(), String.t()) :: {:ok, ProductMetric.t()} | {:error, Error.t()}
  def delete(env_id, id) do
    with {:ok, m} <- fetch(env_id, id) do
      Repo.delete!(m)
      {:ok, m}
    end
  end

  # the kind follows the measure: a new source or measure without a kind takes the new measure's
  defp merged(m, given) do
    view = for f <- @fields, into: %{}, do: {Atom.to_string(f), Map.get(m, f)}
    merged = Map.merge(view, given)
    if Map.has_key?(given, "kind"), do: merged, else: Map.delete(merged, "kind")
  end

  defp stringify(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)

  @doc """
  Validates a definition (string keys): `{:ok, attrs}` with every field (defaults filled) or `invalid_input`.
  """
  @spec validate(map()) :: {:ok, map()} | {:error, Error.t()}
  def validate(p) do
    with {:ok, name} <- name(p["name"]),
         {:ok, s} <-
           Sources.validate(
             p["source"] || "",
             p["measure"] || "",
             p["kind"],
             p["labels"] || [],
             p["params"] || %{}
           )
           |> wrap(),
         {:ok, interval} <- int(p["interval_s"], 60, 15, 3600, "interval_s"),
         {:ok, max_series} <- int(p["max_series"], 1000, 1, @max_series, "max_series"),
         {:ok, store} <- bool(p["store"], true, "store"),
         {:ok, enabled} <- bool(p["enabled"], true, "enabled"),
         {:ok, desc} <- description(p["description"]) do
      {:ok,
       %{
         name: name,
         source: p["source"],
         measure: p["measure"],
         kind: s.kind,
         params: s.params,
         labels: s.labels,
         interval_s: interval,
         max_series: max_series,
         store: store,
         enabled: enabled,
         description: desc
       }}
    end
  end

  defp wrap({:ok, _} = ok), do: ok
  defp wrap({:error, msg}), do: invalid(msg)

  defp name(n) when is_binary(n) do
    cond do
      not Regex.match?(@name, n) ->
        invalid("name must match [a-z][a-z0-9_]* (≤ 100 characters)")

      Enum.any?(@reserved_suffixes, &String.ends_with?(n, &1)) ->
        invalid("name must not end with #{Enum.join(@reserved_suffixes, ", ")}")

      true ->
        {:ok, n}
    end
  end

  defp name(_), do: invalid("name is required")

  defp int(nil, d, _lo, _hi, _f), do: {:ok, d}
  defp int(n, _d, lo, hi, _f) when is_integer(n) and n >= lo and n <= hi, do: {:ok, n}
  defp int(_n, _d, lo, hi, f), do: invalid("#{f} must be #{lo}..#{hi}")

  defp bool(nil, d, _f), do: {:ok, d}
  defp bool(b, _d, _f) when is_boolean(b), do: {:ok, b}
  defp bool(_b, _d, f), do: invalid("#{f} must be true or false")

  defp description(nil), do: {:ok, nil}
  defp description(d) when is_binary(d) and byte_size(d) <= 1000, do: {:ok, d}
  defp description(_), do: invalid("description must be text of ≤ 1000 bytes")

  defp unique_name(env_id, name, id) do
    q = from(m in ProductMetric, where: m.env_id == ^env_id and m.name == ^name, select: m.id)

    case Repo.all(q) -- [id] do
      [] -> :ok
      _ -> {:error, Error.new(:conflict, "a product metric named #{name} exists")}
    end
  end

  defp cap(_target, %{enabled: false}, _id), do: :ok

  defp cap(target, attrs, id) do
    limit = env_cap(target)
    used = used(target.env_id, id)
    est = estimate(attrs)

    if used + est <= limit,
      do: :ok,
      else:
        invalid(
          "this metric may export #{est} series; with the #{used} of the other enabled metrics that crosses the environment's cap of #{limit}",
          %{estimate: est, env_series: used, env_cap: limit}
        )
  end

  defp env_cap(%{env: env}) when is_map(env), do: Settings.of(env)["product_series"]

  defp env_cap(%{env_id: env_id}),
    do: Settings.of(Ket.Tenancy.get_environment(env_id))["product_series"]

  @doc "The label sets a metric may export at most: 1 without labels, else `max_series` plus `__other__`."
  @spec estimate(map()) :: pos_integer()
  def estimate(%{labels: []}), do: 1
  def estimate(%{max_series: n}), do: n + 1

  defp used(env_id, except) do
    from(m in ProductMetric,
      where: m.env_id == ^env_id and m.enabled,
      select: %{id: m.id, labels: m.labels, max_series: m.max_series}
    )
    |> Repo.all()
    |> Enum.reject(&(&1.id == except))
    |> Enum.map(&estimate/1)
    |> Enum.sum()
  end

  defp invalid(msg, details \\ %{}), do: {:error, Error.new(:invalid_input, msg, details)}

  # --- preview ----------------------------------------------------------------------------------------------------

  @doc """
  A definition's guard estimate and current values without saving: `%{estimate, env_series, env_cap, series,
  dropped, values}` (one computation over the last interval, or `window_s` for a gauge; `values` are the guarded
  series). `opts` as `tick/2`, plus `:except` (the id of the metric being edited, left out of `env_series`).
  """
  @spec preview(map(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def preview(target, params, opts \\ []) do
    with {:ok, attrs} <- validate(Map.put_new(stringify(params), "name", "preview")) do
      now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

      m =
        struct(
          ProductMetric,
          Map.merge(attrs, %{env_id: target.env_id, reset_at: now, state: %{}})
        )

      with {:ok, rows} <- rows(m, window(m, now), opts) do
        {state, dropped} = merge(m, rows)

        {:ok,
         %{
           estimate: estimate(attrs),
           env_series: used(target.env_id, opts[:except]),
           env_cap: env_cap(target),
           series: length(state),
           dropped: dropped,
           values: state
         }}
      end
    end
  end

  # --- computation ------------------------------------------------------------------------------------------------

  @doc """
  Computes every enabled metric that is due at `now` (its interval passed since `computed_at`), then per env stores
  the `store` metrics in `otel_metrics` and pushes all of them to the env's `ket_product_metrics` OTLP installs.
  `opts`: `:conn`, `:database`, `:canon_fn` (tests: the fixture's), `:now`. Returns the number computed.
  """
  @spec tick(DateTime.t(), keyword()) :: non_neg_integer()
  def tick(now \\ DateTime.utc_now(), opts \\ []) do
    from(m in ProductMetric, where: m.enabled, order_by: [m.env_id, m.name])
    |> Repo.all()
    |> Enum.filter(&due?(&1, now))
    |> Enum.group_by(& &1.env_id)
    |> Enum.map(fn {env_id, ms} ->
      done = for m <- ms, {:ok, after_m, prev} <- [compute(m, now, opts)], do: {after_m, prev}
      export(env_id, done, now)
      length(done)
    end)
    |> Enum.sum()
  end

  @doc "The shortest interval of an enabled metric (the job's re-run step), or nil."
  @spec min_interval() :: pos_integer() | nil
  def min_interval,
    do: Repo.one(from(m in ProductMetric, where: m.enabled, select: min(m.interval_s)))

  # 2 s of slack: the job runs on a minute cron, a little late
  defp due?(%{computed_at: nil}, _now), do: true

  defp due?(m, now),
    do: DateTime.diff(now, m.computed_at, :millisecond) >= m.interval_s * 1000 - 2000

  @doc """
  One computation of `m` at `now`: `{:ok, updated, previous}` (`%{series, at}`: the state before and when it was
  computed) or `{:error, %Ket.Error{}}` (the error is kept in `last_error` and the window is retried next time).
  """
  @spec compute(ProductMetric.t(), DateTime.t(), keyword()) ::
          {:ok, ProductMetric.t(), map()} | {:error, Error.t()}
  def compute(m, now, opts \\ []) do
    prev = %{series: series_of(m), at: m.computed_at || m.reset_at}

    case rows(m, window(m, now), opts) do
      {:ok, rows} ->
        {state, dropped} = merge(m, rows)

        m =
          m
          |> Ecto.Changeset.change(%{
            state: %{"series" => Enum.map(state, &stored/1)},
            computed_at: usec(now),
            series_count: length(state),
            dropped_total: m.dropped_total + dropped,
            last_error: nil
          })
          |> Repo.update!()

        {:ok, m, prev}

      {:error, %Error{} = e} ->
        Logger.warning("product metric #{m.id} not computed: #{e.message}")

        m
        |> Ecto.Changeset.change(%{last_error: String.slice(e.message, 0, 500)})
        |> Repo.update!()

        {:error, e}
    end
  end

  # counters and histograms: since the last computation (≤ 1 day back); gauges: the trailing window
  defp window(%{kind: "gauge"} = m, now) do
    to = DateTime.to_unix(now, :millisecond)
    d = Sources.measure(m.source, m.measure)
    {to - (m.params["window_s"] || d.window || m.interval_s) * 1000, to}
  end

  # both ends trail `now` by the ingest lag, so rows still in the batcher/WAL at `now` fall in the next window
  defp window(m, now) do
    lag = lag_ms()
    to = DateTime.to_unix(now, :millisecond) - lag

    from =
      case m.computed_at do
        nil -> to - m.interval_s * 1000
        at -> max(DateTime.to_unix(at, :millisecond) - lag, to - @day_ms)
      end

    {from, to}
  end

  @doc "How far counter and histogram windows trail `now` (ms; `config :ket, #{inspect(__MODULE__)}, lag_ms:`)."
  @spec lag_ms() :: non_neg_integer()
  def lag_ms, do: Application.get_env(:ket, __MODULE__, [])[:lag_ms] || 10_000

  defp rows(%{source: "insight"} = m, window, opts), do: insight_rows(m, window, opts)

  defp rows(m, window, opts) do
    with {:ok, env} <- env_uuid(m.env_id) do
      db = Keyword.get_lazy(opts, :database, fn -> Ket.Analytics.database() end)
      stmt = Sources.statement(m, {env, db}, window)

      case Ket.Analytics.query({stmt.sql, stmt.params},
             conn: Keyword.get(opts, :conn, :read),
             settings: [readonly: 2, max_execution_time: timeout_s(m.env_id)]
           ) do
        {:ok, %{rows: rows}} -> {:ok, Sources.series(rows, m, stmt, m.env_id)}
        {:error, e} -> {:error, Error.new(:unavailable, "analytics query failed: #{message(e)}")}
      end
    end
  end

  # the env's obs statement timeout, under the job's 55 s cut so a killed run leaves no query behind
  defp timeout_s(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      nil -> 30
      env -> min(Settings.of(env)["timeout_s"], 50)
    end
  end

  # utc_datetime_usec columns want microsecond precision (a caller's `now` may be truncated)
  defp usec(%DateTime{microsecond: {us, _}} = t), do: %{t | microsecond: {us, 6}}

  defp message(e) when is_exception(e), do: Exception.message(e)
  defp message(e), do: inspect(e)

  defp env_uuid(env_id) do
    case Ket.ID.decode(env_id, "env") do
      {:ok, b} -> {:ok, Ecto.UUID.cast!(b)}
      _ -> {:error, Error.new(:invalid_input, "invalid env id")}
    end
  end

  # a saved trends insight as saved (its own range and interval): each series' latest bucket with a value
  defp insight_rows(m, _window, opts) do
    env = Ket.Tenancy.get_environment(m.env_id)

    with {:ok, ins} <- Saved.get(env.project_id, m.params["insight_id"]),
         %{"kind" => "trends"} = q <- ins.query,
         {:ok, res} <-
           Ket.Insights.run(
             Map.delete(q, "viz"),
             [
               env_id: m.env_id,
               timezone: Ket.Tenancy.get_project(env.project_id).timezone || "UTC",
               database: Keyword.get_lazy(opts, :database, &Ket.Analytics.database/0)
             ] ++ Keyword.take(opts, [:conn, :canon_fn, :executor])
           ) do
      {:ok,
       for s <- res.series,
           v = s.data |> Enum.map(& &1.value) |> Enum.reject(&is_nil/1) |> List.last(),
           v != nil do
         ls = %{
           "series" => to_string(s.label || s.event || ""),
           "breakdown" => to_string(s.breakdown || "")
         }

         %{labels: Map.take(ls, m.labels), value: v * 1.0}
       end}
    else
      {:error, _} = e -> e
      _ -> {:error, Error.new(:invalid_input, "params.insight_id is not a trends insight")}
    end
  end

  # --- the guard ----------------------------------------------------------------------------------------------

  @doc """
  Folds a computation's `rows` into `m`'s state: counters and histograms add to the cumulative series, gauges
  replace them; then `guard/4`. `{series, dropped}`; a metric without labels always has its one series.
  """
  @spec merge(ProductMetric.t(), [map()]) :: {[map()], non_neg_integer()}
  def merge(m, rows) do
    d = Sources.measure(m.source, m.measure)
    rows = combine(rows, m.kind, d.fold)

    merged =
      case m.kind do
        "gauge" ->
          Enum.map(rows, &Map.put(&1, :rank, rank(&1)))

        _ ->
          prev = Map.new(series_of(m), &{&1.labels, &1})
          win = Map.new(rows, &{&1.labels, &1})

          for k <- Enum.uniq(Map.keys(prev) ++ Map.keys(win)) do
            cur = Map.get(win, k)
            sum = add(Map.get(prev, k), cur, m)
            Map.put(sum, :rank, {if(cur, do: rank(cur), else: 0.0), rank(sum)})
          end
      end

    merged = if merged == [] and m.labels == [] and m.kind != "gauge", do: [zero(m)], else: merged
    guard(merged, m.labels, m.max_series, {m.kind, d.fold})
  end

  # rows with the same labels (an insight projected to fewer labels) become one
  defp combine(rows, kind, fold) do
    rows
    |> Enum.group_by(& &1.labels)
    |> Enum.map(fn
      {_k, [one]} -> one
      {_k, many} -> fold(many, kind, fold)
    end)
  end

  defp rank(%{count: c}), do: c
  defp rank(%{value: v}), do: v

  defp add(nil, cur, _m), do: cur
  defp add(prev, nil, _m), do: prev
  defp add(prev, cur, %{kind: "histogram"}), do: fold([prev, cur], "histogram", :sum)
  defp add(prev, cur, _m), do: %{prev | value: prev.value + cur.value}

  defp zero(%{kind: "histogram"} = m) do
    n = length(m.params["buckets"] || Sources.default_buckets())
    %{labels: %{}, count: 0.0, sum: 0.0, buckets: List.duplicate(0.0, n), rank: {0.0, 0.0}}
  end

  defp zero(_m), do: %{labels: %{}, value: 0.0, rank: {0.0, 0.0}}

  @doc """
  The cardinality guard: the `max_series` series of highest `rank` stay, the rest (and an existing `__other__`)
  fold into one series whose labels are all `__other__`. `{kept, folded}` (`folded`: label sets folded, not counting
  `__other__` itself), ranks dropped.
  """
  @spec guard([map()], [String.t()], pos_integer(), {String.t(), atom()}) ::
          {[map()], non_neg_integer()}
  def guard(series, labels, max_series, {kind, fold}) do
    other_labels = Map.new(labels, &{&1, @other})
    {others, rest} = Enum.split_with(series, &(&1.labels == other_labels and labels != []))
    # ties break on the labels, so the same data keeps the same series
    sorted = Enum.sort_by(rest, &{&1.rank, &1.labels}, :desc)
    {top, folded} = Enum.split(sorted, max_series)

    kept =
      case others ++ folded do
        [] -> top
        list -> top ++ [%{fold(list, kind, fold) | labels: other_labels}]
      end

    {Enum.map(kept, &Map.delete(&1, :rank)), length(folded)}
  end

  defp fold([first | _] = list, "histogram", _fold) do
    %{
      first
      | count: list |> Enum.map(& &1.count) |> Enum.sum(),
        sum: list |> Enum.map(& &1.sum) |> Enum.sum(),
        buckets: list |> Enum.map(& &1.buckets) |> Enum.zip_with(&Enum.sum/1)
    }
  end

  defp fold([first | _] = list, _kind, :avg),
    do: %{first | value: (list |> Enum.map(& &1.value) |> Enum.sum()) / length(list)}

  defp fold([first | _] = list, _kind, _sum),
    do: %{first | value: list |> Enum.map(& &1.value) |> Enum.sum()}

  defp series_of(%{state: %{"series" => list}}) when is_list(list), do: Enum.map(list, &loaded/1)
  defp series_of(_m), do: []

  defp stored(%{count: c} = s),
    do: %{"labels" => s.labels, "count" => c, "sum" => s.sum, "buckets" => s.buckets}

  defp stored(s), do: %{"labels" => s.labels, "value" => s.value}

  defp loaded(%{"count" => c} = s),
    do: %{
      labels: s["labels"],
      count: c * 1.0,
      sum: s["sum"] * 1.0,
      buckets: Enum.map(s["buckets"], &(&1 * 1.0))
    }

  defp loaded(s), do: %{labels: s["labels"], value: s["value"] * 1.0}

  # --- reads ------------------------------------------------------------------------------------------------------

  @doc """
  The enabled metrics of `env_id` with their current series (the scrape and `product_metrics.values`), by name.
  `masked`: event property keys whose label values read `[masked]` (series that then share labels are folded).
  """
  @spec values(String.t(), MapSet.t()) :: [map()]
  def values(env_id, masked \\ MapSet.new()) do
    from(m in ProductMetric, where: m.env_id == ^env_id and m.enabled, order_by: m.name)
    |> Repo.all()
    |> Enum.map(&view(&1, masked))
  end

  @doc "A metric with its family name, bounds and (masked) series."
  @spec view(ProductMetric.t(), MapSet.t()) :: map()
  def view(m, masked \\ MapSet.new()) do
    d = Sources.measure(m.source, m.measure)

    %{
      id: m.id,
      name: m.name,
      family: family(m.name, d.unit),
      kind: m.kind,
      unit: d.unit,
      title: d.title,
      description: m.description,
      labels: m.labels,
      bounds: if(m.kind == "histogram", do: m.params["buckets"] || Sources.default_buckets()),
      created_at: m.reset_at,
      computed_at: m.computed_at,
      dropped_total: m.dropped_total,
      series: mask(series_of(m), m, d, masked)
    }
  end

  defp mask(series, m, d, masked) do
    keys = for "prop." <> k = l <- m.labels, MapSet.member?(masked, k), do: l

    if keys == [] do
      series
    else
      series
      |> Enum.map(fn s ->
        %{s | labels: Enum.reduce(keys, s.labels, &Map.put(&2, &1, @masked))}
      end)
      |> combine(m.kind, d.fold)
    end
  end

  @units %{"ms" => "_milliseconds", "usd" => "_usd", "tokens" => "_tokens"}

  @doc "The exported family name: `ket_<name>` plus the unit suffix."
  @spec family(String.t(), String.t() | nil) :: String.t()
  def family(name, unit) do
    suffix = Map.get(@units, unit, "")
    base = "ket_" <> name
    if String.ends_with?(base, suffix), do: base, else: base <> suffix
  end

  # --- export -----------------------------------------------------------------------------------------------------

  defp export(_env_id, [], _now), do: :ok

  defp export(env_id, done, now) do
    stored = for {m, _prev} <- done, m.store, do: {m, nil}

    if stored != [] do
      case Ket.Otel.store_metrics(env_id, otlp(stored, "ket.product", "cumulative", now)) do
        :ok -> :ok
        {:error, e} -> Logger.warning("product metrics of #{env_id} not stored: #{e.message}")
      end
    end

    push(env_id, done, now)
  end

  @doc """
  Pushes computed metrics (`[{metric, previous}]`, as `compute/3` returns them) to the env's `otlp` installs with the
  `ket_product_metrics` signal, in each install's `metrics_temporality`; telemetry `[:ket, :otlp, :export, :sent |
  :dropped]` with `signal: "metrics"`.
  """
  @spec push(String.t(), [{ProductMetric.t(), map()}], DateTime.t()) :: :ok
  def push(env_id, done, now) do
    for inst <- Export.targets(env_id), "ket_product_metrics" in Otlp.signals(inst) do
      temporality = inst.config["metrics_temporality"] || "cumulative"
      req = otlp(done, inst.config["service_name"] || "ket", temporality, now)
      sent(Otlp.post(inst, "metrics", req), length(done))
    end

    :ok
  end

  defp sent(:ok, n),
    do: :telemetry.execute([:ket, :otlp, :export, :sent], %{items: n}, %{signal: "metrics"})

  defp sent(other, n) do
    reason = if match?({:retry, _}, other), do: :retries_exhausted, else: :rejected

    :telemetry.execute([:ket, :otlp, :export, :dropped], %{items: n}, %{
      signal: "metrics",
      reason: reason
    })
  end

  @doc """
  An `ExportMetricsServiceRequest` (OTLP/JSON) of `done` (`[{metric, previous | nil}]`) for `service`:
  counters as monotonic sums, gauges as gauges, histograms with explicit bounds; `"delta"` sends the change since
  the previous computation (start: the previous `computed_at`), `"cumulative"` the totals since `reset_at`.
  """
  @spec otlp([{ProductMetric.t(), map() | nil}], String.t(), String.t(), DateTime.t()) :: map()
  def otlp(done, service, temporality, now) do
    metrics =
      for {m, prev} <- done,
          do: otlp_metric(m, prev || %{series: [], at: m.reset_at}, temporality, now)

    %{
      "resourceMetrics" => [
        %{
          "resource" => %{"attributes" => [attr("service.name", service)]},
          "scopeMetrics" => [
            %{"scope" => %{"name" => "ket.product_metrics"}, "metrics" => metrics}
          ]
        }
      ]
    }
  end

  defp otlp_metric(m, prev, temporality, now) do
    d = Sources.measure(m.source, m.measure)
    # OTLP's AggregationTemporality: 1 delta, 2 cumulative
    {series, start, agg} =
      if temporality == "delta" and m.kind != "gauge",
        do: {deltas(series_of(m), prev.series), prev.at, 1},
        else: {series_of(m), m.reset_at, 2}

    bounds = Enum.map(m.params["buckets"] || Sources.default_buckets(), &(&1 * 1.0))
    points = for s <- series, do: point(s, nanos(start), nanos(now), bounds)

    Map.merge(
      %{
        "name" => family(m.name, d.unit),
        "description" => m.description || d.title,
        "unit" => d.unit || ""
      },
      data(m.kind, agg, points)
    )
  end

  defp data("counter", agg, points),
    do: %{
      "sum" => %{"aggregationTemporality" => agg, "isMonotonic" => true, "dataPoints" => points}
    }

  defp data("gauge", _agg, points), do: %{"gauge" => %{"dataPoints" => points}}

  defp data("histogram", agg, points),
    do: %{"histogram" => %{"aggregationTemporality" => agg, "dataPoints" => points}}

  defp point(s, start, t, bounds) do
    p = %{
      "attributes" => Enum.map(Enum.sort(s.labels), fn {k, v} -> attr(k, v) end),
      "startTimeUnixNano" => start,
      "timeUnixNano" => t
    }

    case s do
      %{count: c} ->
        Map.merge(p, %{
          "count" => Integer.to_string(trunc(c)),
          "sum" => s.sum,
          "bucketCounts" => per_bucket(s.buckets, c),
          "explicitBounds" => bounds
        })

      _ ->
        Map.put(p, "asDouble", s.value)
    end
  end

  defp deltas(series, prev) do
    before = Map.new(prev, &{&1.labels, &1})

    for s <- series do
      case {s, Map.get(before, s.labels)} do
        {_, nil} ->
          s

        {%{count: c}, p} ->
          %{
            s
            | count: max(c - p.count, 0.0),
              sum: s.sum - p.sum,
              buckets: Enum.zip_with(s.buckets, p.buckets, &max(&1 - &2, 0.0))
          }

        {_, p} ->
          %{s | value: max(s.value - p.value, 0.0)}
      end
    end
  end

  # cumulative `le` counts → OTLP's per-bucket counts (the last bucket is everything above the last bound)
  defp per_bucket(cum, count) do
    {counts, last} =
      Enum.map_reduce(cum, 0.0, fn c, prev ->
        {Integer.to_string(trunc(max(c - prev, 0.0))), c}
      end)

    counts ++ [Integer.to_string(trunc(max(count - last, 0.0)))]
  end

  defp attr(k, v), do: %{"key" => k, "value" => %{"stringValue" => to_string(v)}}

  defp nanos(%DateTime{} = t), do: Integer.to_string(DateTime.to_unix(t, :nanosecond))
end
