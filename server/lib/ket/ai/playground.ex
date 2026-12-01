defmodule Ket.AI.Playground do
  @moduledoc """
  The playground backend (04 §15.2, OD-14), behind Op `ai_playground.run`: one set of messages (or a rendered managed
  prompt) sent to 1–4 models side by side, each in a format its provider serves natively (OpenAI Chat first), with
  the output text, usage, latency and cache tokens per target.

  Each result is also broadcast on PubSub topic `ai_playground:<env_id>:<run_id>` as `{:ai_playground, run_id, result}` as it
  completes, then `{:ai_playground_done, run_id}`. With `stream: true` each target is streamed upstream and its text
  is broadcast as it arrives, `{:ai_playground_delta, run_id, index, text}` (as built, Milestone F: the dashboard
  reads the topic over `KetWeb.PlaygroundStream`). Every call is recorded like a proxy request (`Ket.AI.Observe.record/1`:
  spend, budgets, its `ai_requests` row at the env's log level) and ends with the `[:ket, :ai, :request]` telemetry
  event, both with `origin: :ket_feature, purpose: "playground"`.
  Guardrails do not run here: an admin testing a prompt sees raw output.
  """
  require Logger

  alias Ket.AI.{Adapter, Attempt, Cost, Internal, Observe, Prompts, Relay, Snapshot, Text, Usage}
  alias Ket.AI.SSE.Scan
  alias Ket.Error

  @max_targets 4
  @default_timeout_ms 60_000
  @max_error_body 1024 * 1024

  @doc """
  Runs `messages` (`[%{"role", "content"}]`) against each model name of `targets` in `env_id`. `params` are request
  fields in OpenAI Chat names. Returns `%{run_id, results: [...]}` in `targets` order, each result with its `index`.
  Opts: `timeout_ms`, `stream` (stream each target upstream and broadcast its text as it arrives).
  """
  @spec run(map(), String.t(), [String.t()], [map()], map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def run(target, run_id, targets, messages, params, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    stream? = Keyword.get(opts, :stream, false)

    if targets == [] or length(targets) > @max_targets do
      {:error, Error.new(:invalid_input, "targets lists 1 to #{@max_targets} models")}
    else
      snap = Snapshot.get(target.env_id)
      topic = topic(target.env_id, run_id)

      call = fn mi ->
        one(snap, target, {topic, run_id}, mi, messages, params, timeout, stream?)
      end

      results =
        targets
        |> Enum.with_index()
        |> Task.async_stream(call,
          max_concurrency: @max_targets,
          timeout: timeout + 5_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(Enum.with_index(targets))
        |> Enum.map(fn
          {{:ok, r}, _} ->
            r

          {{:exit, _}, {model, i}} ->
            model
            |> failed(Error.new(:upstream_timeout, "no answer in time"))
            |> Map.merge(%{index: i, request_id: nil})
        end)

      Phoenix.PubSub.broadcast(Ket.PubSub, topic, {:ai_playground_done, run_id})
      {:ok, %{run_id: run_id, results: results}}
    end
  end

  @doc """
  The PubSub topic of a run (01 §15): `ai_playground:<env_id>:<run_id>`, so a run id of another environment
  (client-chosen ids can repeat) is never followed from this one.
  """
  @spec topic(String.t(), String.t()) :: String.t()
  def topic(env_id, run_id), do: "ai_playground:" <> env_id <> ":" <> run_id

  defp one(snap, target, {topic, run_id}, {model, i}, messages, params, timeout, stream?) do
    r =
      snap
      |> complete(target, model, messages, params,
        timeout_ms: timeout,
        purpose: "playground",
        meta: %{playground_run_id: run_id},
        on_delta: if(stream?, do: &delta(topic, run_id, i, &1))
      )
      |> Map.put(:index, i)

    Phoenix.PubSub.broadcast(Ket.PubSub, topic, {:ai_playground, run_id, r})
    r
  end

  defp delta(topic, run_id, i, text),
    do: Phoenix.PubSub.broadcast(Ket.PubSub, topic, {:ai_playground_delta, run_id, i, text})

  @doc """
  One call of `messages` to `model` (an alias or `<provider>/<model>`) in `target`'s environment, as the playground
  makes it; also used by evals (#168). Opts: `timeout_ms` (default 60 s), `purpose` (default `playground`), `meta`
  (extra request-row metadata), `on_delta` (a `fun(text)`: stream the call upstream and hand it each piece of text as
  it arrives; without it the call is not streamed). Returns the playground result map (`ok`, `text`, `usage`,
  `cost_micros` when the provider reports it, `latency_ms`, `ttft_ms` when streamed, `request_id` of its AI request
  log row (nil when the env logs at `none`), `provider_id`, `upstream_model`, `error`).
  """
  @spec complete(map(), map(), String.t(), [map()], map(), keyword()) :: map()
  def complete(snap, target, model, messages, params, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    on_delta = Keyword.get(opts, :on_delta)
    t0 = System.monotonic_time(:microsecond)
    ts_ms = System.os_time(:millisecond)

    r =
      with {:ok, [t | _]} <- Snapshot.resolve(snap, model, :sk),
           {:ok, adapter} <- adapter(t.provider),
           {:ok, format} <- format(adapter, t),
           body = body(format, messages, params, t.upstream_model, on_delta != nil),
           attempt = %Attempt{
             format: format,
             upstream_model: t.upstream_model,
             body: body,
             op: :chat,
             stream: on_delta != nil
           },
           {:ok, resp} <-
             call(adapter, t.provider, attempt, Text.encode(body), timeout, on_delta) do
        result(model, t, format, resp, t0)
      else
        {:error, %Error{} = e} -> failed(model, e)
      end

    # the full normalized usage goes to the log and telemetry only (the proxy's shape); the result keeps the short one
    {full, r} = Map.pop(r, :full_usage)
    {t, r} = Map.pop(r, :target)
    r = Map.put(r, :request_id, Ket.ID.generate("air"))
    fields = fields(target, model, t, r, full, {t0, ts_ms}, opts)
    # the link to the request log only when the row is written (log level `none` writes none)
    r = if record(fields) == :none, do: %{r | request_id: nil}, else: r
    emit(fields)
    r
  end

  # one ai_requests row per call, like a proxy request (spend counters, budgets, log level); never fails the call
  defp record(fields) do
    fields |> Observe.record() |> elem(0)
  rescue
    e ->
      Logger.warning(
        "playground AI request #{fields.request_id} not recorded: #{Exception.message(e)}"
      )

      :none
  end

  defp call(adapter, p, a, raw, timeout, nil), do: Internal.request(adapter, p, a, raw, timeout)

  defp call(adapter, p, a, raw, timeout, on_delta),
    do: stream(adapter, p, a, raw, {timeout, on_delta}, true)

  # a streamed call: a rejected parameter is healed once, like Internal.request (04 §5.3); an error body is read whole
  defp stream(adapter, p, a, raw, {timeout, on_delta} = how, heal?) do
    with {:ok, up} <- adapter.build(p, a, raw),
         {:ok, r} <- open(up, timeout) do
      if r.status in 200..299 do
        Adapter.healed(p, a)
        read_stream(r, a.format, timeout, on_delta)
      else
        rejected(r, {adapter, p, a, raw, how, heal?})
      end
    end
  end

  defp rejected(r, {adapter, p, a, raw, {timeout, _} = how, heal?}) do
    with {:ok, body} <- error_body(r, timeout),
         do: retry(adapter, p, a, raw, how, heal?, %{status: r.status, body: body})
  end

  defp retry(adapter, p, a, raw, how, true, resp) do
    case Adapter.heal(p, a, resp.status, resp.body) do
      {:ok, healed, _warning} -> stream(adapter, p, healed, raw, how, false)
      :error -> {:ok, resp}
    end
  end

  defp retry(_adapter, _p, _a, _raw, _how, false, resp), do: {:ok, resp}

  defp open(up, timeout) do
    case Relay.open(up, ttfb_ms: timeout) do
      {:ok, r} ->
        {:ok, r}

      {:error, :timeout} ->
        {:error, Error.new(:upstream_timeout, "the provider did not answer in time")}

      {:error, _} ->
        {:error, Error.new(:upstream_error, "could not reach the provider")}
    end
  end

  defp error_body(r, timeout) do
    case Relay.read_body(r, @max_error_body, timeout) do
      {:ok, body} -> {:ok, body}
      {:error, _} -> {:error, Error.new(:upstream_error, "the provider closed the connection")}
    end
  end

  # the SSE bytes go through the proxy's scanner (usage, finish reason, first token); whole lines are turned into
  # text by Text.sse_output and handed to `on_delta`
  defp read_stream(r, format, timeout, on_delta) do
    acc = %{scan: Scan.new(format), tail: "", text: []}

    fun = fn
      {:data, bin}, acc ->
        {lines, tail} = split_lines(acc.tail <> bin)
        delta = if lines == "", do: "", else: Text.sse_output(format, lines)
        if delta != "", do: on_delta.(delta)

        {:cont,
         %{
           acc
           | scan: Scan.feed(acc.scan, bin, System.monotonic_time(:microsecond)),
             tail: tail,
             text: [acc.text | delta]
         }}

      :ping, acc ->
        {:cont, acc}
    end

    case Relay.stream(r, acc, fun, idle_ms: timeout) do
      {:ok, acc} ->
        # a last line without its newline is complete once the stream ends
        last = if acc.tail == "", do: "", else: Text.sse_output(format, acc.tail <> "\n")
        if last != "", do: on_delta.(last)

        {:ok,
         %{
           status: r.status,
           scan: Scan.finish(acc.scan),
           text: IO.iodata_to_binary([acc.text | last])
         }}

      {:error, :timeout, _} ->
        {:error, Error.new(:upstream_timeout, "the provider stopped streaming")}

      _ ->
        {:error, Error.new(:upstream_error, "the provider closed the stream")}
    end
  end

  @doc false
  # the whole lines of `buf` and the unfinished rest
  def split_lines(buf) do
    case :binary.matches(buf, "\n") do
      [] ->
        {"", buf}

      ms ->
        {p, 1} = List.last(ms)
        {binary_part(buf, 0, p + 1), binary_part(buf, p + 1, byte_size(buf) - p - 1)}
    end
  end

  # Gemini bodies carry neither model nor stream (both are in the path)
  defp body(:gm_gen, messages, params, _model, _stream?),
    do: Prompts.to_format(:gm_gen, messages, params, %{})

  defp body(format, messages, params, model, stream?),
    do:
      format
      |> Prompts.to_format(messages, params, %{"stream" => stream?})
      |> Map.put("model", model)

  defp adapter(p) do
    case Adapter.module(p) do
      {:ok, m} ->
        {:ok, m}

      :error ->
        {:error,
         Error.new(:no_healthy_target, "custom provider #{p.slug} needs its script (#139)")}
    end
  end

  # shortcut: playground bodies are built natively per target; translation (#74) will let OpenAI Chat go anywhere
  defp format(adapter, t) do
    served = adapter.formats(t.provider, :chat, t.upstream_model)

    case Enum.find([:oa_chat, :an_msg, :gm_gen, :oa_resp], &(&1 in served)) do
      nil -> {:error, Error.new(:unsupported_feature, "#{t.provider.slug} serves no chat format")}
      f -> {:ok, f}
    end
  end

  defp result(model, t, format, %{scan: scan, text: text} = resp, t0) do
    model
    |> base(t, format, resp.status, Scan.usage(scan), t0)
    |> Map.merge(%{
      ok: true,
      text: text,
      finish_reason: scan.finish,
      error: nil,
      ttft_ms: scan.first_token_at && div(scan.first_token_at - t0, 1000)
    })
  end

  defp result(model, t, format, %{status: s, body: body}, t0) do
    {u, finish} = Usage.extract(format, body)
    base = base(model, t, format, s, Usage.normalize(format, u), t0)

    if s in 200..299 do
      text =
        case Usage.decode(body) do
          %{} = d -> Text.output(format, d)
          _ -> ""
        end

      Map.merge(base, %{ok: true, text: text, finish_reason: finish, error: nil})
    else
      Map.merge(base, %{
        ok: false,
        text: nil,
        finish_reason: nil,
        error: %{
          code: "upstream_error",
          message:
            Adapter.upstream_failure(t.provider, s, body, "the provider answered #{s}").message
        }
      })
    end
  end

  defp base(model, t, format, s, usage, t0) do
    %{
      model: model,
      provider_id: t.provider.id,
      upstream_model: t.upstream_model,
      format: Atom.to_string(format),
      status: s,
      latency_ms: div(System.monotonic_time(:microsecond) - t0, 1000),
      ttft_ms: nil,
      usage:
        usage &&
          Map.take(usage, [
            :input,
            :output,
            :cache_read,
            :cache_write_5m,
            :cache_write_1h,
            :reasoning
          ]),
      cost_micros: usage && usage.upstream_cost_micros,
      full_usage: usage,
      target: t
    }
  end

  defp failed(model, %Error{} = e),
    do: %{
      model: model,
      provider_id: nil,
      upstream_model: nil,
      format: nil,
      status: e.status,
      latency_ms: nil,
      ttft_ms: nil,
      usage: nil,
      cost_micros: nil,
      ok: false,
      text: nil,
      finish_reason: nil,
      error: %{code: Atom.to_string(e.code), message: e.message}
    }

  # the request facts `Ket.AI.Observe.record/1` and the `[:ket, :ai, :request]` event take; `t` is nil when the
  # call failed before an answer (no provider row then)
  defp fields(target, model, t, r, usage, {t0, ts_ms}, opts) do
    format = r.format && String.to_existing_atom(r.format)
    status = if(r.ok, do: :ok, else: :error)
    prices = t && Cost.prices(t.provider, t.upstream_model)
    meta = Keyword.get(opts, :meta, %{})

    Map.merge(
      %{
        request_id: r.request_id,
        ts_ms: ts_ms,
        org_id: target.org_id,
        env_id: target.env_id,
        key_id: nil,
        key_kind: nil,
        model: model,
        alias: t && t[:alias],
        alias_id: t && t[:alias_id],
        provider_id: r.provider_id,
        provider_slug: t && t.provider.slug,
        api_type: t && t.provider.api_type,
        upstream_model: r.upstream_model,
        ingress_format: :oa_chat,
        egress_format: format,
        translated: false,
        stream: Keyword.get(opts, :on_delta) != nil,
        attempts: 1,
        abort_action: nil,
        usage: usage,
        prices: prices,
        charge: Cost.charge(usage, prices, format || :oa_chat, status),
        usage_estimated: usage == nil,
        finish_reason: r.finish_reason,
        error: r.error && r.error.code,
        error_message: r.error && r.error.message,
        status: status,
        http_status: r.status,
        duration_us: System.monotonic_time(:microsecond) - t0,
        ttft_us: r.ttft_ms && r.ttft_ms * 1000,
        overhead_us: 0,
        cache_status: :none,
        saved_usage: nil,
        guardrail_flags: [],
        prompt_version_id: nil,
        properties: Map.new(meta, fn {k, v} -> {to_string(k), to_string(v)} end),
        origin: :ket_feature,
        purpose: Keyword.get(opts, :purpose, "playground")
      },
      meta
    )
  end

  defp emit(fields) do
    :telemetry.execute(
      [:ket, :ai, :request],
      Map.take(fields, [:duration_us, :overhead_us, :ttft_us]),
      Map.drop(fields, [:duration_us, :overhead_us, :ttft_us, :ts_ms, :prices, :charge])
    )
  end
end
