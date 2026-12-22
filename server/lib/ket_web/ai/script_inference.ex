defmodule KetWeb.AI.ScriptInference do
  @moduledoc """
  Direct model inference from scripts (R-29, 03 §5.4 #28 and §7, 04 §16.1): the bridge ops `ai.inference`
  (`ctx.textModelInference`, `ctx.embeddingModelInference`) and `ai.complete` (the simple form, built on it).

  Each call is one non-streamed request through the AI proxy's own lifecycle (`KetWeb.AI.Proxy.call/5`), in process
  and with no HTTP hop: routing (stages 1, 2 and 4b to 7), budgets and rate limits (counted against the env and,
  when the invocation has a user, that user), guardrails, translation (dropped and clamped params are listed in
  `ket.droppedParams` / `ket.clampedParams`) and the `ai_requests` row with `origin: script`, `purpose` = the hook
  id, `script_version` and `invocation_id`. The environment's `sk` rights apply (aliases, or `<provider>/<model>`
  with direct access on). Script-origin requests never run AI script hooks or open conversations
  (`Ket.AI.Router`), and both ops are refused inside `ai.provider.*` hooks (reason `recursion`).

  The timeout is `timeout_ms`, capped by the invocation's remaining deadline minus 10 ms and by 120 s (10 min for a
  durable hook); it is the proxy's `ket-timeout-ms`, so the upstream call is cancelled at it and its usage recorded.
  Errors map to the 03 §7 `KetError` codes.
  """
  alias Ket.AI.Formats
  alias Ket.Error
  alias KetWeb.AI.Proxy

  @kinds %{
    "chat" => {:oa_chat, "/ai/v1/chat/completions"},
    "embeddings" => {:oa_embed, "/ai/v1/embeddings"}
  }
  @margin_ms 10
  @sync_cap_ms 120_000
  @durable_cap_ms 600_000
  # the process running the proxy gets this long past the proxy's own timeout before it is stopped
  @slack_ms 5_000
  @roles ~w(system developer user assistant tool function)

  @doc """
  Bridge op `ai.inference`: `{kind: "chat" | "embeddings", model, body, timeout_ms?}` → the OpenAI response object
  (`chat.completion` or the embeddings `list`) plus `ket` meta (`requestId`, `model`, `provider`, `upstreamModel`,
  `costMicros`, `droppedParams`, `clampedParams`, `warnings`).
  """
  @spec inference(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def inference(call, args) do
    with :ok <- not_provider(call),
         {:ok, {format, path}} <- kind(args["kind"]),
         {:ok, model} <- model(args["model"]),
         {:ok, body} <- body(args["kind"], args["body"]),
         {:ok, timeout} <- timeout(call, args["timeout_ms"]) do
      call
      |> run(format, path, Map.put(body, "model", model), timeout)
      |> answer()
    end
  end

  @doc """
  Bridge op `ai.complete`: `{model_alias, messages, params: {max_tokens?, temperature?, reasoning_effort?,
  timeout_ms?}}` → `{text, usage}` (`usage` in the script `Usage` shape), on the `ai.inference` path.
  """
  @spec complete(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def complete(call, args) do
    params = if is_map(args["params"]), do: args["params"], else: %{}

    body =
      params
      |> Map.take(~w(max_tokens temperature reasoning_effort))
      |> Map.reject(fn {_k, v} -> v == nil end)
      |> Map.put("messages", args["messages"])

    req = %{
      "kind" => "chat",
      "model" => args["model_alias"],
      "body" => body,
      "timeout_ms" => params["timeout_ms"]
    }

    with {:ok, r} <- inference(call, req) do
      {:ok, %{text: text(r["choices"]), usage: usage(r["usage"], r["ket"])}}
    end
  end

  # --- validation ---------------------------------------------------------------------------------------------------

  defp not_provider(call) do
    if String.starts_with?(to_string(call[:family] || call[:hook] || ""), "ai.provider."),
      do:
        {:error,
         Error.new(
           :forbidden,
           "model inference is not available inside ai.provider hooks (it would recurse)",
           %{reason: "recursion"}
         )},
      else: :ok
  end

  defp kind(k) do
    case Map.fetch(@kinds, k) do
      {:ok, v} -> {:ok, v}
      :error -> invalid("kind must be chat or embeddings")
    end
  end

  defp model(m) when is_binary(m) and m != "" and byte_size(m) <= 512, do: {:ok, m}

  # a ModelRef as sent by a client other than the shim: its late-bound placeholder id, else its alias
  defp model(%{"id" => m}) when is_binary(m), do: model(m)
  defp model(%{"alias" => m}) when is_binary(m), do: model(m)
  defp model(_), do: invalid("model must be a model id, an alias or a ModelRef")

  defp body(_kind, %{"stream" => true}),
    do: invalid("streaming is not available to scripts (stream: true)", "stream")

  defp body("chat", %{"messages" => [_ | _] = msgs} = b) do
    if Enum.all?(msgs, &message?/1),
      do: {:ok, b},
      else: invalid("every message needs a role (#{Enum.join(@roles, ", ")})")
  end

  defp body("chat", %{}), do: invalid("a chat body needs a non-empty messages list")

  defp body("embeddings", %{"input" => i} = b) when is_binary(i) or is_list(i), do: {:ok, b}
  defp body("embeddings", %{}), do: invalid("an embeddings body needs input (a string or a list)")
  defp body(_kind, _b), do: invalid("body must be a JSON object")

  defp message?(%{"role" => r}), do: r in @roles
  defp message?(_), do: false

  defp timeout(call, ms) when is_nil(ms) or (is_integer(ms) and ms > 0) do
    cap = if call[:variant] == :durable, do: @durable_cap_ms, else: @sync_cap_ms

    left =
      case call[:deadline_mono_ms] do
        d when is_integer(d) -> d - System.monotonic_time(:millisecond) - @margin_ms
        _ -> cap
      end

    t = Enum.min([ms || cap, left, cap])

    if t > 0,
      do: {:ok, t},
      else:
        {:error,
         Error.new(:deadline_exceeded, "no time is left in this invocation for a model call")}
  end

  defp timeout(_call, _ms), do: invalid("timeout_ms must be a positive integer")

  defp invalid(msg, reason \\ nil),
    do: {:error, Error.new(:invalid_input, msg, if(reason, do: %{reason: reason}, else: %{}))}

  # --- the proxy call -----------------------------------------------------------------------------------------------

  defp run(call, format, path, body, timeout) do
    rid = Ket.ID.generate("air")

    auth = %{
      kind: :sk,
      env_id: call.env_id,
      org_id: call.org_id,
      key_id: nil,
      origin: :script,
      purpose: call[:hook],
      script_version: call[:scv_id],
      invocation_id: call[:inv]
    }

    conn =
      :post
      |> Plug.Test.conn(path, Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("ket-timeout-ms", Integer.to_string(timeout))
      |> user(call[:app_user])

    # in its own process so the in-memory conn's messages stay there; Task.async links, so a crash is caught in the
    # task (an exit would kill the bridge request) and becomes a 500, with no unscrubbed crash report of the prompt
    task =
      Task.async(fn ->
        try do
          c = Proxy.call(conn, auth, format, [], rid)
          {c.status, c.resp_headers, c.resp_body || ""}
        catch
          _kind, _reason -> {500, [], ""}
        end
      end)

    case Task.yield(task, timeout + @slack_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, resp} -> {resp, rid}
      _ -> {:timeout, rid}
    end
  end

  defp user(conn, app) when is_binary(app) and app != "",
    do: Plug.Conn.put_req_header(conn, "ket-user-id", app)

  defp user(conn, _app), do: conn

  # --- the answer ---------------------------------------------------------------------------------------------------

  defp answer({:timeout, _rid}),
    do: {:error, Error.new(:deadline_exceeded, "the model did not answer in time")}

  defp answer({{status, headers, body}, rid}) when status in 200..299 do
    case Jason.decode(body) do
      {:ok, %{} = r} ->
        {:ok, Map.put(r, "ket", meta(headers, rid))}

      _ ->
        {:error,
         Error.new(:upstream_error, "the model answered no JSON object", %{status: status})}
    end
  end

  defp answer({{status, headers, body}, _rid}) do
    {code, msg} =
      case Jason.decode(body) do
        # Ket's own errors name the request; a provider's error passed through does not
        {:ok, %{"error" => %{"ket_request_id" => _, "message" => m} = e}} ->
          {ket_code(e["code"]), Formats.bare_message(m)}

        {:ok, %{"error" => %{} = e}} ->
          {nil, e["message"]}

        _ ->
          {nil, nil}
      end

    {:error, error(code, status, msg || "the model answered #{status}", headers)}
  end

  defp meta(headers, rid) do
    h = Map.new(headers)

    %{
      "requestId" => rid,
      "model" => h["ket-model"],
      "provider" => h["ket-provider"],
      "upstreamModel" => h["ket-upstream-model"],
      "costMicros" => int(h["ket-cost-micros"]),
      "droppedParams" => list(h["x-ket-dropped-params"]),
      "clampedParams" => list(h["x-ket-clamped-params"]),
      "warnings" => for({"ket-warning", w} <- headers, do: w)
    }
  end

  defp int(nil), do: 0

  defp int(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp list(nil), do: []
  defp list(s), do: String.split(s, ",", trim: true)

  # only a code Ket registered
  defp ket_code(c) when is_binary(c),
    do: Enum.find(Map.keys(Error.codes()), &(Atom.to_string(&1) == c))

  defp ket_code(_c), do: nil

  # Ket's errors to the 03 §7 KetError codes; an upstream error passed through is classified by its status
  defp error(:unknown_model, _s, m, _h), do: Error.new(:unknown_model, m)

  defp error(:budget_exceeded, _s, m, _h),
    do: Error.new(:quota_exceeded, m, %{reason: "budget"})

  defp error(:guardrail_blocked, _s, m, _h),
    do: Error.new(:invalid_input, m, %{reason: "guardrail_blocked"})

  defp error(c, _s, m, _h) when c in [:no_healthy_target, :unavailable],
    do: Error.new(:unavailable, m)

  defp error(c, _s, m, _h) when c in [:upstream_timeout, :request_timeout],
    do: Error.new(:deadline_exceeded, m)

  defp error(c, _s, m, _h) when c in [:forbidden, :model_not_allowed],
    do: Error.new(:forbidden, m, %{reason: Atom.to_string(c)})

  defp error(c, 429, m, h) when c in [nil, :rate_limited],
    do: Error.new(:rate_limited, m, retry(h))

  defp error(nil, s, m, h) when s in 400..499,
    do: Error.new(:invalid_input, m, %{reason: "upstream_rejected", status: s, provider: prv(h)})

  defp error(:invalid_input, _s, m, _h), do: Error.new(:invalid_input, m)

  defp error(c, s, m, h) when is_atom(c) and c != nil and s in 400..499,
    do: Error.new(:invalid_input, m, %{reason: Atom.to_string(c), provider: prv(h)})

  defp error(_c, s, m, h),
    do: Error.new(:upstream_error, m, %{status: s, provider: prv(h)})

  defp prv(headers), do: List.keyfind(headers, "ket-provider", 0, {nil, nil}) |> elem(1)

  defp retry(headers) do
    case List.keyfind(headers, "retry-after", 0) do
      {_, s} -> %{retryAfterMs: int(s) * 1000}
      nil -> %{}
    end
  end

  # --- ai.complete --------------------------------------------------------------------------------------------------

  defp text([%{"message" => %{"content" => c}} | _]) when is_binary(c), do: c

  defp text([%{"message" => %{"content" => parts}} | _]) when is_list(parts),
    do: Enum.map_join(parts, "", &part_text/1)

  defp text(_choices), do: ""

  defp part_text(%{"text" => t}) when is_binary(t), do: t
  defp part_text(_part), do: ""

  defp usage(u, ket) do
    u = if is_map(u), do: u, else: %{}
    input = u["prompt_tokens"] || 0
    output = u["completion_tokens"] || 0

    %{
      tokens: u["total_tokens"] || input + output,
      inputTokens: input,
      outputTokens: output,
      cacheReadTokens: get_in(u, ["prompt_tokens_details", "cached_tokens"]) || 0,
      cacheWriteTokens: u["cache_write_tokens"] || 0,
      costMicros: (ket || %{})["costMicros"] || 0,
      requests: 1
    }
  end
end
