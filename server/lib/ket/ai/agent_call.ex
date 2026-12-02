defmodule Ket.AI.AgentCall do
  @moduledoc """
  The dashboard agent's in-process model call (07 §5.2, ADR-33): one OpenAI Chat Completions body (messages,
  tools, `max_tokens`, `reasoning_effort`) sent to a model alias (`ket.agent.smart` / `fast` / `small`) of an
  environment, with no HTTP hop. The alias resolves through the env AI snapshot (`Ket.AI.Snapshot`, unmapped agent
  aliases use `Ket.AI.AgentModels` defaults); each target in order is tried until one answers (a 429, a 5xx, a
  timeout or an untranslatable target moves on), the body is translated to the target's native format
  (`Ket.AI.Translate`, lenient: unsupported params drop) and the answer back to OpenAI Chat.

  Every call is one `ai_requests` row through `Ket.AI.Observe.record/1` with `origin: :ket_agent` and
  `purpose` the mode (`smart`, `fast`, `small`), so agent spend shows in Ket's AI observability and the app
  dashboards can filter it out (`ai_requests.list` `origin`); it counts toward the env's spend counters like any
  request. The response cache and guardrails are not applied (07 §5.2: disabled for agent calls). It also emits
  `[:ket, :ai, :request]` with the same `origin`/`purpose` and `agr_id` metadata.

  shortcut: non-streamed per turn (the run streams completed blocks); stream with `Ket.AI.Translate.Stream` when
  the panel wants token deltas.
  """
  require Logger

  alias Ket.AI.{
    Adapter,
    Attempt,
    Catalog,
    Cost,
    Internal,
    Observe,
    Snapshot,
    Text,
    Translate,
    Usage
  }

  alias Ket.Error

  @default_timeout_ms 120_000

  @type result :: %{
          message: map(),
          finish_reason: String.t() | nil,
          usage: map() | nil,
          cost_micros: non_neg_integer(),
          provider_id: String.t(),
          upstream_model: String.t(),
          request_id: String.t()
        }

  @doc """
  Sends `body` (OpenAI Chat, without `model`) to `model` in `env_id`. `meta`: `purpose` (the mode), `agr_id`,
  `mem_id`, `timeout_ms`. Returns the assistant `message` (OpenAI Chat: `content`, `tool_calls`) with usage and cost.
  """
  @spec chat(String.t(), String.t(), map(), map()) :: {:ok, result()} | {:error, Error.t()}
  def chat(env_id, model, body, meta) do
    snap = Snapshot.get(env_id)
    meta = Map.put(meta, :env_id, env_id)

    with {:ok, targets} <- Snapshot.resolve(snap, model, :sk) do
      try_targets(targets, snap, model, body, meta, 1)
    end
  end

  defp try_targets([t | rest], snap, model, body, meta, n) do
    t0 = System.monotonic_time(:microsecond)
    ts_ms = System.os_time(:millisecond)
    timeout = meta[:timeout_ms] || @default_timeout_ms

    case one(t, snap, body, timeout) do
      {:ok, egress, %{status: s} = resp} when s in 200..299 ->
        answer(egress, resp, t, %{
          snap: snap,
          model: model,
          meta: meta,
          n: n,
          t0: t0,
          ts_ms: ts_ms
        })

      other ->
        e = failure(other, t)
        record(%{snap: snap, model: model, meta: meta, n: n, t0: t0, ts_ms: ts_ms}, t, other, e)

        if rest != [] and
             e.code in [:rate_limited, :upstream_error, :upstream_timeout, :unsupported_feature],
           do: try_targets(rest, snap, model, body, meta, n + 1),
           else: {:error, e}
    end
  end

  defp one(t, snap, body, timeout) do
    entry = Catalog.entry(t.provider, t.upstream_model, Map.get(snap, :overrides, %{}))

    served =
      Adapter.request_formats(
        t.provider,
        :oa_chat,
        body,
        Adapter.formats(t.provider, :chat, t.upstream_model, entry && entry.data)
      )

    target = %{
      api_type: t.provider.api_type,
      upstream_model: t.upstream_model,
      slug: t.provider.slug,
      capabilities: entry && entry.data["capabilities"]
    }

    with {:ok, adapter} <- adapter(t.provider),
         {:ok, egress} <- egress(Translate.pick_format(:oa_chat, served), t),
         req = %{format: :oa_chat, body: body, stream: false},
         {:ok, %{body: up_body}} <- Translate.request(req, egress, target, :lenient),
         attempt = %Attempt{
           format: egress,
           upstream_model: t.upstream_model,
           body: up_body,
           catalog: entry && entry.data,
           op: :chat,
           stream: false
         },
         raw = Text.encode(up_body),
         {:ok, resp} <- Internal.request(adapter, t.provider, attempt, raw, timeout) do
      {:ok, egress, Map.put(resp, :request_body, raw)}
    end
  end

  defp adapter(p) do
    case Adapter.module(p) do
      {:ok, m} ->
        {:ok, m}

      :error ->
        {:error, Error.new(:unsupported_feature, "custom provider #{p.slug} needs its script")}
    end
  end

  defp egress(nil, t),
    do:
      {:error,
       Error.new(
         :unsupported_feature,
         "#{t.provider.slug} serves no chat format Ket translates to"
       )}

  defp egress(f, _t), do: {:ok, f}

  defp answer(egress, resp, t, ctx) do
    oa =
      if egress == :oa_chat,
        do: {:ok, resp.body},
        else: Translate.response(egress, :oa_chat, resp.body)

    with {:ok, raw} <- oa,
         %{"choices" => [%{"message" => %{} = msg} = choice | _]} <-
           Usage.decode(IO.iodata_to_binary(raw)) do
      {cost, request_id} = record(ctx, t, {:ok, egress, resp}, nil)

      {:ok,
       %{
         message: msg,
         finish_reason: choice["finish_reason"],
         usage: usage(egress, resp),
         cost_micros: cost,
         provider_id: t.provider.id,
         upstream_model: t.upstream_model,
         request_id: request_id
       }}
    else
      {:error, %Error{} = e} ->
        record(ctx, t, {:ok, egress, resp}, e)
        {:error, e}

      _ ->
        e = Error.new(:upstream_error, "the model answered no message")
        record(ctx, t, {:ok, egress, resp}, e)
        {:error, e}
    end
  end

  # the provider's own message (secrets scrubbed) reaches the run error, its events and the request row
  defp failure({:ok, _egress, %{status: 429} = r}, t),
    do: Adapter.upstream_failure(t.provider, 429, r.body, "the model provider is rate limiting")

  defp failure({:ok, _egress, %{status: s} = r}, t),
    do: Adapter.upstream_failure(t.provider, s, r.body, "the model answered #{s}")

  defp failure({:error, %Error{} = e}, _t), do: e

  defp usage(egress, resp) do
    {u, _} = Usage.extract(egress, resp.body)
    Usage.normalize(egress, u)
  end

  # one ai_requests row per call (07 §5.16), origin ket_agent; a recording failure never fails the run
  defp record(ctx, t, outcome, err) do
    {egress, resp} =
      case outcome do
        {:ok, egress, resp} -> {egress, resp}
        _ -> {nil, nil}
      end

    fields = fields(ctx, t, egress, resp, err)

    try do
      Observe.record(fields)
    rescue
      e ->
        Logger.warning(
          "agent AI request #{fields.request_id} not recorded: #{Exception.message(e)}"
        )
    end

    :telemetry.execute(
      [:ket, :ai, :request],
      %{duration_us: fields.duration_us, overhead_us: 0, ttft_us: nil},
      Map.merge(fields, %{
        agr_id: ctx.meta[:agr_id],
        mem_id: ctx.meta[:mem_id],
        cost_micros: fields.charge.cost
      })
    )

    {fields.charge.cost, fields.request_id}
  end

  defp status(nil, %{status: s}) when s in 200..299, do: :ok
  defp status(_err, _resp), do: :error

  defp fields(ctx, t, egress, resp, err) do
    p = t.provider
    u = resp && usage(egress, resp)
    status = status(err, resp)
    prices = Cost.prices(p, t.upstream_model)
    meta = ctx.meta

    %{
      request_id: Ket.ID.generate("air"),
      ts_ms: ctx.ts_ms,
      org_id: ctx.snap.env.org_id,
      env_id: meta.env_id,
      key_id: nil,
      key_kind: nil,
      model: ctx.model,
      alias: t[:alias],
      alias_id: t[:alias_id],
      provider_id: p.id,
      provider_slug: p.slug,
      api_type: p.api_type,
      upstream_model: t.upstream_model,
      route_reason: "alias",
      ingress_format: :oa_chat,
      egress_format: egress,
      translated: egress not in [nil, :oa_chat],
      stream: false,
      attempts: ctx.n,
      status: status,
      error: err && err.code,
      error_message: err && err.message,
      http_status: resp && resp.status,
      usage: u,
      prices: prices,
      charge: Cost.charge(u, prices, egress || :oa_chat, status),
      usage_estimated: u == nil,
      finish_reason: nil,
      duration_us: System.monotonic_time(:microsecond) - ctx.t0,
      ttft_us: nil,
      overhead_us: 0,
      properties: %{"agr_id" => meta[:agr_id] || ""},
      request_body: resp && resp.request_body,
      response: resp && resp.body,
      origin: :ket_agent,
      purpose: meta[:purpose]
    }
  end
end
