defmodule Ket.AI.Internal do
  @moduledoc """
  Ket's own upstream calls for proxy features (#167): embeddings for the semantic cache (04 §8.8, §25.8) and the
  moderation endpoint or a classifier chat model for guardrails (§14). The model is resolved in the env AI snapshot
  like a client request with `sk` rights (an alias, or a `<provider>/<model>` name with direct access on) and the
  call is non-streamed, in a format the target serves natively. Each call is recorded by `record/1`
  (`origin: :ket_feature`, `purpose`), so it has its `ai_requests` row and counts toward the environment's spend.

  `record/1` is the one recorder of every built-in caller outside the proxy (guardrails, semantic cache, feedback
  triage, report narratives here; decide, the satisfaction judge, batches, videos and the playground on their own
  calls): a caller of `request/5` records its call itself.

  `who` is `%{org_id, env_id, purpose}` and optional `properties` (the caller's ids, on the row).
  """
  require Logger

  alias Ket.AI.{Adapter, Attempt, Catalog, Cost, Observe, Relay, Snapshot, Text, Usage}
  alias Ket.Error

  @max_body 8 * 1024 * 1024

  @doc "Embeds `inputs` (strings) with the embedding model `model`: one vector per input, in order."
  @spec embed(map(), map(), String.t(), [String.t()], pos_integer()) ::
          {:ok, [[float()]]} | {:error, Error.t()}
  def embed(snap, who, model, inputs, timeout) do
    t0 = now_us()

    result =
      with {:ok, ts} <- Snapshot.resolve(snap, model, :sk),
           {:ok, t, format} <- pick(ts, :embedding, [:oa_embed, :gm_embed], snap),
           body = %{"model" => t.upstream_model, "input" => inputs},
           {:ok, resp} <- upstream(t, format, body, timeout) do
        {resp, t, format, vectors(format, t, resp, length(inputs)), body}
      end

    finish(result, who, model, t0)
  end

  @doc """
  The OpenAI moderation endpoint (`POST <base_url>/moderations`) of `model`'s target (an `openai` or `openrouter`
  provider): one `%{flagged, scores}` per input.
  """
  @spec moderate(map(), map(), String.t(), [String.t()], pos_integer()) ::
          {:ok, [%{flagged: boolean(), scores: %{String.t() => number()}}]} | {:error, Error.t()}
  def moderate(snap, who, model, inputs, timeout) do
    t0 = now_us()

    result =
      with {:ok, [t | _]} <- Snapshot.resolve(snap, model, :sk),
           :ok <- moderation_api(t),
           body = %{"model" => t.upstream_model, "input" => inputs},
           {:ok, up} <-
             Adapter.post(
               t.provider,
               Adapter.join(t.provider.base_url, "/moderations"),
               [],
               body,
               false
             ),
           {:ok, resp} <- call(up, timeout) do
        {resp, t, :oa_moderation, moderations(resp), body}
      end

    finish(result, who, model, t0)
  end

  @doc """
  The assistant text of a chat model `model` asked `user` under `system` (a classifier call). `max_tokens` (default
  64) bounds the answer; feedback triage (06 §3.4) asks for a JSON list and passes more.
  """
  @spec classify(map(), map(), String.t(), String.t(), String.t(), pos_integer(), pos_integer()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def classify(snap, who, model, system, user, timeout, max_tokens \\ 64) do
    t0 = now_us()

    result =
      with {:ok, ts} <- Snapshot.resolve(snap, model, :sk),
           {:ok, t, format} <- pick(ts, :chat, [:oa_chat, :an_msg, :gm_gen, :oa_resp], snap),
           body = chat_body(format, t.upstream_model, system, user, max_tokens),
           {:ok, resp} <- upstream(t, format, body, timeout) do
        {resp, t, format, text(format, resp), body}
      end

    finish(result, who, model, t0)
  end

  # --- helpers ----------------------------------------------------------------------------------------------------

  # the first target whose adapter serves one of `formats` for `kind` natively
  defp pick(ts, kind, formats, snap) do
    overrides = Map.get(snap, :overrides, %{})

    found =
      Enum.find_value(ts, fn t ->
        entry = Catalog.entry(t.provider, t.upstream_model, overrides)
        served = Adapter.formats(t.provider, kind, t.upstream_model, entry && entry.data)
        f = Enum.find(formats, &(&1 in served))
        if f, do: {:ok, t, f}
      end)

    found ||
      {:error,
       Error.new(
         :unsupported_feature,
         "#{hd(ts).provider.slug} serves no #{kind} format Ket can call"
       )}
  end

  defp moderation_api(%{provider: %{api_type: t}}) when t in [:openai, :openrouter], do: :ok

  defp moderation_api(t),
    do:
      {:error,
       Error.new(
         :unsupported_feature,
         "#{t.provider.slug} (#{t.provider.api_type}) has no moderation endpoint; use a classifier chat model"
       )}

  defp chat_body(:gm_gen, _model, system, user, max),
    do: %{
      "systemInstruction" => %{"parts" => [%{"text" => system}]},
      "contents" => [%{"role" => "user", "parts" => [%{"text" => user}]}],
      "generationConfig" => %{"temperature" => 0, "maxOutputTokens" => max}
    }

  defp chat_body(:an_msg, model, system, user, max),
    do: %{
      "model" => model,
      "system" => system,
      "messages" => [%{"role" => "user", "content" => user}],
      "max_tokens" => max,
      "temperature" => 0
    }

  defp chat_body(:oa_resp, model, system, user, max),
    do: %{
      "model" => model,
      "instructions" => system,
      "input" => user,
      "max_output_tokens" => max,
      "store" => false
    }

  defp chat_body(_oa_chat, model, system, user, max),
    do: %{
      "model" => model,
      "messages" => [
        %{"role" => "system", "content" => system},
        %{"role" => "user", "content" => user}
      ],
      "max_tokens" => max,
      "temperature" => 0,
      "stream" => false
    }

  defp upstream(t, format, body, timeout) do
    with {:ok, adapter} <- adapter(t.provider) do
      attempt = %Attempt{format: format, upstream_model: t.upstream_model, body: body}
      request(adapter, t.provider, attempt, Text.encode(body), timeout)
    end
  end

  @doc false
  # build and one non-streamed call, retried once when the adapter can heal a rejected param (04 §5.3,
  # `Ket.AI.Adapter.heal/4`); shared with the agent, the decider, the judge and the playground, which record
  # their call (`record/1`, the agent `Observe.record/1`)
  @spec request(module(), map(), Attempt.t(), iodata(), pos_integer()) ::
          {:ok, %{status: pos_integer(), body: binary()}} | {:error, Error.t()}
  def request(adapter, p, %Attempt{} = a, raw, timeout) do
    with {:ok, up} <- adapter.build(p, a, raw),
         {:ok, resp} <- call(up, timeout),
         do: healed(adapter, p, a, raw, timeout, resp)
  end

  defp healed(adapter, p, a, raw, timeout, resp) do
    case Adapter.heal(p, a, resp.status, resp.body) do
      {:ok, healed, _warning} ->
        with {:ok, up} <- adapter.build(p, healed, raw),
             {:ok, resp} <- call(up, timeout),
             do: saved(p, healed, resp)

      :error ->
        {:ok, resp}
    end
  end

  # a healed call that succeeded keeps its correction (`Ket.AI.ParamCorrections`)
  defp saved(p, healed, resp) do
    if resp.status in 200..299, do: Adapter.healed(p, healed)
    {:ok, resp}
  end

  defp adapter(p) do
    case Adapter.module(p) do
      {:ok, m} ->
        {:ok, m}

      :error ->
        {:error, Error.new(:unsupported_feature, "custom provider #{p.slug} needs its script")}
    end
  end

  @doc false
  # one non-streamed upstream call (shared with the playground)
  @spec call(Adapter.request(), pos_integer()) ::
          {:ok, %{status: pos_integer(), body: binary()}} | {:error, Error.t()}
  def call(up, timeout) do
    case Relay.open(up, ttfb_ms: timeout) do
      {:ok, r} ->
        case Relay.read_body(r, @max_body, timeout) do
          {:ok, body} ->
            {:ok, %{status: r.status, body: body}}

          {:error, :timeout} ->
            {:error, Error.new(:upstream_timeout, "the provider did not finish in time")}

          {:error, _} ->
            {:error, Error.new(:upstream_error, "the provider closed the connection")}
        end

      {:error, :timeout} ->
        {:error, Error.new(:upstream_timeout, "the provider did not answer in time")}

      {:error, _} ->
        {:error, Error.new(:upstream_error, "could not reach the provider")}
    end
  end

  defp vectors(_format, _t, %{status: s}, _n) when s not in 200..299,
    do: {:error, Error.new(:upstream_error, "the embedding model answered #{s}")}

  defp vectors(format, t, %{body: body}, n) do
    body =
      if format == :gm_embed,
        do:
          elem(
            Adapter.translate_response(:gm_embed, body, %{
              model: t.upstream_model,
              est_input_tokens: 0
            }),
            0
          ),
        else: body

    case Usage.decode(body) do
      %{"data" => data} when is_list(data) and length(data) == n ->
        vs =
          data
          |> Enum.sort_by(&(&1["index"] || 0))
          |> Enum.map(& &1["embedding"])

        if Enum.all?(vs, &vector?/1),
          do: {:ok, vs},
          else:
            {:error, Error.new(:upstream_error, "the embedding model answered no float vectors")}

      _ ->
        {:error, Error.new(:upstream_error, "the embedding model answered no embeddings")}
    end
  end

  defp vector?([_ | _] = v), do: Enum.all?(v, &is_number/1)
  defp vector?(_), do: false

  defp moderations(%{status: s}) when s not in 200..299,
    do: {:error, Error.new(:upstream_error, "the moderation endpoint answered #{s}")}

  defp moderations(%{body: body}) do
    case Usage.decode(body) do
      %{"results" => rs} when is_list(rs) ->
        {:ok,
         Enum.map(rs, fn r ->
           scores =
             for {k, v} <- r["category_scores"] || %{}, is_number(v), into: %{}, do: {k, v}

           %{flagged: r["flagged"] == true, scores: scores}
         end)}

      _ ->
        {:error, Error.new(:upstream_error, "the moderation endpoint answered no results")}
    end
  end

  defp text(_format, %{status: s}) when s not in 200..299,
    do: {:error, Error.new(:upstream_error, "the classifier model answered #{s}")}

  defp text(format, %{body: body}) do
    case Usage.decode(body) do
      %{} = d -> {:ok, Text.output(format, d)}
      _ -> {:error, Error.new(:upstream_error, "the classifier model answered no JSON")}
    end
  end

  defp finish({resp, t, format, value, body}, who, model, t0) do
    emit(who, model, t, {format, body}, resp, value, t0)
    value
  end

  defp finish({:error, _} = e, who, model, t0) do
    emit(who, model, nil, {nil, nil}, nil, e, t0)
    e
  end

  defp emit(who, model, t, {format, body}, resp, value, t0) do
    {usage, finish} = usage(resp, format)
    err = error_code(value)

    if(body, do: bodies(body, {:ok, resp}), else: %{})
    |> Map.merge(%{
      target: t,
      duration_us: now_us() - t0,
      org_id: who[:org_id],
      env_id: who[:env_id],
      model: model,
      model_kind: if(format in [:oa_embed, :gm_embed], do: :embedding, else: :chat),
      ingress_format: format,
      egress_format: format,
      attempts: if(t, do: 1, else: 0),
      usage: usage,
      usage_estimated: false,
      finish_reason: finish,
      error: err,
      error_message: error_message(value),
      status: if(err, do: :error, else: :ok),
      http_status: resp && resp.status,
      properties: who[:properties] || %{},
      purpose: who[:purpose]
    })
    |> record()
  end

  @doc false
  # the bodies `record/1` stores at log level `full`: the encoded upstream request and the answer, if one came
  @spec bodies(term(), term()) :: map()
  def bodies(body, {:ok, %{body: b}}), do: %{request_body: Text.encode(body), response: b}
  def bodies(body, _resp), do: %{request_body: Text.encode(body)}

  @doc """
  Records one call a Ket feature made outside the proxy, like a proxy request: `Ket.AI.Observe.record/1` (its
  `ai_requests` row at the env's log level, the spend counters, budget alerts), then the `[:ket, :ai, :request]`
  telemetry event. `fields` are `Observe.record/1`'s; also `target` (a resolved snapshot target: provider, upstream
  model, alias and catalog prices come from it) and `duration_us`. Defaults: a new `air_` `request_id`, `ts_ms` =
  now minus the duration, no key, `origin: :ket_feature`, the charge at the target's prices. Property values are
  stringified. A failure to record never fails the call (logged, `:none`). Returns the effective log level.
  """
  @spec record(map()) :: Ket.AI.LogLevel.level()
  def record(fields) do
    {t, fields} = Map.pop(fields, :target)
    duration = fields[:duration_us] || 0

    fields =
      %{
        request_id: Ket.ID.generate("air"),
        ts_ms: System.os_time(:millisecond) - div(duration, 1000),
        key_id: nil,
        key_kind: nil,
        provider_id: nil,
        upstream_model: nil,
        translated: false,
        stream: false,
        abort_action: nil,
        cache_status: :none,
        saved_usage: nil,
        guardrail_flags: [],
        prompt_version_id: nil,
        overhead_us: 0,
        ttft_us: nil,
        origin: :ket_feature
      }
      |> Map.merge(target_fields(t))
      |> Map.merge(fields)
      |> Map.update(:properties, %{}, &Map.new(&1, fn {k, v} -> {to_string(k), to_string(v)} end))

    fields =
      Map.put_new_lazy(fields, :charge, fn ->
        Cost.charge(
          fields[:usage],
          fields[:prices],
          fields[:egress_format] || fields[:ingress_format],
          fields.status
        )
      end)

    level = observe(fields)

    :telemetry.execute(
      [:ket, :ai, :request],
      Map.take(fields, [:duration_us, :overhead_us, :ttft_us]),
      Map.drop(fields, [:duration_us, :overhead_us, :ttft_us, :ts_ms, :prices, :charge])
    )

    level
  end

  defp observe(fields) do
    fields |> Observe.record() |> elem(0)
  rescue
    e ->
      Logger.warning(
        "AI request #{fields.request_id} (#{fields[:purpose]}) not recorded: #{Exception.message(e)}"
      )

      :none
  end

  defp target_fields(nil), do: %{}

  defp target_fields(t) do
    %{
      alias: t[:alias],
      alias_id: t[:alias_id],
      provider_id: t.provider.id,
      provider_slug: t.provider.slug,
      api_type: t.provider.api_type,
      upstream_model: t.upstream_model,
      prices: Cost.prices(t.provider, t.upstream_model)
    }
  end

  defp usage(nil, _format), do: {nil, nil}
  defp usage(_resp, :oa_moderation), do: {nil, nil}

  defp usage(resp, format) do
    {u, f} = Usage.extract(format, resp.body)
    {Usage.normalize(format, u), f}
  end

  defp error_code({:error, %Error{code: c}}), do: c
  defp error_code(_value), do: nil

  defp error_message({:error, %Error{message: m}}), do: m
  defp error_message(_value), do: nil

  defp now_us, do: System.monotonic_time(:microsecond)
end
