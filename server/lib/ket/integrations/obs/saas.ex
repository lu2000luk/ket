defmodule Ket.Integrations.Obs.Saas do
  @moduledoc """
  What the SaaS observability kinds share (21 §3.4, #399) on top of `Ket.Integrations.Obs.Common`: a config schema
  without a required base URL (the site, region or environment name decides the hosts; `base_url` and
  `export_endpoint` replace them behind a proxy), secrets that say what to set when they are missing, metrics read as
  time buckets, and queries that are started and then polled.

  Buckets. These vendors give a metric as one value per step, and the value of a step still changes while its data
  comes in. Ket never rewrites a stored point (the anti-join of `Ket.Otel.Import` keeps the first), so a step is only
  read once it is `settle_s` old: a live pull of `[from, to)` reads the steps that settled in that time, which also
  keeps consecutive pulls gapless at any `step_s`; a backfill reads the steps that start in the window and have settled.
  """
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.Common

  # rows read for a log search whose text filter the vendor cannot apply exactly
  @filtered_rows 10_000

  @doc """
  The config schema of SaaS kind `mod`: `Common.config_schema/3` without the self-hosted settings, plus `extra`;
  `required` names the settings an install cannot do without.
  """
  def config_schema(mod, required, extra) do
    proxy = "Only behind a proxy: replaces the vendor's own address"

    mod
    |> Common.config_schema(
      nil,
      Map.merge(
        %{
          "base_url" => Common.text_setting("API URL", proxy, format: "uri"),
          "export_endpoint" => Common.text_setting("Export endpoint", proxy, format: "uri"),
          "tenant" => nil,
          "bearer_token" => nil,
          "username" => nil,
          "password" => nil
        },
        extra
      )
    )
    |> Map.put("required", required)
  end

  @doc "A secret setting."
  def secret_setting(title, description),
    do: Common.text_setting(title, description, secret: true, maxLength: 4096)

  @doc "A choice setting."
  def choice(title, values, default),
    do: %{"type" => "string", "title" => title, "enum" => values, "default" => default}

  @doc "The settings of metrics read as buckets; `names` is the vendor's own setting for what is read."
  def metric_properties(names, min_step \\ 1) do
    Map.merge(names, %{
      "step_s" => %{
        "type" => "integer",
        "title" => "Step (seconds)",
        "minimum" => min_step,
        "maximum" => 3600,
        "default" => 60
      },
      "settle_s" => %{
        "type" => "integer",
        "title" => "Settle time (seconds)",
        "minimum" => 0,
        "maximum" => 3600,
        "default" => 60,
        "description" => "How long after its end a step is read; later data does not change it"
      }
    })
  end

  @doc "A list-of-strings setting (metric names, labels)."
  def list_setting(title, description, opts \\ []) do
    %{
      "type" => "array",
      "title" => title,
      "description" => description,
      "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 2048},
      "maxItems" => 50
    }
    |> Map.merge(Map.new(opts, fn {k, v} -> {to_string(k), v} end))
  end

  @doc "The credential `key`, or an error with `hint` (where it comes from)."
  def secret(inst, key, hint) do
    case (inst.credentials || %{})[key] do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, "#{key} is not set: #{hint}"}
    end
  end

  @doc "`inst` reading from `url`, unless its `base_url` setting replaces the vendor's address."
  def at(inst, url), do: put_in(inst.config["base_url"], inst.config["base_url"] || url)

  @doc "`inst` with `creds` as the only credentials the client sends by itself (a vendor's Basic or Bearer read auth)."
  def as(inst, creds), do: %{inst | credentials: creds}

  @doc """
  An OTLP wire request (`Common.otlp_wire/5`) to `url` (`export_endpoint` replaces it) that carries `headers` and never
  the install's read credentials. Protobuf unless `opts` has `protobuf: false`.
  """
  def otlp_wire(inst, signal, req, url, headers, opts \\ []) do
    inst = put_in(inst.config["export_endpoint"], inst.config["export_endpoint"] || url)
    opts = Keyword.merge([protobuf: true, headers: headers, auth: false], opts)
    Common.otlp_wire(inst, signal, req, "", opts)
  end

  @doc "`{:ok, answer}` or a rate limit as `test/2`'s and `health/2`'s `{:ok, info}`: a busy vendor is reachable."
  def reachable({:ok, _}, info), do: {:ok, info}
  def reachable({:cut, _rows, _message}, info), do: {:ok, info}
  def reachable({:ok, _rows, _cursor}, info), do: {:ok, info}
  def reachable({:rate_limited, _}, _info), do: {:ok, %{"rate_limited" => true}}
  def reachable(failure, _info), do: Common.failed(failure)

  # --- buckets ------------------------------------------------------------------------------------------------------

  @doc "The bucket width of an install in milliseconds (`step_s`)."
  def step_ms(inst), do: int(inst, "step_s", 60) * 1000

  # a bucket is read this long after it starts
  defp lag_ms(inst), do: step_ms(inst) + int(inst, "settle_s", 60) * 1000

  defp int(inst, key, default) do
    case inst.config[key] do
      n when is_integer(n) and n in 0..3600 -> n
      _ -> default
    end
  end

  @doc "The buckets of a pull or backfill window as `{first start, end, step}` in ms, nil when none has settled."
  def buckets(inst, mode, %{from_ms: from, to_ms: to}, now \\ System.system_time(:millisecond)) do
    step = step_ms(inst)
    lag = lag_ms(inst)
    {from, to} = if mode == :pull, do: {from - lag, to - lag}, else: {from, min(to, now - lag)}
    {start, stop} = {on_grid(from, step), on_grid(to, step)}
    if start < stop, do: {start, stop, step}
  end

  # the first grid time at or after `ms`
  defp on_grid(ms, step), do: div(max(ms, 0) + step - 1, step) * step

  @doc """
  A pull or backfill page of metrics: `read.(query, {start, stop, step})` gives the points of each of `queries` (what
  the install's setting names) or a client failure, `{:more, points}` when the vendor had more series than it returns
  (counted as `truncated` in the run). Without queries nothing is read. A window of one step cannot get smaller, so an
  answer the vendor cut is an error there.
  """
  def metric_page(inst, mode, %{limit: limit} = req, queries, read) do
    window = if queries != [], do: buckets(inst, mode, req)

    with {:ok, points, more?} <- metric_points(window, queries, read),
         {:ok, page} <- Common.page(inst, "metrics", points, length(points) >= limit) do
      # how far the pull has read, not when the newest step began: freshness is about the former
      newest = page.newest_ms && page.newest_ms + lag_ms(inst)
      {:ok, Map.merge(page, %{newest_ms: newest, truncated: more?})}
    end
  end

  defp metric_points(nil, _queries, _read), do: {:ok, [], false}

  defp metric_points({start, stop, step} = window, queries, read) do
    Enum.reduce_while(queries, {:ok, [], false}, fn query, {:ok, acc, more?} ->
      case read.(query, window) do
        {:ok, points} -> {:cont, {:ok, points ++ acc, more?}}
        {:more, points} -> {:cont, {:ok, points ++ acc, true}}
        {:cut, _points, m} when stop - start > step -> {:halt, {:partial, m}}
        failure -> {:halt, Common.failed(failure)}
      end
    end)
  end

  @doc "A normalized point; its service is the usual service label."
  def point(name, labels, ts_ms, value, unit \\ ""),
    do: %{
      "name" => name,
      "service" => service(labels),
      "labels" => labels,
      "unit" => unit,
      "ts_ms" => ts_ms,
      "value" => value * 1.0
    }

  defp service(l),
    do: Enum.find_value(~w(service.name service_name service job), "unknown_service", &l[&1])

  @doc "A `metric_range` answer of `[{labels, [[ts_ms, value]]}]`; nil values are gaps."
  def series(list, partial \\ false) do
    series =
      for {labels, points} <- list,
          points = Enum.reject(points, fn [_, v] -> is_nil(v) end),
          points != [],
          do: %{"labels" => labels, "points" => Enum.map(points, fn [t, v] -> [t, v * 1.0] end)}

    {:ok, %{"series" => series, "partial" => partial}}
  end

  # --- queries ------------------------------------------------------------------------------------------------------

  @doc """
  Runs `fun` until it answers something else than `:pending` (a query the vendor runs in the background), waiting 100 ms
  and then longer between calls, for at most the install's `timeout_s`.
  """
  def poll(inst, fun),
    do: poll(fun, System.monotonic_time(:millisecond) + Obs.timeout_ms(inst), 100)

  defp poll(fun, deadline, wait) do
    case fun.() do
      :pending ->
        if System.monotonic_time(:millisecond) + wait > deadline do
          {:error,
           "the vendor did not finish the query within timeout_s: raise it or ask for less"}
        else
          Process.sleep(wait)
          poll(fun, deadline, min(wait * 2, 1000))
        end

      answer ->
        answer
    end
  end

  @doc "How many rows a `log_search` reads: more than asked for when `Common.log_result/2` still has to filter the text."
  def log_rows(%{contains: nil, regex: nil} = q), do: q.limit
  def log_rows(_q), do: @filtered_rows
end
