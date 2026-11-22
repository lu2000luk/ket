defmodule Ket.Scripts.EgressPolicy do
  @moduledoc """
  A project's script egress settings (03 §5.5, OD-29, 01 §13), stored in `projects.settings["scripts"]` and applied
  by `net.fetch` on every request and every redirect hop:

    * `block_private_network` (default `false`): refuse RFC 1918, CGNAT and ULA targets. Off by default like
      connectors (OD-29); loopback, link-local and metadata addresses are refused either way.
    * `allow_hosts` (default `[]`, any host): when non-empty, scripts reach only these targets, and a target that
      matches may be private even with `block_private_network` (the per-target override).
    * `deny_hosts` (default `[]`): targets scripts never reach, checked first.

  Entries (at most 200 per list): `api.example.com`, `*.example.com` (subdomains), an IP, or a CIDR
  (`Ket.Egress.parse_rules/1`). Cached per node for 10 s in `:ket_script_egress` (owned by the bridge registry);
  `changed/1` clears the entry on every node after commit.
  """
  alias Ket.Error

  require Logger

  @defaults %{"block_private_network" => false, "allow_hosts" => [], "deny_hosts" => []}
  @lists ["allow_hosts", "deny_hosts"]
  @max_rules 200
  @table :ket_script_egress
  @topic "ket:script_egress"
  @ttl_ms 10_000

  @type t :: %{block_private: boolean(), allow: [tuple()], deny: [tuple()]}

  @doc false
  def topic, do: @topic

  @doc false
  def table, do: @table

  @doc "The effective settings of a project's `settings` JSON (string keys)."
  @spec effective(map() | nil) :: map()
  def effective(settings) do
    stored =
      case settings do
        %{"scripts" => %{} = s} -> s
        _ -> %{}
      end

    Map.new(@defaults, fn {k, default} ->
      v = stored[k]

      {k,
       cond do
         k in @lists and is_list(v) -> v
         k == "block_private_network" and is_boolean(v) -> v
         true -> default
       end}
    end)
  end

  @doc """
  Applies `changes` (`block_private_network`, `allow_hosts`, `deny_hosts`; omitted keys kept) to `project` and saves
  it. Run it in a write transaction. Returns `{:ok, new, old}`.
  """
  @spec update(struct(), map()) :: {:ok, map(), map()} | {:error, Error.t() | Ecto.Changeset.t()}
  def update(project, changes) do
    project = Ket.Tenancy.lock_project(project)
    old = effective(project.settings)
    new = Map.merge(old, Map.new(changes, fn {k, v} -> {to_string(k), v} end))

    with :ok <- validate(new),
         new =
           Map.update!(new, "allow_hosts", &normalize/1)
           |> Map.update!("deny_hosts", &normalize/1),
         settings = Map.update(project.settings || %{}, "scripts", new, &Map.merge(&1, new)),
         {:ok, project} <- Ket.Tenancy.update_project(project, %{settings: settings}) do
      changed(project.id)
      {:ok, effective(project.settings), old}
    end
  end

  defp normalize(list), do: list |> Enum.map(&String.downcase(String.trim(&1))) |> Enum.uniq()

  defp validate(%{"block_private_network" => b}) when not is_boolean(b),
    do: invalid("block_private_network must be a boolean")

  defp validate(s) do
    Enum.reduce_while(@lists, :ok, fn k, :ok ->
      case validate_list(k, s[k]) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp validate_list(k, list) do
    cond do
      not is_list(list) or length(list) > @max_rules ->
        invalid("#{k} must be a list of at most #{@max_rules} entries")

      not Enum.all?(list, &(is_binary(&1) and byte_size(&1) <= 253)) ->
        invalid("#{k} entries must be host names, *.domains, IPs or CIDRs")

      true ->
        case Ket.Egress.parse_rules(Enum.map(list, &String.trim/1)) do
          {:ok, _} -> :ok
          {:error, bad} -> invalid("#{k}: #{inspect(bad)} is not a host, *.domain, IP or CIDR")
        end
    end
  end

  @doc """
  The parsed policy of `project_id`, cached per node for 10 s. App DB unreachable: the last cached policy for 2 s
  more, else `unavailable` (fail closed, never the permissive defaults).
  """
  @spec rules(String.t(), (String.t() -> struct() | nil)) :: t() | {:error, Error.t()}
  def rules(project_id, get_project \\ &Ket.Tenancy.get_project/1) do
    now = System.monotonic_time(:millisecond)

    case lookup(project_id) do
      {p, expires} when expires > now -> p
      cached -> load(project_id, now, cached, get_project)
    end
  end

  defp lookup(project_id) do
    case :ets.lookup(@table, project_id) do
      [{_, p, expires}] -> {p, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp load(project_id, now, cached, get_project) do
    s =
      case get_project.(project_id) do
        nil -> @defaults
        p -> effective(p.settings)
      end

    put(project_id, compile(s), now + @ttl_ms)
  rescue
    e ->
      Logger.warning(
        "script egress settings of #{project_id} unavailable: #{Exception.message(e)}"
      )

      case cached do
        {p, _} ->
          put(project_id, p, now + 2_000)

        nil ->
          {:error, Error.new(:unavailable, "the project's egress policy could not be loaded")}
      end
  end

  @doc false
  def compile(s) do
    rules = fn k ->
      case Ket.Egress.parse_rules(s[k]) do
        {:ok, r} -> r
        {:error, _} -> []
      end
    end

    %{
      block_private: s["block_private_network"],
      allow: rules.("allow_hosts"),
      deny: rules.("deny_hosts")
    }
  end

  defp put(project_id, p, expires) do
    :ets.insert(@table, {project_id, p, expires})
    p
  rescue
    ArgumentError -> p
  end

  @doc "Drops the cached policy of `project_id` on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(project_id) do
    :ets.delete(@table, project_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "After the outermost commit: clears `project_id`'s cached policy on every node."
  @spec changed(String.t()) :: :ok
  def changed(project_id) do
    Ket.Repo.after_commit(fn ->
      invalidate(project_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:script_egress, project_id})
    end)
  end

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end
