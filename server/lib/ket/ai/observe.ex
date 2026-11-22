defmodule Ket.AI.Observe do
  @moduledoc """
  What happens when an AI request ends (04 §10.1, §12): `record/1`, called by the proxy in the request process.

    1. Cost (`Ket.AI.Cost.charge/3` at the catalog prices of the target, zero-completion insurance, 04 §25.4) and
       the spend counters (`Ket.AI.Spend.add/5`) for the env, key, user, alias and app: counted at every log
       level, `none` included. An insured request counts as a request with 0 tokens and 0 cost.
    2. The effective log level (`Ket.AI.LogLevel.resolve/5`: env setting, `ket-log` header, script override,
       consent header). `none` stops here; `metadata` emits the `ai_requests` row; `full` also hands the raw request
       and the captured response to `Ket.AI.Observe.Writer`, which checks the user's opt-out properties, replaces
       media, redacts (`Ket.AI.Redact`), compresses and stores them. Below `full` the capture is discarded here.
    3. The row is published on the live tail stream `ai_requests` (`Ket.Ingest.Tail`, nothing without a viewer),
       then telemetry `[:ket, :ai, :observe, :recorded]` (`%{cost_micros}`, `%{env_id, request_id, log_level,
       log_level_source}`).

  `forget_user/3` (DSR) and `prune_bodies/1` (the daily lifecycle of stored body objects) are here too.
  """
  alias Ket.AI.{Capture, Cost, LogLevel, Snapshot, Spend}
  alias Ket.AI.Observe.{Read, Writer}

  @doc """
  Records one finished request. `r` holds the request facts (`request_id`, `ts_ms`, `env_id`, `org_id`, `key_id`,
  `key_kind`, `app_user_id`, `conversation_id`, `message_id`, `client`, `trace_id`, `properties`, `model`,
  `provider_id`, `provider_slug`, `api_type`, `upstream_model`, `ingress_format`, `egress_format`, `translated`,
  `stream`, `attempts`, `status`, `abort_action`, `error`, `http_status`, `usage`, `usage_estimated`,
  `finish_reason`, `duration_us`, `ttft_us`, `overhead_us`, `upstream_us`, `app`; `charge` when the proxy already
  computed `Ket.AI.Cost.charge/3`), the log inputs (`log_header`,
  `consent_denied`, `script_log_mode`) and the bodies (`request_body`, `response`: a binary or a
  `Ket.AI.Capture`, `response_kind`: `:json | :sse`). Returns the effective `{level, source}`.
  """
  @spec record(map()) :: {LogLevel.level(), LogLevel.source()}
  def record(r) do
    r = Map.put(r, :app, Spend.app(r.env_id, blank(r[:app])))
    snap = Snapshot.get(r.env_id)
    user_id = user_id(r)

    charge =
      r[:charge] ||
        Cost.charge(r[:usage], Cost.prices(snap, r.provider_id, r.upstream_model), r.status)

    cost = charge.cost
    ids = %{key: r.key_id, user: user_id, alias: r[:alias_id], app: r.app}
    Spend.add(r.env_id, ids, r.ts_ms, if(charge.insured, do: 0, else: tokens(r[:usage])), cost)

    {level, source} =
      LogLevel.resolve(
        snap.settings.log_level,
        r[:log_header],
        r.key_kind,
        r[:script_log_mode],
        r[:consent_denied] == true
      )

    response = response(r[:response], level)

    if level != :none do
      row = r |> row(snap, user_id, cost, level, source) |> Map.merge(charge_fields(r, charge))

      bodies =
        if level == :full,
          do: %{
            request: r[:request_body] || "",
            response: response,
            kind: r[:response_kind] || :json,
            org_id: snap.env.org_id,
            project_id: snap.env.project_id,
            retention_days: snap.settings.body_retention_days,
            redact: snap.settings.redact
          }

      if Writer.running?(), do: Writer.push(row, bodies)
      Ket.Ingest.Tail.publish_rows(r.env_id, "ai_requests", [tail_row(row)])
    end

    :telemetry.execute([:ket, :ai, :observe, :recorded], %{cost_micros: cost}, %{
      env_id: r.env_id,
      request_id: r.request_id,
      log_level: level,
      log_level_source: source
    })

    {level, source}
  end

  defp charge_fields(r, charge),
    do: %{
      app: r[:app] || "",
      insured: charge.insured,
      provider_cost_micros: charge.provider
    }

  defp blank(v) when is_binary(v) and v != "", do: v
  defp blank(_), do: nil

  defp user_id(%{app_user_id: u, env_id: env_id}) when is_binary(u) and u != "",
    do: Ket.ID.derive_user(env_id, :app_user, u)

  defp user_id(_), do: nil

  defp response(%Capture{} = c, :full), do: c |> Capture.take() |> elem(0)

  defp response(%Capture{} = c, _level) do
    Capture.discard(c)
    nil
  end

  defp response(bin, :full) when is_binary(bin), do: bin
  defp response(_, _), do: nil

  @doc "Tokens a request counts in spend: input (uncached) + output + cache reads + cache writes."
  @spec tokens(map() | nil) :: non_neg_integer()
  def tokens(nil), do: 0

  def tokens(u),
    do:
      Enum.sum(
        for k <- [:input, :output, :cache_read, :cache_write_5m, :cache_write_1h],
            v = u[k],
            is_integer(v) and v > 0,
            do: v
      )

  defp row(r, snap, user_id, cost, level, source) do
    u = r[:usage] || %{}

    %{
      env_id: r.env_id,
      ts: DateTime.from_unix!(r.ts_ms, :millisecond),
      request_id: r.request_id,
      conversation_id: r[:conversation_id] || "",
      message_id: r[:message_id] || "",
      user_id: user_id,
      app_user_id: r[:app_user_id] || "",
      key_id: r.key_id,
      key_kind: to_string(r.key_kind),
      provider_slug: r[:provider_slug] || "",
      provider_id: r.provider_id,
      model: r[:model] || "",
      alias: r[:alias] || "",
      alias_id: r[:alias_id],
      upstream_model: r.upstream_model || "",
      route_reason: r[:route_reason] || "direct",
      status: to_string(r.status),
      http_status: r[:http_status] || 0,
      error: if(r[:error], do: to_string(r[:error]), else: ""),
      stream: r[:stream] == true,
      input: u[:input] || 0,
      output: u[:output] || 0,
      cache_read: u[:cache_read] || 0,
      cache_write_5m: u[:cache_write_5m] || 0,
      cache_write_1h: u[:cache_write_1h] || 0,
      reasoning: u[:reasoning] || 0,
      cost_micros: cost,
      upstream_cost_micros: u[:upstream_cost_micros],
      usage_estimated: r[:usage_estimated] == true,
      latency_ms: div(max(r[:duration_us] || 0, 0), 1000),
      ttft_ms: if(r[:ttft_us], do: div(max(r.ttft_us, 0), 1000), else: 0),
      upstream_ms: div(max(r[:upstream_us] || 0, 0), 1000),
      overhead_us: max(r[:overhead_us] || 0, 0),
      retention_days: snap.env.retention_days,
      api_type: to_string(r[:api_type] || ""),
      ingress_format: to_string(r[:ingress_format] || ""),
      egress_format: to_string(r[:egress_format] || ""),
      translated: r[:translated] == true,
      attempts: r[:attempts] || 1,
      abort_action: if(r[:abort_action], do: to_string(r.abort_action), else: ""),
      finish_reason: r[:finish_reason] || "",
      client: r[:client] || "",
      trace_id: r[:trace_id] || "",
      properties: r[:properties] || %{},
      log_level: Atom.to_string(level),
      log_level_source: Atom.to_string(source),
      body_key: ""
    }
  end

  defp tail_row(row) do
    row
    |> Map.take(
      ~w(request_id status http_status error model upstream_model provider_id key_kind user_id stream
         input output cost_micros latency_ms ttft_ms log_level app insured)a
    )
    |> Map.merge(%{event: "ai.request", ts: row.ts})
  end

  @doc """
  Deletes `user_id`'s (`usr_`) stored bodies in `env_id`: their objects, then the `ai_bodies` and `ai_requests`
  rows (DSR erasure, 04 §12.3). `{:ok, objects_deleted}`.
  """
  @spec forget_user(String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def forget_user(env_id, user_id, opts \\ []) do
    with {:ok, refs} <- Read.user_refs(env_id, user_id, opts),
         n = Enum.count(refs, &(Ket.Storage.delete(&1) == :ok)),
         :ok <- Read.delete_user(env_id, user_id, opts),
         do: {:ok, n}
  end

  @doc """
  Deletes the objects of bodies past their env's `body_retention_days` and their rows (04 §12.3), run daily by
  `Ket.AI.Jobs.PruneBodies`. `{:ok, objects_deleted}`.
  """
  @spec prune_bodies(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune_bodies(opts \\ []) do
    with {:ok, refs} <- Read.expired_refs(opts),
         n = Enum.count(refs, &(Ket.Storage.delete(&1) == :ok)),
         :ok <- Read.delete_expired(opts),
         do: {:ok, n}
  end
end
