defmodule Ket.Peering.Script do
  @moduledoc """
  The bridge handlers of `utils.ket.connect(name)` (21 §10, #413), capability `ketPeers: {name: "read" | "write"}`:
  `ket_peers.info` (what the last handshake said), `ket_peers.op` and `ket_peers.sql`, which run the local Ops of the
  same name as the script. `Ket.Scripts.Bridge.Catalog` names this module at run time.

  Two authorities decide a call. The capability says which peers this deployment may call and whether it may run Ops
  that are not reads; the share says what the other instance answers. A method the share does not allow is
  `forbidden_capability` with `details.peer_scope`, from the cached Op list where that knows, else from the peer's
  refusal. The call ends with the hook: what is left of its deadline is the longest wait, and a timeout is
  `deadline_exceeded`.

  An Op that is not a read never runs in a `scripts.test` invocation (it is a would-do effect), in a hook with cached
  results or in a read-only scratch run.
  """
  alias Ket.{Error, ID, Integrations, Tenancy}
  alias Ket.Peering.{Instance, Peers, Remote}
  alias Ket.Scripts.Bridge.{Dispatch, Grants}

  @type result :: {:ok, term()} | {:error, Error.t()}

  @doc "`client.info()`: the other instance and what it shares, as of the last handshake."
  @spec info(map(), map()) :: result()
  def info(call, args) do
    with {:ok, i, _access} <- peer(call, args),
         {:ok, %{hello: hello} = row} <- answered(i) do
      share = hello["share"] || %{}

      {:ok,
       %{
         "instanceId" => row.instance_id,
         "name" => row.name,
         "ketVersion" => hello["ket_version"],
         "apiVersion" => hello["api_version"],
         "dataKinds" => share["data_kinds"] || [],
         "mode" => share["mode"],
         "sql" => share["sql"] == true,
         "expiresAt" => epoch(share["expires_at"]),
         "environments" => Enum.map(hello["environments"] || [], &environment/1)
       }}
    end
  end

  defp environment(e),
    do: %{
      "id" => e["id"],
      "slug" => e["slug"],
      "name" => e["name"],
      "kind" => e["kind"],
      "project" => e["project_slug"]
    }

  defp epoch(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _} -> DateTime.to_unix(at, :millisecond)
      _ -> nil
    end
  end

  defp epoch(_), do: nil

  @doc """
  `client.op(name, input)`: `args` has `peer`, `op`, `input`, `wait`, `timeout_ms`, `env` (the remote environment for
  an input without `env_id`) and `user` (`usr_` id on the peer, or `{app_id}`), which becomes the input's `user_id`.
  """
  @spec op(map(), map()) :: result()
  def op(%{test: %{} = test} = call, args) do
    mock = mocked(test, args)

    case intent(call, args) do
      {:ok, _i, :write} ->
        send(test.sink, {:ket_would_do, call.inv, %{op: "ket_peers.op", args: args}})
        {:ok, elem(mock || {:ok, %{}}, 1)}

      {:ok, i, :read} ->
        if test.mode == :mock, do: mock || unmocked(args), else: run(call, i, args)

      # a mock needs no connection
      {:error, %Error{code: :not_found}} when test.mode == :mock ->
        mock || unmocked(args)

      error ->
        error
    end
  end

  def op(call, args) do
    with {:ok, i, _risk} <- intent(call, args), do: run(call, i, args)
  end

  # the peer, and whether the Op reads or writes, when this invocation may run it
  defp intent(call, %{"op" => op} = args) when is_binary(op) do
    with {:ok, i, access} <- peer(call, args),
         {:ok, risk} <- risk(i, op),
         :ok <- if(risk == :read, do: :ok, else: may_write(call, i, op, access)),
         do: {:ok, i, risk}
  end

  defp intent(_call, _args), do: invalid("op: the name of an Op of the peer, as in flags.list")

  defp risk(i, op) do
    case Peers.op_schema(i.id, op) do
      nil -> {:error, not_shared(i, op, "peer_op", nil)}
      %{spec: %{"risk" => "read"}} -> {:ok, :read}
      _ -> {:ok, :write}
    end
  end

  defp may_write(%{cached: true}, _i, op, _access),
    do:
      {:error,
       Error.new(
         :read_only_cached_hook,
         "#{op} writes: a hook with deps is answered from its cache, so it may only read. Call it from a hook without deps",
         %{reason: "read_only_cached_hook"}
       )}

  defp may_write(%{scratch: %{read_only: true}}, _i, op, _access),
    do:
      {:error,
       Error.new(
         :forbidden,
         "#{op} writes: this scratch run is read-only (start it with allow_writes)",
         %{reason: "scratch_read_only"}
       )}

  defp may_write(_call, i, op, :read),
    do:
      {:error,
       Error.new(
         :forbidden,
         "#{op} is not a read and this deployment may only read from #{i.name}: declare capabilities({ ketPeers: { \"#{i.name}\": \"write\" } }) and deploy again",
         %{capability: "ketPeers.#{i.name}: write"}
       )}

  defp may_write(_call, _i, _op, :write), do: :ok

  defp run(call, i, args) do
    with {:ok, timeout} <- time_left(call, args),
         {:ok, input} <- input(call, i, args),
         {:ok, %{result: result}} <-
           local(call, "ket_peers.op", i, timeout, %{
             "op" => args["op"],
             "input" => input,
             "wait" => args["wait"] == true
           }) do
      {:ok, result}
    else
      {:error, e} -> {:error, translate(e, i, args["op"])}
    end
  end

  # the ids a script should not have to look up: the peer's environment, its project and its user
  defp input(call, i, args) do
    case args["input"] || %{} do
      %{} = input ->
        absent = absent(i, args, input)

        if absent == [] and args["user"] == nil,
          do: {:ok, input},
          else: fill(call, i, args, input, absent)

      _ ->
        invalid("input: an object with the fields of #{args["op"]}")
    end
  end

  # the id fields the Op requires, or takes and `env` names, that the script left out
  defp absent(i, args, input) do
    schema = Peers.op_schema(i.id, args["op"]).spec["input_schema"] || %{}
    known = if args["env"], do: Map.keys(schema["properties"] || %{}), else: schema["required"]

    for k <- ["env_id", "project_id"], k in (known || []), not is_map_key(input, k), do: k
  end

  defp fill(call, i, args, input, absent) do
    with {:ok, env} <- env(call, i, args["env"]),
         {:ok, user} <- user(env, args["user"]) do
      ids = Map.take(%{"env_id" => env["id"], "project_id" => env["project_id"]}, absent)
      user = if user, do: %{"user_id" => user}, else: %{}
      {:ok, input |> Map.merge(ids) |> Map.merge(user)}
    end
  end

  defp user(_env, nil), do: {:ok, nil}
  defp user(_env, "usr_" <> _ = id), do: {:ok, id}

  # ids are derived from the environment (02 §8.1), so the peer's id of an app user needs no lookup
  defp user(env, %{"app_id" => app_id}) when is_binary(app_id) and app_id != "",
    do: {:ok, ID.derive_user(env["id"], :app_user, app_id)}

  defp user(_env, _user),
    do: invalid("user: {appId}, or {id} with the usr_ id the user has on the other instance")

  # the only shared environment, else the one with this environment's slug
  defp env(call, i, ref) do
    with {:ok, %{hello: hello}} <- answered(i) do
      envs = hello["environments"] || []

      with {:ok, id} <- Remote.env(i, ref || same_slug(call, envs)),
           do: {:ok, Enum.find(envs, &(&1["id"] == id))}
    end
  end

  defp same_slug(_call, [_]), do: nil

  defp same_slug(call, envs) do
    with %{slug: slug} <- Tenancy.get_environment(call.env_id),
         [%{"id" => id}] <- Enum.filter(envs, &(&1["slug"] == slug)),
         do: id,
         else: (_ -> nil)
  end

  @doc """
  `client.sql(query, params, opts)`: `args` has `peer`, `query`, `params` (of its `{name:Type}` parameters), `env`,
  `dialect` (`"ketql"`, or `"raw"` for the other instance's analytics backend) and `timeout_ms`. Rows come as objects,
  as `utils.app.db` answers them.
  """
  @spec sql(map(), map()) :: result()
  def sql(call, args) do
    with {:ok, i, _access} <- peer(call, args),
         {:ok, timeout} <- time_left(call, args),
         {:ok, %{"id" => env}} <- env(call, i, args["env"]),
         {:ok, dialect} <- dialect(i, args["dialect"]) do
      sql = %{
        "env" => env,
        "query" => args["query"],
        "params" => args["params"] || %{},
        "dialect" => dialect
      }

      case local(call, "ket_peers.sql", i, timeout, sql) do
        {:ok, r} -> {:ok, table(r)}
        {:error, e} -> {:error, translate(e, i, "SQL")}
      end
    end
  end

  defp dialect(_i, d) when d in [nil, "ketql"], do: {:ok, "ketql"}

  defp dialect(i, "raw") do
    with {:ok, %{hello: hello}} <- answered(i), do: {:ok, hello["analytics_backend"]}
  end

  defp dialect(_i, _), do: invalid("dialect: ketql or raw")

  defp table(r) do
    columns = Enum.map(r.columns, &(&1["name"] || &1[:name]))

    %{
      "columns" => columns,
      "rows" => Enum.map(r.rows, &Map.new(Enum.zip(columns, &1))),
      "rowCount" => length(r.rows),
      "truncated" => (r.meta["truncated"] || r.meta[:truncated]) == true,
      "command" => "select"
    }
  end

  # --- what every call needs ----------------------------------------------------------------------------------------

  defp peer(call, %{"peer" => name}) when is_binary(name) do
    target = Map.take(call, [:org_id, :project_id, :env_id])

    case Integrations.get(target, name) do
      {:ok, %{kind: "ket"} = i} ->
        with {:ok, access} <- Grants.peer(call, i.name), do: {:ok, i, access}

      _ ->
        {:error,
         Error.new(
           :not_found,
           "no Ket instance #{inspect(name)} is connected in this environment: connect it under Integrations (kind ket), or use the name of one of ket_peers.list",
           %{reason: "peer", peer: name}
         )}
    end
  end

  defp peer(_call, _args), do: invalid("peer: the name of a ket integration")

  defp answered(i) do
    case Peers.get(i.id) do
      %{hello: %{}} = peer ->
        {:ok, peer}

      _ ->
        {:error,
         Error.new(
           :unavailable,
           "#{i.name} has not answered a handshake yet: run ket_peers.handshake and read its error",
           %{reason: "handshake_required"}
         )}
    end
  end

  defp time_left(call, args) do
    left = call.deadline_mono_ms - System.monotonic_time(:millisecond)

    case args["timeout_ms"] do
      _ when left <= 0 ->
        {:error, Error.new(:deadline_exceeded, "no time left in this hook for the call")}

      nil ->
        {:ok, min(Instance.setting(:peering_call_timeout_ms), left)}

      ms when is_integer(ms) and ms > 0 ->
        {:ok, ms |> min(Instance.setting(:peering_call_timeout_ms)) |> min(left)}

      _ ->
        invalid("timeoutMs: a positive number of milliseconds")
    end
  end

  # the local Op, as the script (a scratch run: as its member, with that member's permissions)
  defp local(call, op, i, timeout, input) do
    call = Map.update(call, :capabilities, [], &["integrations:read", "analytics:read" | &1])

    Dispatch.run_op(op, call, Map.put(input, "integration", i.name), peer_timeout_ms: timeout)
  end

  # --- the peer's refusals ------------------------------------------------------------------------------------------

  defp translate(%Error{code: :upstream_error, details: %{} = d} = e, i, what) do
    case d do
      %{remote_code: "forbidden"} -> not_shared(i, what, d[:remote_details]["reason"], e.message)
      %{remote_code: "not_found"} -> %{e | code: :not_found}
      %{remote_code: "conflict"} -> %{e | code: :conflict}
      %{reason: "timeout"} -> late(i, what)
      _ -> e
    end
  end

  # the version, schema or identity of the peer: the message says which side does what
  defp translate(%Error{code: code} = e, _i, _what)
       when code in [:peer_upgrade_required, :peer_schema_changed, :peer_identity_changed],
       do: %{
         e
         | code: :upstream_error,
           details: Map.put(e.details || %{}, :reason, to_string(code))
       }

  defp translate(e, _i, _what), do: e

  defp late(i, what),
    do:
      Error.new(
        :deadline_exceeded,
        "#{i.name} did not answer #{what} in time. A call waits for the least of the hook's own deadline, timeoutMs and KET_PEERING_CALL_TIMEOUT_MS: move slow calls to a .background hook, or raise the one that is too short",
        %{reason: "peer_timeout", peer: i.name}
      )

  defp not_shared(i, what, reason, message) do
    share =
      case Peers.get(i.id) do
        %{hello: %{"share" => %{} = s}} -> s
        _ -> %{}
      end

    Error.new(
      :forbidden,
      message ||
        "the share of #{i.name} does not allow #{what}: an admin of that instance adds it with ket_shares.update, then run ket_peers.handshake here",
      %{
        reason: reason || "peer_refused",
        peer_scope:
          share
          |> Map.take(~w(data_kinds mode sql pii expires_at))
          |> Map.merge(%{"peer" => i.name, "op" => what})
      }
    )
  end

  # --- scripts.test -------------------------------------------------------------------------------------------------

  defp mocked(test, %{"peer" => peer, "op" => op}) do
    ops = if is_map(test.mocks["ops"]), do: test.mocks["ops"], else: %{}

    Enum.find_value(["ket_peers.op:#{peer}:#{op}", "ket_peers.op"], fn key ->
      if is_map_key(ops, key), do: {:ok, ops[key]}
    end)
  end

  defp mocked(_test, _args), do: nil

  defp unmocked(args),
    do:
      {:error,
       Error.new(
         :unavailable,
         "no mock for #{args["op"]} on #{args["peer"]}: add mocks.ops[\"ket_peers.op:#{args["peer"]}:#{args["op"]}\"] or test with bridge: live_read"
       )}

  defp invalid(message), do: {:error, Error.new(:invalid_input, message)}
end
