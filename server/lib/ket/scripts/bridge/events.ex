defmodule Ket.Scripts.Bridge.Events do
  @moduledoc """
  Bridge ops that emit events (03 §5.4 #5 and #7), through `Ket.Ingest.append_server/3`: the per-event limits,
  consent, the WAL and the post-ack fan-out of server-key ingest (R-3). They run on an edge node (the WAL is
  node-local): this node when it has the `edge` role or no edge node is known, else one edge node through `:erpc`
  with the invocation's remaining deadline.

    * `events.trigger` `{name, user?, props?, data?, id?, ts?}` -> `{id}`. The event carries
      `$source: "script"`, `$script` (the emitting script's slug), `$script_depth` and `$script_chain` (the
      `script|hook` pairs of its chain) and `$script_data` (the `data` object, which a triggered hook sees as
      `ctx.data`). Loop protection (03 §6.2 rule 4): an invocation at depth 3 gets `forbidden_capability` (`depth`);
      `Ket.Scripts.Dispatch.origin/2` reads the depth and chain back so the event dispatcher never runs a
      `(script, hook)` already in the chain. The id (`evt_<32 hex>` from the shim, or a UUID) is the event uuid; a
      repeat within 24 h on the same edge node (a retried durable invocation) is acknowledged and not appended again.
    * `users.set_props` `{user, set?, set_once?, unset?}` -> `{}`: a `$set` event for the user.

  A user is `{app_id}`, `{anonymous_id}`, or the `usr_` id of the invocation's own user (the shim's `uref(ctx.user)`);
  another `usr_` id has no app id to attach the event to (`invalid_input`).
  """
  alias Ket.Error
  alias Ket.Ingest.Dedup

  @max_depth 3
  @dedupe_ms 86_400_000
  @max_data 16_384

  @doc false
  def max_depth, do: @max_depth

  def events_trigger(call, %{"name" => name} = args) when is_binary(name) and name != "" do
    depth = (call[:depth] || 0) + 1

    with :ok <- depth(depth),
         {:ok, ids} <- distinct(call, args["user"], true),
         {:ok, uuid} <- event_id(args["id"]),
         {:ok, props} <- object(args["props"], "props"),
         {:ok, data} <- data(args["data"]) do
      props =
        Map.merge(props, %{
          "$source" => "script",
          "$script" => call[:script],
          "$script_depth" => depth,
          "$script_chain" => chain(call),
          "$script_data" => data
        })
        |> Map.reject(fn {_, v} -> is_nil(v) end)

      event = Map.merge(ids, %{"event" => name, "uuid" => uuid, "properties" => props})
      event = if is_integer(args["ts"]), do: Map.put(event, "ts", args["ts"]), else: event

      with :ok <- emit(call, uuid, event),
           do: {:ok, %{id: "evt_" <> String.replace(uuid, "-", "")}}
    end
  end

  def events_trigger(_call, _args), do: invalid("events.trigger needs name")

  def users_set_props(call, %{"user" => user} = args) do
    with {:ok, ids} <- distinct(call, user, false),
         {:ok, set} <- object(args["set"], "set"),
         {:ok, once} <- object(args["set_once"], "set_once"),
         {:ok, unset} <- strings(args["unset"]),
         :ok <- set_event(call, ids, set, once, unset),
         do: {:ok, %{}}
  end

  def users_set_props(_call, _args), do: invalid("users.set_props needs user")

  # nothing to change is no event
  defp set_event(_call, _ids, set, once, []) when set == %{} and once == %{}, do: :ok

  defp set_event(call, ids, set, once, unset) do
    event =
      Map.merge(ids, %{
        "event" => "$set",
        "uuid" => Ecto.UUID.generate(),
        "set" => set,
        "set_once" => once,
        "unset" => unset,
        "properties" => %{"$source" => "script", "$script" => call[:script]}
      })

    emit(call, nil, event)
  end

  # --- helpers -------------------------------------------------------------------------------------------------

  defp depth(d) when d > @max_depth,
    do:
      {:error,
       Error.new(:forbidden, "depth: events.trigger chains stop at #{@max_depth}", %{
         reason: "depth"
       })}

  defp depth(_), do: :ok

  defp chain(call) do
    own = call[:script] && call[:hook] && [call.script <> "|" <> normalize(call.hook)]
    (call[:chain] || []) ++ (own || [])
  end

  @doc false
  # a hook and its .background twin are one path for loop protection
  def normalize(hook), do: String.replace(hook, ".background", "", global: false)

  defp distinct(_call, nil, true), do: {:ok, %{}}
  defp distinct(_call, nil, false), do: invalid("user is required")

  defp distinct(_call, %{"app_id" => a}, _) when is_binary(a) and a != "",
    do: {:ok, %{"app_user_id" => a}}

  defp distinct(_call, %{"anonymous_id" => a}, _) when is_binary(a) and a != "",
    do: {:ok, %{"anonymous_id" => a}}

  defp distinct(call, %{"id" => id}, opt), do: distinct(call, id, opt)

  defp distinct(call, "usr_" <> _ = id, _) do
    app = call[:app_user]

    if is_binary(app) and Ket.ID.derive_user(call.env_id, :app_user, app) == id,
      do: {:ok, %{"app_user_id" => app}},
      else: invalid("a usr_ id other than the invocation's user needs {appId}")
  end

  defp distinct(_call, _user, _),
    do: invalid("user must be {app_id}, {anonymous_id} or a usr_ id")

  defp event_id(nil), do: {:ok, Ecto.UUID.generate()}

  defp event_id("evt_" <> hex) when byte_size(hex) == 32 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, bin} -> Ecto.UUID.load(bin)
      :error -> invalid("id must be evt_<32 hex> or a UUID")
    end
  end

  defp event_id(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, u} -> {:ok, u}
      :error -> invalid("id must be evt_<32 hex> or a UUID")
    end
  end

  defp event_id(_), do: invalid("id must be evt_<32 hex> or a UUID")

  defp object(nil, _), do: {:ok, %{}}
  defp object(%{} = m, _), do: {:ok, m}
  defp object(_, name), do: invalid("#{name} must be an object")

  defp data(nil), do: {:ok, nil}

  defp data(%{} = d) do
    if byte_size(Jason.encode!(d)) <= @max_data,
      do: {:ok, d},
      else: invalid("data must encode to at most #{@max_data} bytes")
  end

  defp data(_), do: invalid("data must be an object")

  defp strings(nil), do: {:ok, []}

  defp strings(l) when is_list(l) do
    if Enum.all?(l, &is_binary/1), do: {:ok, l}, else: invalid("unset must list strings")
  end

  defp strings(_), do: invalid("unset must list strings")

  defp emit(call, uuid, event) do
    key = uuid && {:script_event, uuid}
    if key && Dedup.seen?(call.env_id, key), do: :ok, else: append_once(call, key, event)
  end

  defp append_once(call, key, event) do
    case append(call, event) do
      {:ok, %{accepted: 0, rejected: [r | _]}} ->
        invalid("the event was rejected: #{r.code}", %{reason: to_string(r.code)})

      {:ok, _} ->
        remember(call, key)

      error ->
        error
    end
  end

  defp remember(_call, nil), do: :ok
  defp remember(call, key), do: Dedup.put(call.env_id, key, @dedupe_ms)

  defp append(call, event) do
    opts = [key_id: key_id(call), sender: sender(call)]
    args = [call.env_id, [event], opts]

    nodes = Ket.Cluster.members(:edge)

    if nodes == [] or node() in nodes do
      Ket.Ingest.append_server(call.env_id, [event], opts)
    else
      try do
        :erpc.call(Enum.random(nodes), Ket.Ingest, :append_server, args, remaining(call))
      catch
        _, _ -> {:error, Error.new(:unavailable, "no edge node took the event")}
      end
    end
  end

  defp key_id(call), do: "script:" <> (call[:script] || call.scv_id)

  # the send permissions' sender: the script's slug and id name it in an allowlist
  defp sender(call),
    do: %{type: "scripts", ids: Enum.filter([call[:script], call[:script_id]], &is_binary/1)}

  defp remaining(call), do: max(call.deadline_mono_ms - System.monotonic_time(:millisecond), 1)

  defp invalid(msg, details \\ %{}), do: {:error, Error.new(:invalid_input, msg, details)}
end
