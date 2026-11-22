defmodule Ket.AI.Playground do
  @moduledoc """
  The playground backend (04 §15.2, OD-14), behind Op `ai_playground.run`: one set of messages (or a rendered managed
  prompt) sent to 1–4 models side by side, each non-streamed in a format its provider serves natively (OpenAI Chat
  first), with the output text, usage, latency and cache tokens per target.

  Each result is also broadcast on PubSub topic `ai_playground:<run_id>` as `{:ai_playground, run_id, result}` as it
  completes, then `{:ai_playground_done, run_id}`, for the dashboard channel (track F). Every call ends with the
  `[:ket, :ai, :request]` telemetry event with `origin: :ket_feature, purpose: "playground"`, so it counts toward the
  environment's spend like any request. Guardrails do not run here: an admin testing a prompt sees raw output.
  """
  alias Ket.AI.{Adapter, Attempt, Prompts, Relay, Snapshot, Text, Usage}
  alias Ket.Error

  @max_targets 4
  @default_timeout_ms 60_000
  @max_body 8 * 1024 * 1024

  @doc """
  Runs `messages` (`[%{"role", "content"}]`) against each model name of `targets` in `env_id`. `params` are request
  fields in OpenAI Chat names. Returns `%{run_id, results: [...]}` in `targets` order.
  """
  @spec run(map(), String.t(), [String.t()], [map()], map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def run(target, run_id, targets, messages, params, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    if targets == [] or length(targets) > @max_targets do
      {:error, Error.new(:invalid_input, "targets lists 1 to #{@max_targets} models")}
    else
      snap = Snapshot.get(target.env_id)

      results =
        targets
        |> Task.async_stream(&one(snap, target, run_id, &1, messages, params, timeout),
          max_concurrency: @max_targets,
          timeout: timeout + 5_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(targets)
        |> Enum.map(fn
          {{:ok, r}, _model} -> r
          {{:exit, _}, model} -> failed(model, Error.new(:upstream_timeout, "no answer in time"))
        end)

      Phoenix.PubSub.broadcast(Ket.PubSub, topic(run_id), {:ai_playground_done, run_id})
      {:ok, %{run_id: run_id, results: results}}
    end
  end

  @doc "The PubSub topic of a run (01 §15: `ai_playground:<run_id>`)."
  def topic(run_id), do: "ai_playground:" <> run_id

  defp one(snap, target, run_id, model, messages, params, timeout) do
    r =
      complete(snap, target, model, messages, params,
        timeout_ms: timeout,
        purpose: "playground",
        meta: %{playground_run_id: run_id}
      )

    Phoenix.PubSub.broadcast(Ket.PubSub, topic(run_id), {:ai_playground, run_id, r})
    r
  end

  @doc """
  One non-streamed call of `messages` to `model` (an alias or `<provider>/<model>`) in `target`'s environment, as
  the playground makes it; also used by evals (#168). Opts: `timeout_ms` (default 60 s), `purpose` (default
  `playground`), `meta` (extra request-row metadata). Returns the playground result map (`ok`, `text`, `usage`,
  `cost_micros` when the provider reports it, `latency_ms`, `provider_id`, `upstream_model`, `error`).
  """
  @spec complete(map(), map(), String.t(), [map()], map(), keyword()) :: map()
  def complete(snap, target, model, messages, params, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    t0 = System.monotonic_time(:microsecond)

    r =
      with {:ok, [t | _]} <- Snapshot.resolve(snap, model, :sk),
           {:ok, adapter} <- adapter(t.provider),
           {:ok, format} <- format(adapter, t),
           body = body(format, messages, params, t.upstream_model),
           attempt = %Attempt{
             format: format,
             upstream_model: t.upstream_model,
             body: body,
             op: :chat,
             stream: false
           },
           {:ok, up} <- adapter.build(t.provider, attempt, Text.encode(body)),
           {:ok, resp} <- call(up, timeout) do
        result(model, t, format, resp, t0)
      else
        {:error, %Error{} = e} -> failed(model, e)
      end

    emit(target, model, r, t0, opts)
    r
  end

  # Gemini bodies carry neither model nor stream (both are in the path)
  defp body(:gm_gen, messages, params, _model),
    do: Prompts.to_format(:gm_gen, messages, params, %{})

  defp body(format, messages, params, model),
    do:
      format
      |> Prompts.to_format(messages, params, %{"stream" => false})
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

  defp call(up, timeout) do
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

  defp result(model, t, format, %{status: s, body: body}, t0) do
    {u, finish} = Usage.extract(format, body)
    usage = Usage.normalize(format, u)
    ms = div(System.monotonic_time(:microsecond) - t0, 1000)

    base = %{
      model: model,
      provider_id: t.provider.id,
      upstream_model: t.upstream_model,
      format: Atom.to_string(format),
      status: s,
      latency_ms: ms,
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
      cost_micros: usage && usage.upstream_cost_micros
    }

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
        error: %{code: "upstream_error", message: "the provider answered #{s}"}
      })
    end
  end

  defp failed(model, %Error{} = e),
    do: %{
      model: model,
      provider_id: nil,
      upstream_model: nil,
      format: nil,
      status: e.status,
      latency_ms: nil,
      usage: nil,
      cost_micros: nil,
      ok: false,
      text: nil,
      finish_reason: nil,
      error: %{code: Atom.to_string(e.code), message: e.message}
    }

  defp emit(target, model, r, t0, opts) do
    :telemetry.execute(
      [:ket, :ai, :request],
      %{duration_us: System.monotonic_time(:microsecond) - t0, overhead_us: 0, ttft_us: nil},
      Map.merge(
        %{
          request_id: Ket.ID.generate("air"),
          org_id: target.org_id,
          env_id: target.env_id,
          key_id: nil,
          key_kind: nil,
          model: model,
          provider_id: r.provider_id,
          api_type: nil,
          upstream_model: r.upstream_model,
          ingress_format: :oa_chat,
          egress_format: r.format && String.to_existing_atom(r.format),
          translated: false,
          stream: false,
          attempts: 1,
          abort_action: nil,
          usage: r.usage,
          usage_estimated: false,
          finish_reason: r.finish_reason,
          error: r.error && r.error.code,
          status: if(r.ok, do: :ok, else: :error),
          http_status: r.status,
          cache_status: :none,
          saved_usage: nil,
          guardrail_flags: [],
          prompt_version_id: nil,
          origin: :ket_feature,
          purpose: Keyword.get(opts, :purpose, "playground")
        },
        Keyword.get(opts, :meta, %{})
      )
    )
  end
end
