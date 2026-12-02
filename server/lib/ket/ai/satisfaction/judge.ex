defmodule Ket.AI.Satisfaction.Judge do
  @moduledoc """
  The sampled LLM judge (04 §13.3, opt-in per env, OD-60): alias `ket.judge` gets the last user message, the
  assistant output and the next user message, and answers `{satisfaction: 1..5, reasons[]}` as structured output in
  the target's native format (OpenAI/OpenRouter `response_format` json_schema, Anthropic a forced `judge` tool,
  Gemini `responseSchema`). An unmapped `ket.judge` (no alias or no targets) uses the cheapest catalog chat model with `json_schema` among the
  environment's providers; a mapped one whose targets are all unusable is
  `{:error, :no_judge}` (the content never goes to a provider the admin did not map). Its targets are tried in order until `timeout_ms` (10 s); the call emits
  `[:ket, :ai, :request]` with `origin: "ket_feature"`, `purpose: "judge"`, and is recorded like a proxy request
  (`Ket.AI.Internal.record/1`: its `ai_requests` row, spend).

  The texts are passed in memory only (never stored or logged); the result is a number.
  """
  alias Ket.AI.{Adapter, Attempt, Catalog, Internal, Snapshot, Usage}
  alias Ket.AI.Router.Health

  @timeout_ms 10_000
  @max_text 4_096

  @system """
  You rate how satisfied a user was with an AI assistant's answer, judging from the user's next message.
  Answer with "satisfaction" from 1 (very dissatisfied) to 5 (very satisfied) and up to three short "reasons".\
  """

  @doc """
  Judges one exchange of `env_id`: `{prompt, answer, next}` texts. `{:ok, %{satisfaction, reasons}}` or
  `{:error, :no_judge | :timeout | :failed}`. Opts: `timeout_ms`, `parent_request_id`, `snap`.
  """
  @spec run(String.t(), {String.t(), String.t(), String.t()}, keyword()) ::
          {:ok, %{satisfaction: 1..5, reasons: [String.t()]}} | {:error, atom()}
  def run(env_id, {prompt, answer, next}, opts \\ []) do
    snap = opts[:snap] || Snapshot.get(env_id)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @timeout_ms)
    user = user_text(prompt, answer, next)

    case targets(snap) do
      [] -> {:error, :no_judge}
      ts -> try_targets(ts, env_id, user, snap, deadline, opts)
    end
  end

  @doc false
  def targets(snap) do
    case Snapshot.resolve(snap, "ket.judge", :sk) do
      {:ok, ts} ->
        ts

      # only an unmapped alias falls back: a mapped judge whose targets are down must not go elsewhere
      {:error, %Ket.Error{code: :unknown_model}} ->
        case Catalog.cheapest_structured(
               Map.values(snap.providers),
               Map.get(snap, :overrides, %{})
             ) do
          {p, m} -> [%{provider: p, upstream_model: m, alias_id: nil}]
          nil -> []
        end

      {:error, _} ->
        []
    end
  end

  @doc false
  def user_text(prompt, answer, next),
    do: """
    <user_message>
    #{clip(prompt)}
    </user_message>
    <assistant_answer>
    #{clip(answer)}
    </assistant_answer>
    <user_next_message>
    #{clip(next)}
    </user_next_message>\
    """

  defp clip(s) when is_binary(s) and byte_size(s) <= @max_text, do: s

  defp clip(s) when is_binary(s) do
    s |> binary_part(0, @max_text) |> String.replace_invalid("")
  end

  defp clip(_), do: ""

  defp try_targets([], _env_id, _user, _snap, _deadline, _opts), do: {:error, :failed}

  defp try_targets([t | rest], env_id, user, snap, deadline, opts) do
    left = deadline - System.monotonic_time(:millisecond)
    hkey = Health.key(env_id, t)

    cond do
      left <= 0 ->
        {:error, :timeout}

      not Health.admit?(hkey) ->
        try_targets(rest, env_id, user, snap, deadline, opts)

      true ->
        t0 = System.monotonic_time(:microsecond)

        case once(t, user, snap, left) do
          {{:ok, answer, usage, format}, bodies} ->
            Health.record(hkey, :ok)
            emit(env_id, t, {format, bodies}, usage, :ok, t0, opts)
            {:ok, answer}

          {{:error, why, format}, bodies} ->
            Health.record(hkey, :error)
            emit(env_id, t, {format, bodies}, nil, :error, t0, opts)
            next_target(why, rest, env_id, user, snap, deadline, opts)
        end
    end
  end

  # a timed-out target used up the deadline: no fallback
  defp next_target(:timeout, _rest, _env_id, _user, _snap, _deadline, _opts),
    do: {:error, :timeout}

  defp next_target(_why, rest, env_id, user, snap, deadline, opts),
    do: try_targets(rest, env_id, user, snap, deadline, opts)

  defp once(t, user, snap, left) do
    p = t.provider
    {format, body} = request(t, user, snap)

    attempt = %Attempt{format: format, upstream_model: t.upstream_model, body: body}

    resp =
      with {:ok, adapter} <- ok_or(Adapter.module(p)),
           do: Internal.request(adapter, p, attempt, "", max(left, 1))

    {outcome(resp, format), Internal.bodies(body, resp)}
  end

  defp outcome({:ok, %{status: s, body: bin}}, format) when s in 200..299 do
    case parse(format, Usage.decode(bin)) do
      {:ok, answer} ->
        {u, _} = Usage.extract(format, bin)
        {:ok, answer, Usage.normalize(format, u), format}

      :error ->
        {:error, :unparsable, format}
    end
  end

  defp outcome({:error, %Ket.Error{code: :upstream_timeout}}, format),
    do: {:error, :timeout, format}

  defp outcome({:ok, %{status: _}}, format), do: {:error, :status, format}
  defp outcome(_resp, format), do: {:error, :failed, format}

  defp ok_or({:ok, v}), do: {:ok, v}
  defp ok_or(_), do: {:error, :failed}

  @schema %{
    "type" => "object",
    "properties" => %{
      "satisfaction" => %{"type" => "integer", "minimum" => 1, "maximum" => 5},
      "reasons" => %{"type" => "array", "items" => %{"type" => "string"}, "maxItems" => 3}
    },
    "required" => ["satisfaction", "reasons"],
    "additionalProperties" => false
  }

  @doc false
  # {egress format, body} for target `t`
  def request(t, user, snap) do
    case t.provider.api_type do
      :anthropic ->
        {:an_msg,
         %{
           "max_tokens" => 200,
           "system" => @system,
           "messages" => [%{"role" => "user", "content" => user}],
           "tools" => [
             %{
               "name" => "judge",
               "description" => "Record the rating.",
               "input_schema" => Map.delete(@schema, "additionalProperties")
             }
           ],
           "tool_choice" => %{"type" => "tool", "name" => "judge"}
         }}

      :google ->
        {:gm_gen,
         %{
           "systemInstruction" => %{"parts" => [%{"text" => @system}]},
           "contents" => [%{"role" => "user", "parts" => [%{"text" => user}]}],
           "generationConfig" => %{
             "maxOutputTokens" => 200,
             "responseMimeType" => "application/json",
             "responseSchema" => %{
               "type" => "OBJECT",
               "properties" => %{
                 "satisfaction" => %{"type" => "INTEGER"},
                 "reasons" => %{"type" => "ARRAY", "items" => %{"type" => "STRING"}}
               },
               "required" => ["satisfaction"]
             }
           }
         }}

      _ ->
        body = %{
          "messages" => [
            %{"role" => "system", "content" => @system},
            %{"role" => "user", "content" => user}
          ],
          "max_tokens" => 200,
          "response_format" => %{
            "type" => "json_schema",
            "json_schema" => %{"name" => "satisfaction", "strict" => true, "schema" => @schema}
          }
        }

        if reasoning?(t, snap),
          do: {:oa_chat, Map.put(body, "reasoning_effort", "minimal")},
          else: {:oa_chat, body}
    end
  end

  defp reasoning?(t, snap) do
    case Catalog.entry(t.provider, t.upstream_model, Map.get(snap, :overrides, %{})) do
      %{data: d} -> "reasoning" in (d["capabilities"] || [])
      _ -> false
    end
  end

  defp parse(:oa_chat, %{"choices" => [%{"message" => %{"content" => c}} | _]}) when is_binary(c),
    do: json(c)

  defp parse(:an_msg, %{"content" => parts}) when is_list(parts) do
    case Enum.find(parts, &(&1["type"] == "tool_use")) do
      %{"input" => %{} = i} -> answer(i)
      _ -> :error
    end
  end

  defp parse(:gm_gen, %{"candidates" => [%{"content" => %{"parts" => [%{"text" => t} | _]}} | _]})
       when is_binary(t),
       do: json(t)

  defp parse(_, _), do: :error

  defp json(text) do
    text =
      text
      |> String.trim()
      |> String.replace(~r/\A```(?:json)?\s*/, "")
      |> String.replace(~r/\s*```\z/, "")

    case Usage.decode(text) do
      %{} = m -> answer(m)
      _ -> :error
    end
  end

  defp answer(%{"satisfaction" => s} = m) when is_number(s) and s >= 1 and s <= 5 do
    reasons =
      case m["reasons"] do
        l when is_list(l) ->
          l |> Enum.filter(&is_binary/1) |> Enum.take(3) |> Enum.map(&String.slice(&1, 0, 200))

        _ ->
          []
      end

    {:ok, %{satisfaction: round(s), reasons: reasons}}
  end

  defp answer(_), do: :error

  defp emit(env_id, t, {format, bodies}, usage, status, t0, opts) do
    bodies
    |> Map.merge(%{
      target: t,
      duration_us: System.monotonic_time(:microsecond) - t0,
      parent_request_id: opts[:parent_request_id],
      origin: "ket_feature",
      purpose: "judge",
      org_id: t.provider.org_id,
      env_id: env_id,
      model: "ket.judge",
      ingress_format: format,
      egress_format: format,
      attempts: 1,
      usage: usage,
      usage_estimated: usage == nil,
      finish_reason: nil,
      status: status,
      error: if(status == :ok, do: nil, else: :upstream_error),
      properties:
        if(opts[:parent_request_id],
          do: %{parent_request_id: opts[:parent_request_id]},
          else: %{}
        )
    })
    |> Internal.record()
  end
end
