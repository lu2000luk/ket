defmodule Ket.Scripts.Bridge.Handlers do
  @moduledoc false
  # Bridge op handlers backed by contexts that exist today. `call` is the invocation context (see
  # `Ket.Scripts.Bridge`); the environment always comes from it, never from `args`.
  alias Ket.Error

  require Logger

  @max_lines 500
  @max_line 4_096
  @levels %{"debug" => :debug, "info" => :info, "warn" => :warning, "error" => :error}

  def users_get(call, %{"ref" => ref}), do: profile(call, ref)
  def users_get(_call, _args), do: invalid("users.get needs ref")

  def users_get_props(call, %{"user" => user}) do
    with {:ok, p} <- profile(call, user), do: {:ok, %{props: Map.get(p, :props, %{})}}
  end

  def users_get_props(_call, _args), do: invalid("users.get_props needs user")

  def users_event_count(call, %{"user" => user, "name" => name} = args) when is_binary(name) do
    if is_nil(args["since_ms"]) do
      with {:ok, p} <- profile(call, user),
           do: {:ok, %{count: p |> Map.get(:event_counts, %{}) |> Map.get(name, 0)}}
    else
      # shortcut: counts are cumulative from the shard profile; windowed counts need the ClickHouse fallback (03 §5.4)
      unavailable("windowed event counts need ClickHouse (#27)")
    end
  end

  def users_event_count(_call, _args), do: invalid("users.event_count needs user and name")

  # a profile cached in the shard owner; a miss starts the fetch and the script retries
  defp profile(call, ref) do
    with {:ok, id} <- user_id(ref) do
      case Ket.Shard.user_profile(call.env_id, id, timeout: remaining(call)) do
        {:ok, profile} -> {:ok, profile}
        :miss -> unavailable("user profile is loading, retry")
        {:error, %Error{}} = e -> e
      end
    end
  end

  defp user_id(%{"id" => id}), do: user_id(id)
  defp user_id(%{"app_id" => _}), do: unavailable("app_id lookup needs identity resolution (#27)")

  defp user_id(id) when is_binary(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, _} -> {:ok, id}
      :error -> invalid("user must be a usr_ id")
    end
  end

  defp user_id(_), do: invalid("user must be a usr_ id or {app_id}")

  def log_flush(call, %{"lines" => lines}) when is_list(lines) do
    for line <- Enum.take(lines, @max_lines), is_map(line) do
      level = Map.get(@levels, line["lvl"], :info)
      msg = line["msg"] |> to_string() |> String.slice(0, @max_line)
      Logger.log(level, "script #{call.inv}: " <> msg)
    end

    {:ok, %{}}
  end

  def log_flush(_call, _args), do: invalid("log.flush needs lines")

  @doc false
  # host-only: logs/errors/bridge stats of an invocation whose sync hook returned with floating calls
  def invocation_complete(call, args) do
    logs = list(args["logs"])
    errors = list(args["errors"])
    bridge = if is_map(args["bridge"]), do: args["bridge"], else: %{}
    {:ok, _} = log_flush(call, %{"lines" => logs})

    for e <- Enum.take(errors, 20), is_map(e) do
      Logger.error(
        "script #{call.inv} late error: #{String.slice(to_string(e["name"]), 0, 100)}: " <>
          String.slice(to_string(e["message"]), 0, @max_line)
      )
    end

    :telemetry.execute(
      [:ket, :scripts, :invocation, :complete],
      %{
        calls: int(bridge["calls"]),
        us: int(bridge["us"]),
        logs: length(logs),
        errors: length(errors)
      },
      %{inv: call.inv, env_id: call.env_id}
    )

    {:ok, %{}}
  end

  defp list(l) when is_list(l), do: l
  defp list(_), do: []
  defp int(n) when is_integer(n) and n >= 0, do: n
  defp int(_), do: 0

  defp remaining(call), do: max(call.deadline_mono_ms - System.monotonic_time(:millisecond), 1)
  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
  defp unavailable(msg), do: {:error, Error.new(:unavailable, "not available yet: " <> msg)}
end
