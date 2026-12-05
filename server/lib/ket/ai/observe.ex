defmodule Ket.AI.Observe do
  @moduledoc """
  What happens when an AI request ends (04 §10.1, §12): `record/1`, called by the proxy in the request process.

    1. Cost (`Ket.AI.Cost.charge/4` at the `prices` the proxy resolved, zero-completion insurance, 04 §25.4) and
       the spend counters (`Ket.AI.Spend.add/5`) for the env, key, user, alias and app: counted at every log
       level, `none` included. An insured request counts as a request with 0 tokens and 0 cost.
    2. The effective log level (`Ket.AI.LogLevel.resolve/5`: env setting, `ket-log` header, script override,
       consent header). `none` stops here; `metadata` emits the `ai_requests` row; `full` also hands the raw request
       and the captured response to `Ket.AI.Observe.Writer`, which checks the user's opt-out properties, replaces
       media, redacts (`Ket.AI.Redact`), compresses and stores them. Below `full` the capture is discarded here.
       The writer also hands each row, with its redacted bodies, to the env's OTLP exports (`Ket.Otel.Export`).
    3. The row is published on the live tail stream `ai_requests` (`Ket.Ingest.Tail`, nothing without a viewer),
       then telemetry `[:ket, :ai, :observe, :recorded]` (`%{cost_micros}`, `%{env_id, request_id, log_level,
       log_level_source}`).
    4. Budget alerts (`Ket.AI.Budgets.after_request/2`, #82): thresholds crossed by this request.

  A body side over 8 MB is stored as `{"$truncated": {"bytes": n}}` (the writer's regex and zstd work stays bounded).
  Spend counters are in memory; their ClickHouse base and repair read `ai_requests`, so requests logged at `none`
  and rows the writer sheds under overload are missing from the counters after a restart (they under-count).

  `forget_user/3` (DSR) and `prune_bodies/1` (the daily lifecycle of stored body objects) are here too.
  """
  require Logger

  alias Ket.AI.{Budgets, Capture, Cost, LogLevel, Snapshot, Spend}
  alias Ket.AI.Observe.{Read, Writer}
  alias Ket.Ingest.Tail

  # shortcut: a per-side cap, not a byte budget over the writer's queue; add one if `full` envs see huge bodies
  @side_max 8 * 1_048_576

  @doc """
  Records one finished request. `r` holds the request facts (`request_id`, `ts_ms`, `env_id`, `org_id`, `key_id`,
  `key_kind`, `app_user_id`, `conversation_id`, `message_id`, `client`, `trace_id`, `span_id` (the inbound
  `traceparent` span, 12 §6.2), `properties`, `model`,
  `provider_id`, `provider_slug`, `api_type`, `upstream_model`, `ingress_format`, `egress_format`, `translated`,
  `stream`, `attempts`, `status`, `abort_action`, `error`, `error_message` (the provider's own message, scrubbed),
  `http_status`, `usage` (with `audio_seconds_in` /
  `audio_seconds_out` for realtime sessions), `usage_estimated`, `model_kind` (default `chat`),
  `finish_reason`, `prices` (`Ket.AI.Cost.prices/2`), `duration_us`, `ttft_us`, `overhead_us`, `upstream_us`,
  `app`, `origin` (`app` default, `ket_agent`, `ket_feature`, `script`), `purpose` (04 §17.2; a script's hook id),
  `script_version` / `invocation_id` (`scv_` / `inv_`, R-29 script inference) and `conv_source` (how the
  conversation was identified: `explicit`, `cache_key`, `history`); `charge` when the proxy already
  computed `Ket.AI.Cost.charge/4`), the log inputs (`log_header`,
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
        Cost.charge(r[:usage], r[:prices], r[:egress_format] || r[:ingress_format], r.status)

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
      |> unstored(r)

    {response, kind} = truncate(response(r[:response], level), r[:response_kind] || :json)

    if level != :none do
      row = r |> row(snap, user_id, cost, level, source) |> Map.merge(charge_fields(r, charge))

      request = IO.iodata_to_binary(r[:request_body] || "")

      # Ket's own callers without bodies write none, so the request shows "not stored" (has_body false)
      bodies =
        if stored?(level, request, response),
          do: %{
            request: elem(truncate(request, :json), 0),
            response: response,
            kind: kind,
            org_id: snap.env.org_id,
            project_id: snap.env.project_id,
            retention_days: snap.settings.body_retention_days,
            redact: snap.settings.redact
          }

      if Writer.running?(), do: Writer.push(row, bodies)
      Tail.publish_rows(r.env_id, "ai_requests", [tail_row(row)])
    end

    :telemetry.execute([:ket, :ai, :observe, :recorded], %{cost_micros: cost}, %{
      env_id: r.env_id,
      request_id: r.request_id,
      log_level: level,
      log_level_source: source
    })

    budget_alerts(snap, r, user_id)
    {level, source}
  end

  # last: an alert that cannot be queued must not cost the request its row
  defp budget_alerts(snap, r, user_id) do
    Budgets.after_request(snap, %{
      env_id: r.env_id,
      project_id: snap.env.project_id,
      key_id: r.key_id,
      kind: r.key_kind,
      user_id: user_id,
      alias_id: r[:alias_id],
      model: r[:model]
    })
  rescue
    e -> Logger.warning("AI budget alerts of #{r.request_id} not sent: #{Exception.message(e)}")
  end

  # "Store conversations" off (owner item 3i): no conversation bodies, so a conversation's requests keep their row only
  defp unstored({:full, _}, %{conv_store: false}), do: {:metadata, :conversation}
  defp unstored(level, _r), do: level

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

  defp stored?(:full, "", resp), do: resp not in [nil, ""]
  defp stored?(level, _request, _resp), do: level == :full

  defp response(%Capture{} = c, :full), do: c |> Capture.take() |> elem(0)

  defp response(%Capture{} = c, _level) do
    Capture.discard(c)
    nil
  end

  defp response(bin, :full) when is_binary(bin), do: bin
  defp response(_, _), do: nil

  defp truncate(bin, _kind) when is_binary(bin) and byte_size(bin) > @side_max,
    do: {~s({"$truncated":{"bytes":#{byte_size(bin)}}}), :json}

  defp truncate(bin, kind), do: {bin, kind}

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
    u = default(r[:usage], %{})

    %{
      env_id: r.env_id,
      ts: DateTime.from_unix!(r.ts_ms, :millisecond),
      request_id: r.request_id,
      conversation_id: default(r[:conversation_id], ""),
      message_id: default(r[:message_id], ""),
      user_id: user_id,
      app_user_id: default(r[:app_user_id], ""),
      key_id: r.key_id,
      key_kind: to_string(r.key_kind),
      provider_slug: default(r[:provider_slug], ""),
      provider_id: r.provider_id,
      model: default(r[:model], ""),
      alias: default(r[:alias], ""),
      alias_id: r[:alias_id],
      upstream_model: default(r.upstream_model, ""),
      route_reason: opt_string(r[:route_reason] || "direct"),
      status: to_string(r.status),
      http_status: default(r[:http_status], 0),
      error: opt_string(r[:error]),
      error_message: r[:error_message] |> opt_string() |> String.slice(0, 1000),
      stream: r[:stream] == true,
      input: default(u[:input], 0),
      output: default(u[:output], 0),
      cache_read: default(u[:cache_read], 0),
      cache_write_5m: default(u[:cache_write_5m], 0),
      cache_write_1h: default(u[:cache_write_1h], 0),
      reasoning: default(u[:reasoning], 0),
      cost_micros: cost,
      upstream_cost_micros: u[:upstream_cost_micros],
      usage_estimated: r[:usage_estimated] == true,
      latency_ms: ms(r[:duration_us]),
      ttft_ms: ms(r[:ttft_us]),
      upstream_ms: ms(r[:upstream_us]),
      overhead_us: max(default(r[:overhead_us], 0), 0),
      retention_days: snap.env.retention_days,
      api_type: opt_string(r[:api_type]),
      ingress_format: opt_string(r[:ingress_format]),
      egress_format: opt_string(r[:egress_format]),
      translated: r[:translated] == true,
      attempts: default(r[:attempts], 1),
      abort_action: opt_string(r[:abort_action]),
      finish_reason: default(r[:finish_reason], ""),
      client: default(r[:client], ""),
      trace_id: default(r[:trace_id], ""),
      span_id: default(r[:span_id], ""),
      properties: default(r[:properties], %{}),
      log_level: Atom.to_string(level),
      log_level_source: Atom.to_string(source),
      body_key: "",
      model_kind: to_string(default(r[:model_kind], :chat)),
      audio_s_in: default(u[:audio_seconds_in], 0) * 1.0,
      audio_s_out: default(u[:audio_seconds_out], 0) * 1.0,
      origin: to_string(r[:origin] || :app),
      purpose: to_string(r[:purpose] || ""),
      conv_source: to_string(r[:conv_source] || ""),
      cache_savings_micros: savings(r),
      script_version: r[:script_version],
      invocation_id: r[:invocation_id]
    }
  end

  # what the request's prompt-cache reads saved against the uncached input price (0 without prices); a usage map
  # short of the normalized keys (realtime) saves nothing rather than losing the row
  defp savings(%{usage: %{cache_read: n} = u} = r) when is_integer(n) and n > 0 do
    Cost.breakdown(u, r[:prices], r[:egress_format] || r[:ingress_format]).cache_discount
  rescue
    _ -> 0
  end

  defp savings(_r), do: 0

  defp default(v, d), do: v || d

  defp opt_string(v), do: if(v, do: to_string(v), else: "")

  # microseconds (nil = 0, negatives clamp to 0) to whole milliseconds
  defp ms(us), do: div(max(default(us, 0), 0), 1000)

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
         {:ok, n} <- delete_objects(refs),
         :ok <- Read.delete_user(env_id, user_id, opts),
         do: {:ok, n}
  end

  @doc """
  Deletes the objects of bodies past their env's `body_retention_days` and their rows (04 §12.3), run daily by
  `Ket.AI.Jobs.PruneBodies`. `{:ok, objects_deleted}`.
  """
  @spec prune_bodies(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune_bodies(opts \\ []) do
    # one cutoff for both queries: a row crossing expiry in between is not deleted without its object
    opts = Keyword.put_new(opts, :cutoff, System.os_time(:second))

    with {:ok, refs} <- Read.expired_refs(opts),
         {:ok, n} <- delete_objects(refs),
         :ok <- Read.delete_expired(opts),
         do: {:ok, n}
  end

  # a failed object delete keeps every row (the only record of its key); deletes are idempotent, so the next run
  # retries them all
  defp delete_objects(refs) do
    case Enum.reject(refs, &(Ket.Storage.delete(&1) == :ok)) do
      [] ->
        {:ok, length(refs)}

      failed ->
        {:error,
         Ket.Error.new(
           :unavailable,
           "#{length(failed)} of #{length(refs)} body objects not deleted"
         )}
    end
  end
end
