defmodule Ket.Krm.Otlp do
  @moduledoc """
  OTLP mode (26 §8.3, #552): a `ket_krm_` token on the OTLP receiver (`POST /otlp/v1/metrics | logs`,
  `KetWeb.Edge.Otlp`) lands in the same tables as the native protocol.

  `authenticate/3` answers an auth of kind `:krm` whose `route` the receiver (`Ket.Otel.export/1`) runs on the
  normalized request:

    * metrics: points whose resource `ket.krm.monitor` is the token's monitor (or absent) become KRM samples through
      `Ket.Krm.Ingest.samples/3`. Labels are the point attributes plus the resource attributes but `host.id`,
      `os.type`, `host.arch`, `service.name` and `ket.krm.monitor`, so the series hash is the native one. A gauge or
      non-monotonic sum is a gauge, a monotonic sum a counter (delta temporality is summed per series on the ingest
      node), a summary or histogram an aggregated gauge (avg = sum / count; quantiles 0, 0.95 and 1 are min, p95 and
      max). Other monitors' points are rejected (`partial_success`).
    * logs: `otel_logs` rows with `source = 'krm'`.

  Traces are refused; `metrics` needs the token scope `otlp`, `logs` also `logs`. Native batches send their logs
  here too (`logs/4`).
  """

  alias Ket.Error
  alias Ket.Krm.{Ingest, IngestState, Monitor}

  @resource_only ~w(host.id os.type host.arch service.name ket.krm.monitor)

  @doc "Whether `token` is a KRM token (the OTLP listener's branch)."
  @spec token?(term()) :: boolean()
  def token?(token), do: is_binary(token) and String.starts_with?(token, "ket_krm_")

  @doc "Checks a KRM token for an OTLP `signal`: `{:ok, auth}` for `Ket.Otel.export/1`, or 401/403/429."
  @spec authenticate(String.t(), Ket.Otel.signal(), String.t() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def authenticate(token, signal, ip) do
    with {:ok, auth} <- Ket.Krm.authenticate(token, ip),
         :ok <- allowed(auth, signal),
         {:ok, m} <- Ket.Krm.agent_monitor(auth),
         :ok <- Ingest.rate(m),
         do: {:ok, otel_auth(auth, signal, m)}
  end

  defp allowed(_auth, :traces),
    do: {:error, Error.new(:forbidden, "a ket_krm_ token sends metrics and logs only")}

  defp allowed(auth, signal) do
    needed = if signal == :logs, do: ["otlp", "logs"], else: ["otlp"]

    if Enum.all?(needed, &Ket.Krm.scope?(auth, &1)),
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, "this token lacks the scope #{Enum.join(needed, " and ")}")}
  end

  defp otel_auth(auth, signal, m),
    do: %{
      kind: :krm,
      env_id: auth.env_id,
      key_id: auth.key_id,
      org_id: auth.org_id,
      route: route(signal, m)
    }

  defp route(:metrics, m), do: &metrics(m, &1)
  defp route(:logs, m), do: &logs_route(m, &1)

  @doc false
  # native batch logs (serialized `ResourceLogs`, or their JSON) through the receiver
  @spec logs(map(), Monitor.t(), list(), :proto | :json) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def logs(auth, m, logs, format) do
    {body, type} =
      case format do
        :proto ->
          {IO.iodata_to_binary(Enum.map(logs, &[0x0A, varint(byte_size(&1)), &1])),
           "application/x-protobuf"}

        :json ->
          {Jason.encode!(%{"resourceLogs" => logs}), "application/json"}
      end

    req = %{
      signal: :logs,
      auth: otel_auth(auth, :logs, m),
      ip: nil,
      content_type: type,
      encoding: nil,
      body: body
    }

    case Ket.Otel.export(req) do
      {:ok, _body, _type} -> {:ok, length(logs)}
      {:error, _} = e -> e
    end
  end

  defp varint(n) when n < 0x80, do: n

  defp varint(n),
    do: [Bitwise.bor(Bitwise.band(n, 0x7F), 0x80) | List.wrap(varint(Bitwise.bsr(n, 7)))]

  defp logs_route(m, result) do
    _ = Ket.Krm.contact(m)

    entries =
      Enum.map(result.entries, fn
        {:otel_log, c} ->
          {:otel_log,
           %{c | resource_attrs: with_monitor(c.resource_attrs, m.name)}
           |> Map.put(:source, "krm")}

        e ->
          e
      end)

    {:ok, %{result | entries: entries}}
  end

  defp metrics(m, result) do
    now = System.os_time(:millisecond)
    {mapped, other} = result.entries |> Enum.map(&series(m, &1)) |> Enum.split_with(&is_tuple/1)

    hashes =
      mapped
      |> Enum.map(fn {d, _c} -> {d.name, d.hash_labels} end)
      |> Ket.Wire.krm_series_hashes()

    items =
      mapped
      |> Enum.zip(hashes)
      |> Enum.map(fn {{d, c}, h} ->
        d = d |> Map.delete(:hash_labels) |> Map.put(:hash, h)
        {d, point(m, d, c)}
      end)

    {entries, stats} = Ingest.samples(m, items, now)
    Ingest.published(m, items)
    Ingest.late(m, stats, now)
    _ = Ket.Krm.contact(m)
    rejected = length(other) + length(items) - stats.accepted

    reasons =
      Enum.reduce(
        [
          krm_monitor: length(other),
          krm_series_limit: length(items) - stats.accepted - stats.dropped
        ],
        result.reasons,
        fn
          {_k, 0}, acc -> acc
          {k, n}, acc -> Map.update(acc, k, n, &(&1 + n))
        end
      )

    {:ok, %{result | entries: entries, rejected: result.rejected + rejected, reasons: reasons}}
  end

  # a normalized OTLP point of this monitor → `{series_def without hash, columns}`; anything else → :other
  defp series(%Monitor{name: name}, {:otel_metric, c}) do
    res = resource(c.resource_attrs)

    if res["ket.krm.monitor"] in [nil, name] do
      labels =
        res
        |> Map.drop(@resource_only)
        |> Map.merge(c.attrs)
        |> Map.new(fn {k, v} -> {to_string(k), label(v)} end)
        |> Map.delete("monitor")

      d = %{
        name: c.name,
        kind: kind(c),
        unit: c.unit,
        labels: labels,
        hash_labels: Enum.to_list(Map.put(labels, "monitor", name))
      }

      {d, c}
    else
      :other
    end
  end

  defp series(_m, _entry), do: :other

  # the Loki API's `ket_krm_monitor` label (26 §15.4): the resource names the monitor unless the agent already did
  defp with_monitor(json, name),
    do: json |> resource() |> Map.put_new("ket.krm.monitor", name) |> Jason.encode!()

  defp resource(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = r} -> r
      _ -> %{}
    end
  end

  defp resource(%{} = r), do: r
  defp resource(_), do: %{}

  defp label(v) when is_binary(v), do: v
  defp label(v), do: Jason.encode!(v)

  defp kind(%{kind: "sum", monotonic: 1}), do: "counter"
  defp kind(%{kind: k}) when k in ["histogram", "exp_histogram"], do: "histogram"
  defp kind(_c), do: "gauge"

  defp point(m, d, %{kind: "sum", monotonic: 1, temporality: 1} = c),
    do: {c.ts, IngestState.cumulate(m.id, d.hash, c.value), nil, nil, nil, nil}

  defp point(_m, _d, %{kind: k} = c) when k in ["gauge", "sum"],
    do: {c.ts, c.value, nil, nil, nil, nil}

  defp point(_m, _d, %{kind: "summary"} = c) do
    q = c.quantiles |> Enum.zip(c.quantile_values) |> Map.new(fn {k, v} -> {k * 1.0, v} end)
    {c.ts, avg(c), q[0.0], q[1.0], c.count, q[0.95]}
  end

  defp point(_m, _d, c), do: {c.ts, avg(c), c.min, c.max, c.count, nil}

  defp avg(%{count: n, sum: s}) when is_integer(n) and n > 0, do: s / n
  defp avg(_c), do: nil
end
