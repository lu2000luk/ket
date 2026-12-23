defmodule Ket.Peering.Remote do
  @moduledoc """
  Calls of this instance to a peer it is connected to (21 §9), with the share key of a `ket` integration: `post/4`
  is one call of a `peering.*` Op, `op/4` runs an Op of the peer (`peering.call`) with the input its cached schema
  takes. After an answer that says the peer changed (`peer_upgrade_required`, a schema that no longer fits) it shakes
  hands again and tries once more (21 §8.4).
  """
  alias Ket.{Error, Repo}
  alias Ket.Integrations.Integration
  alias Ket.Peering.{Client, Instance, Peers}

  @type inst :: Ket.Integrations.Kind.install()

  @doc """
  `POST /api/v1/peering/<path>` with `body`. `opts`: `:timeout` (ms, default `KET_PEERING_CALL_TIMEOUT_MS`),
  `:op_schema`, `:max`.
  """
  @spec post(inst(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def post(inst, path, body, opts \\ []) do
    opts =
      [timeout: Instance.setting(:peering_call_timeout_ms)]
      |> Keyword.merge(opts)
      |> Keyword.merge(key: inst.credentials["share_key"], body: body)

    Client.request(:post, base(inst), "/api/v1/peering/" <> path, opts)
  end

  @doc "The peer's base URL."
  def base(inst), do: String.trim_trailing(inst.config["url"], "/")

  @doc """
  Runs the Op `op` of the peer with `input` (string keys): `{:ok, result}`. `:wait` polls a run that is not done
  until `:timeout` (ms) is over; then the last answer comes back.
  """
  @spec op(inst(), String.t(), map(), keyword()) :: {:ok, term()} | {:error, Error.t()}
  def op(inst, op, input, opts \\ []) do
    timeout = opts[:timeout] || Instance.setting(:peering_call_timeout_ms)
    deadline = now() + timeout

    with {:ok, schema} <- schema(inst, op),
         {:ok, result} <- call(inst, schema, input, timeout) do
      if opts[:wait], do: {:ok, wait(inst, op, input, result, deadline)}, else: {:ok, result}
    end
  end

  @doc "The cached Op `op` of the peer behind `inst`, or why it cannot be called."
  @spec schema(inst(), String.t()) :: {:ok, struct()} | {:error, Error.t()}
  def schema(inst, op) do
    case Peers.op_schema(inst.id, op) do
      nil ->
        {:error,
         Error.new(
           :not_found,
           "#{inst.name} does not let this Ket call #{op}: ket_peers.ops lists what it allows; its admin adds the Op with ket_shares.update, then run ket_peers.handshake",
           %{reason: "peer_op", op: op}
         )}

      schema ->
        {:ok, schema}
    end
  end

  defp call(inst, schema, input, timeout) do
    with {:error, e} <- send_op(inst, schema, input, timeout) do
      # a failed handshake keeps the first answer
      with true <- stale?(e),
           {:ok, _} <- refresh(inst),
           %{} = fresh <- Peers.op_schema(inst.id, schema.op),
           do: send_op(inst, fresh, input, timeout),
           else: (_ -> {:error, e})
    end
  end

  defp send_op(inst, schema, input, timeout) do
    {input, hash} = Peers.op_call(schema, input)

    with {:ok, %{"result" => result}} <-
           post(inst, "ops/" <> schema.op, %{input: input}, op_schema: hash, timeout: timeout),
         do: {:ok, result}
  end

  defp stale?(%Error{code: code}) when code in [:peer_upgrade_required, :peer_schema_changed],
    do: true

  defp stale?(%Error{code: :invalid_input, details: %{reason: "peer_schema_mismatch"}}), do: true
  defp stale?(_), do: false

  defp refresh(inst) do
    case Repo.get(Integration, inst.id) do
      nil -> :gone
      i -> Peers.handshake(i, inst.env_id, force: true)
    end
  end

  # --- long runs ----------------------------------------------------------------------------------------------------

  @running ~w(running queued pending started in_progress available scheduled executing retryable)
  # runs polled by another id than their own; everything else by `<resource>.get`
  @polls %{
    "insights.query" => {"insights.query_result", "query_id"},
    "sql.query" => {"sql.query_result", "query_id"}
  }

  defp wait(inst, op, input, result, deadline) do
    with %{"status" => status} when status in @running <- result,
         {poll, args} <- poll(inst, op, input, result),
         left when left > 0 <- deadline - now() do
      Process.sleep(min(1000, left))

      # a failed poll is not a failed run: the caller has its handle
      case call(inst, poll, args, max(deadline - now(), 1000)) do
        {:ok, %{} = next} -> wait(inst, op, input, Map.merge(handle(result), next), deadline)
        _ -> result
      end
    else
      _ -> result
    end
  end

  defp handle(result), do: Map.take(result, ~w(id query_id))

  defp poll(inst, op, input, result) do
    {name, key} = @polls[op] || {hd(String.split(op, ".")) <> ".get", "id"}

    with id when is_binary(id) <- result[key],
         %{spec: spec} = schema <- Peers.op_schema(inst.id, name),
         field when is_binary(field) <- if(@polls[op], do: key, else: path_id(spec["path"])),
         do: {schema, Map.put(input, field, id)}
  end

  # the last `:param` of `/…/ai_eval_runs/:run_id`
  defp path_id(path) do
    case Regex.run(~r/:(\w+)\z/, path || "") do
      [_, name] -> name
      nil -> nil
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # --- environments -------------------------------------------------------------------------------------------------

  @doc """
  The id of the remote environment `ref` names: an id, a slug, `<project>/<env>` slugs, or nil when the share reaches
  only one.
  """
  @spec env(inst(), String.t() | nil) :: {:ok, String.t()} | {:error, Error.t()}
  def env(inst, ref) do
    case Peers.get(inst.id) do
      nil ->
        {:error,
         Error.new(
           :precondition_failed,
           "#{inst.name} has not answered yet: run ket_peers.handshake",
           %{
             reason: "handshake_required"
           }
         )}

      peer ->
        envs = peer.hello["environments"] || []

        case Enum.filter(envs, &named?(&1, ref)) do
          [%{"id" => id}] -> {:ok, id}
          found -> {:error, ambiguous(inst, ref, found, envs)}
        end
    end
  end

  defp named?(_env, nil), do: true

  defp named?(e, ref),
    do: ref in [e["id"], e["slug"], "#{e["project_slug"]}/#{e["slug"]}"]

  defp ambiguous(inst, ref, found, envs) do
    list = Enum.map_join(envs, ", ", &"#{&1["project_slug"]}/#{&1["slug"]}")

    why =
      cond do
        ref == nil -> "name one of its environments"
        found == [] -> "#{inst.name} shares no environment #{inspect(ref)}"
        true -> "#{inspect(ref)} is the name of several environments"
      end

    Error.new(:invalid_input, "env: #{why} (#{list})", %{reason: "peer_env"})
  end
end
