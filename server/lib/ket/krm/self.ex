defmodule Ket.Krm.Self do
  @moduledoc """
  The self-monitor ("Install KRM on this node", 26 §10) and the instance KRM settings (`krm_instance_settings.*`,
  `krm_self.*`).

  Settings live in the `instance_settings` row `krm` (JSON): `public_downloads` (default true, read by the downloads
  of 26 §11.4) and `self`: `enabled` (every node), `env_id` (nil: the first production environment, 26 §28 open
  default 2) and `nodes` (per-node overrides, `%{"ket@10.0.0.4" => false}`). A node runs the self-monitor when its
  override says so, else when `enabled` does.

  Each node with the `api` role runs `Ket.Krm.Local`, which creates its own monitor `ket@<hostname>` (`self = true`,
  profile `ket-self`) in that environment, serves the agent API on the local socket and supervises the bundled KRM.
  A change is applied on every node at once (`Ket.Krm.Local.apply_all/1`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Error
  alias Ket.Krm.{Local, Monitor}
  alias Ket.Repo

  @key "krm"
  @profile "ket-self"
  # Ket's own processes (26 §10.2): the BEAM, the workerd it supervises and the symbolizer it starts when needed
  @watches ["beam.smp", "workerd", "ket-symbolizer"]
  @defaults %{
    "public_downloads" => true,
    "self" => %{"enabled" => false, "env_id" => nil, "nodes" => %{}}
  }

  @doc "The built-in profile of the self-monitors (26 §10.2)."
  def profile_name, do: @profile

  @doc "The stored settings over the defaults."
  @spec settings() :: map()
  def settings do
    stored =
      case Repo.one(from(s in "instance_settings", where: s.key == ^@key, select: s.value)) do
        nil -> %{}
        raw -> decode(raw)
      end

    self = Map.merge(@defaults["self"], Map.get(stored, "self") || %{})

    @defaults
    |> Map.merge(Map.take(stored, ["public_downloads"]))
    |> Map.put("self", self)
  end

  defp decode(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  @doc """
  Merges `changes` (`public_downloads`, `self` keys `enabled`, `env_id`, `nodes`) into the stored settings: `{:ok,
  settings, diff}` with the audit diff `%{key => [old, new]}`. An `env_id` must name a live environment.
  """
  @spec update(map()) :: {:ok, map(), map()} | {:error, Error.t()}
  def update(changes) do
    old = settings()
    self = Map.merge(old["self"], Map.get(changes, "self", %{}))

    new =
      old
      |> Map.merge(Map.take(changes, ["public_downloads"]))
      |> Map.put("self", self)

    with :ok <- env_ok(self["env_id"]) do
      Repo.insert_all(
        "instance_settings",
        [%{key: @key, value: Jason.encode!(new)}],
        on_conflict: {:replace, [:value]},
        conflict_target: :key
      )

      diff =
        for {k, v} <- flatten(new),
            flatten(old)[k] != v,
            into: %{},
            do: {k, [flatten(old)[k], v]}

      {:ok, new, diff}
    end
  end

  defp flatten(s),
    do:
      Map.merge(
        %{"public_downloads" => s["public_downloads"]},
        Map.new(s["self"], fn {k, v} -> {"self.#{k}", v} end)
      )

  defp env_ok(nil), do: :ok

  defp env_ok(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "no environment #{env_id}")}
      _ -> :ok
    end
  end

  @doc "Whether the node named `node_name` runs the self-monitor under `settings`."
  @spec enabled_on?(map(), String.t()) :: boolean()
  def enabled_on?(settings, node_name),
    do: Map.get(settings["self"]["nodes"] || %{}, node_name, settings["self"]["enabled"]) == true

  @doc "The environment the self-monitors write into: the setting, else the first production environment."
  @spec env(map()) :: map() | nil
  def env(settings) do
    case settings["self"]["env_id"] do
      nil -> Ket.Tenancy.first_production_environment()
      id -> Ket.Tenancy.get_environment(id)
    end
  end

  @doc "This node's self-monitor name: `ket@` and the host name, lowercased to the monitor name rule."
  @spec monitor_name(String.t()) :: String.t()
  def monitor_name(hostname) do
    host =
      hostname
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9._-]+/, "-")
      |> String.trim_leading("-")
      |> String.slice(0, 63)

    "ket@" <> if(host == "", do: "node", else: host)
  end

  @doc "The host name of this machine."
  @spec hostname() :: String.t()
  def hostname do
    {:ok, h} = :inet.gethostname()
    to_string(h)
  end

  @doc """
  The self-monitor `name` in `env`, created with the `ket-self` profile when missing; an existing monitor of that
  name (a Railway replica monitor the poller already adopted, 27 §15) is adopted and marked `self`. Without one,
  the Railway replica monitor of this node's `replica_id` (`RAILWAY_REPLICA_ID`, created by the poller while KRM
  was off here) is renamed to `name` and adopted, so one Nodes row carries both. A disabled one is enabled again.
  """
  @spec ensure_monitor(map(), String.t(), String.t() | nil) ::
          {:ok, Monitor.t()} | {:error, term()}
  def ensure_monitor(env, name, replica_id \\ replica_id()) do
    target = target(env)

    case Ket.Krm.get_monitor(target, name) do
      {:ok, m} ->
        adopt(m, %{})

      {:error, _} ->
        case replica_monitor(env.id, replica_id) do
          %Monitor{} = m -> adopt(m, %{name: name})
          nil -> create_self(target, name)
        end
    end
  end

  defp adopt(m, changes) do
    with {:ok, m} <-
           m |> Monitor.changeset(changes) |> Ecto.Changeset.change(self: true) |> Repo.update(),
         do: Ket.Krm.set_enabled(m, true)
  end

  # the Railway replica monitor of this node (platform_ref.replica_id), when the poller made one
  defp replica_monitor(_env_id, nil), do: nil

  defp replica_monitor(env_id, replica_id) do
    from(m in Monitor, where: m.env_id == ^env_id and m.platform == "railway" and not m.self)
    |> Repo.all()
    |> Enum.find(&((&1.platform_ref || %{})["replica_id"] == replica_id))
  end

  defp replica_id do
    case System.get_env("RAILWAY_REPLICA_ID") do
      nil -> nil
      v -> if String.trim(v) == "", do: nil, else: String.trim(v)
    end
  end

  defp create_self(target, name) do
    with {:ok, p} <- ensure_profile(target) do
      Ket.Krm.create_monitor(
        target,
        %{name: name, self: true, description: "Ket node #{node()}", profile_ids: [p.id]},
        nil
      )
    end
  end

  defp ensure_profile(target) do
    case Ket.Krm.get_profile(target, @profile) do
      {:ok, p} ->
        {:ok, p}

      {:error, _} ->
        Ket.Krm.create_profile(
          target,
          %{
            name: @profile,
            description: "Ket's self-monitors (Install KRM on this node)",
            config: %{
              "labels" => %{"ket_self" => "true"},
              "collectors" => %{
                "process_watch" => %{
                  "watches" => for(p <- @watches, do: %{"name" => p, "match" => %{"name" => p}})
                }
              }
            }
          },
          nil
        )
    end
  end

  defp target(env) do
    prj = Ket.Tenancy.get_project(env.project_id)
    %{org_id: prj.org_id, project_id: prj.id, env_id: env.id, env: env}
  end

  @doc """
  The view the Ops answer: the settings, the effective environment and every node running `Ket.Krm.Local` with its
  state (`Ket.Krm.Local.status/1`).
  """
  @spec view(map()) :: map()
  def view(settings) do
    env = env(settings)

    %{
      public_downloads: settings["public_downloads"],
      enabled: settings["self"]["enabled"],
      env_id: settings["self"]["env_id"],
      effective_env_id: env && env.id,
      node_overrides: settings["self"]["nodes"],
      nodes: Local.statuses()
    }
  end
end
