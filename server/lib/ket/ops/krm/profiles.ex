defmodule Ket.Ops.Krm.ProfilesList do
  @moduledoc "Op `krm_profiles.list` (26 §5.2)."
  alias Ket.Ops.Krm.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmProfilesListInput", Page.search_input("name or description"))
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.ProfileView

    OpenApiSpex.schema(%{
      title: "KrmProfilesListOutput",
      type: :object,
      properties: %{profiles: %Schema{type: :array, items: ProfileView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "krm_profiles.list",
    summary: "List KRM config profiles",
    description: """
    Lists the environment's KRM config profiles in list order, paged with limit/after; q searches name and
    description. A profile is a partial monitor config (collectors, intervals, filters, labels, retention, …)
    that monitors stack in their own order (later wins) between the env defaults and the monitor's own overrides.
    Each has the ids of the monitors using it.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm-profiles"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{profiles: [Schemas.profile_example()], next: nil},
        note: "one profile"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Ket.Krm.list_profiles(opts[:target], Page.opts(input)),
         do: {:ok, %{profiles: views(opts[:target].env_id, rows), next: next}}
  end

  @doc false
  def views(env_id, profiles) do
    users = Ket.Krm.profile_users(env_id, Enum.map(profiles, & &1.id))
    Enum.map(profiles, &Schemas.profile(&1, users[&1.id] || []))
  end
end

defmodule Ket.Ops.Krm.ProfilesGet do
  @moduledoc "Op `krm_profiles.get` (26 §5.2)."
  alias Ket.Ops.Krm.{ProfilesList, ProfileView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmProfilesGetInput", %{profile: Schemas.profile_ref()}, [:profile])
    )
  end

  use Ket.Op,
    name: "krm_profiles.get",
    summary: "Get a KRM config profile",
    description:
      "Reads one KRM config profile (`krp_` id or name) with its partial config and the monitors using it.",
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: ProfileView,
    http: {:get, "/api/v1/environments/:env_id/krm-profiles/:profile"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, profile: "linux-web"},
        output: Schemas.profile_example(),
        note: "by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Ket.Krm.get_profile(opts[:target], input.profile),
         do: {:ok, hd(ProfilesList.views(p.env_id, [p]))}
  end
end

defmodule Ket.Ops.Krm.ProfilesCreate do
  @moduledoc "Op `krm_profiles.create` (26 §5.2)."
  alias Ket.Ops.Krm.{ProfilesList, ProfileView, Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input(
        "KrmProfilesCreateInput",
        %{
          name: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 100,
            description: "unique per environment"
          },
          description: %Schema{type: :string, maxLength: 2000},
          config:
            Schemas.json("a partial monitor config (krm_config.schema); unset keys fall through")
        },
        [:name]
      )
    )
  end

  use Ket.Op,
    name: "krm_profiles.create",
    summary: "Create a KRM config profile",
    description: """
    Creates a KRM config profile, last in the list: name (unique per env), description and config, a partial
    monitor config validated against krm_config.schema (e.g. {"collectors": {"disk": {"interval": "60s"}},
    "labels": {"role": "web"}}). Assign it with krm_monitors.update profile_ids. A vault:<secret name> reference in it
    needs secrets:reveal (never a model).
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: ProfileView,
    http: {:post, "/api/v1/environments/:env_id/krm-profiles"},
    risk: :write,
    toolset: :monitors,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          name: "linux-web",
          description: "web nodes",
          config: %{
            "collectors" => %{"disk" => %{"interval" => "60s"}},
            "labels" => %{"role" => "web"}
          }
        },
        output: Schemas.profile_example(%{monitor_ids: []}),
        note: "slower disk usage, a role label"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Map.take(Ket.Op.params(input), [:name, :description, :config])

    seen = VaultRefs.seen(opts[:target], [])

    with {:ok, p} <- Ket.Krm.create_profile(opts[:target], attrs, actor.id),
         :ok <- VaultRefs.allowed(actor, opts[:target], [], seen),
         do: {:ok, hd(ProfilesList.views(p.env_id, [p])), Ket.Krm.opt_ins_changed(nil, p.config)}
  end
end

defmodule Ket.Ops.Krm.ProfilesUpdate do
  @moduledoc "Op `krm_profiles.update` (26 §5.2)."
  alias Ket.Ops.Krm.{ProfilesList, ProfileView, Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input(
        "KrmProfilesUpdateInput",
        %{
          profile: Schemas.profile_ref(),
          name: %Schema{type: :string, minLength: 1, maxLength: 100},
          description: %Schema{type: :string, maxLength: 2000, nullable: true},
          config: Schemas.json("replaces the profile's partial config")
        },
        [:profile]
      )
    )
  end

  use Ket.Op,
    name: "krm_profiles.update",
    summary: "Change a KRM config profile",
    description: """
    Changes a KRM config profile (`krp_` id or name): name, description (null clears), config (replaces it whole).
    Every monitor using it whose resolved config changes gets a new config version, pushed live; refused when a
    monitor's config would turn invalid. Adding a vault:<secret name> reference, or changing where a target with one
    connects, needs secrets:reveal (never a model).
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: ProfileView,
    http: {:patch, "/api/v1/environments/:env_id/krm-profiles/:profile"},
    risk: :write,
    toolset: :monitors,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          profile: "linux-web",
          config: %{
            "collectors" => %{"disk" => %{"interval" => "30s"}},
            "labels" => %{"role" => "web"}
          }
        },
        output:
          Schemas.profile_example(%{
            config: %{
              "collectors" => %{"disk" => %{"interval" => "30s"}},
              "labels" => %{"role" => "web"}
            }
          }),
        note: "re-time disk usage on every web node"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.merge(Ket.Op.nulls(opts, [:description]))
      |> Map.take([:name, :description, :config])

    with {:ok, old} <- Ket.Krm.get_profile(opts[:target], input.profile),
         users = Ket.Krm.profile_users(old.env_id, [old.id])[old.id],
         seen = VaultRefs.seen(opts[:target], users),
         {:ok, p} <- Ket.Krm.update_profile(old, attrs, actor.id),
         :ok <- VaultRefs.allowed(actor, opts[:target], users, seen),
         do:
           {:ok, hd(ProfilesList.views(p.env_id, [p])),
            Ket.Krm.opt_ins_changed(old.config, p.config)}
  end
end

defmodule Ket.Ops.Krm.ProfilesDelete do
  @moduledoc "Op `krm_profiles.delete` (26 §5.2)."
  alias Ket.Ops.Krm.{ProfileView, Schemas, VaultRefs}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmProfilesDeleteInput", %{profile: Schemas.profile_ref()}, [:profile])
    )
  end

  use Ket.Op,
    name: "krm_profiles.delete",
    summary: "Delete a KRM config profile",
    description: """
    Deletes a KRM config profile (`krp_` id or name). Monitors using it drop it from their profile_ids and get a
    new config version without its keys.
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: ProfileView,
    http: {:delete, "/api/v1/environments/:env_id/krm-profiles/:profile"},
    risk: :destructive,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, profile: "linux-web"},
        output: Schemas.profile_example(%{monitor_ids: []}),
        note: "an unused profile"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, p} <- Ket.Krm.get_profile(opts[:target], input.profile),
         users = Ket.Krm.profile_users(p.env_id, [p.id])[p.id],
         seen = VaultRefs.seen(opts[:target], users),
         {:ok, p} <- Ket.Krm.delete_profile(p, actor.id),
         :ok <- VaultRefs.allowed(actor, opts[:target], users, seen),
         do: {:ok, Schemas.profile(p, []), %{name: [p.name, nil]}}
  end
end

defmodule Ket.Ops.Krm.ProfilesReorder do
  @moduledoc "Op `krm_profiles.reorder` (26 §5.2)."
  alias Ket.Ops.Krm.{Schemas, VaultRefs}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input(
        "KrmProfilesReorderInput",
        %{
          profile_ids: %Schema{type: :array, items: %Schema{type: :string}, maxItems: 200},
          monitor: %Schema{
            type: :string,
            description:
              "reorder this monitor's assigned profiles (`krm_` id or name; same set, later wins)"
          }
        },
        [:profile_ids]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmProfilesReorderOutput",
      type: :object,
      properties: %{
        profile_ids: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the new order"
        },
        monitor_id: %Schema{type: :string, nullable: true},
        config_version: %Schema{
          type: :integer,
          nullable: true,
          description: "the monitor's version after"
        }
      }
    })
  end

  use Ket.Op,
    name: "krm_profiles.reorder",
    summary: "Reorder KRM config profiles",
    description: """
    Without monitor: sets the environment's profile list order (display only). With monitor (`krm_` id or name):
    reorders that monitor's assigned profiles; profile_ids must be exactly its profiles, each once. A later
    profile wins over an earlier one, so a new config version follows when the resolved config changes.
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm-profiles/reorder"},
    risk: :write,
    toolset: :monitors,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          monitor: "web-1",
          profile_ids: ["krp_01h455vb4pex5vsknk084sn03r", Schemas.ids().profile_id]
        },
        output: %{
          profile_ids: ["krp_01h455vb4pex5vsknk084sn03r", Schemas.ids().profile_id],
          monitor_id: Schemas.ids().monitor_id,
          config_version: 5
        },
        note: "let the second profile win"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, m} <- monitor(target, input.monitor),
         ids = if(m, do: [m.id], else: []),
         seen = VaultRefs.seen(target, ids),
         {:ok, res} <- Ket.Krm.reorder_profiles(target, input.profile_ids, m, actor.id),
         :ok <- VaultRefs.allowed(actor, target, ids, seen) do
      case res do
        %Ket.Krm.Monitor{} = m ->
          {:ok, %{profile_ids: m.profile_ids, monitor_id: m.id, config_version: m.config_version}}

        {rows, _next} ->
          {:ok, %{profile_ids: Enum.map(rows, & &1.id), monitor_id: nil, config_version: nil}}
      end
    end
  end

  defp monitor(_target, nil), do: {:ok, nil}
  defp monitor(target, ref), do: Ket.Krm.get_monitor(target, ref)
end
