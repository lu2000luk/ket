defmodule Ket.AI.Snapshot do
  @moduledoc """
  The env AI snapshot of 04 §4.3 for the hot path: ETS `:ket_ai_snapshot`, one entry per environment holding its
  effective providers compiled with that environment's key (`Ket.AI.Providers.effective/1`), its direct-access
  models (OD-57), its AI settings (`Ket.AI.Settings`, custom redaction patterns compiled) and the env facts the
  request row and the spend windows need (`org_id`, `project_id`, `retention_days`, the project timezone `tz`). A request reads it with one ETS lookup; no app-DB call while the entry is fresh.

  The request process that misses loads the entry (one effective-set read plus the 60 s secrets cache). An entry
  lives `@ttl_ms` (the secrets cache TTL, so a rotated key reaches the proxy within about two minutes) and is dropped
  on `{:ai_providers_changed, org_id}` or `{:secrets_changed, _}` (every entry) or `{:ai_direct_models_changed, env_id}` (that env), flushed
  locally by the writer and on other nodes by this process's PubSub subscription.

  Without the `ai` role running (no table) `get/1` loads uncached.
  """
  use GenServer

  import Ecto.Query

  alias Ket.AI.{DirectModel, Provider, Providers, Settings, Window}
  alias Ket.{Error, Repo}

  @table :ket_ai_snapshot
  @ttl_ms 60_000

  @type t :: %{
          providers: %{String.t() => Provider.t()},
          direct: %{{String.t(), String.t()} => :cancel | :drain},
          env: %{
            org_id: String.t() | nil,
            project_id: String.t() | nil,
            retention_days: pos_integer(),
            tz: String.t()
          },
          settings: %{
            log_level: :none | :metadata | :full,
            body_retention_days: pos_integer(),
            redact: [{String.t(), term()}]
          },
          at: integer()
        }

  @type target :: %{
          provider: Provider.t(),
          upstream_model: String.t(),
          on_client_abort: :cancel | :drain
        }

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(@table, {:gen, 0})
    Phoenix.PubSub.subscribe(Ket.PubSub, Providers.topic())
    Phoenix.PubSub.subscribe(Ket.PubSub, Ket.Secrets.topic())
    {:ok, nil}
  end

  @impl true
  def handle_info({:ai_providers_changed, _org_id}, s), do: {:noreply, flush_local(:all, s)}
  # a rotated provider key is a secret change (Ket.Secrets drops its cache before broadcasting)
  def handle_info({:secrets_changed, _owner_id}, s), do: {:noreply, flush_local(:all, s)}
  def handle_info({:ai_direct_models_changed, env_id}, s), do: {:noreply, flush_local(env_id, s)}
  def handle_info(_, s), do: {:noreply, s}

  @doc "The snapshot of `env_id` (loaded on a miss or when older than the TTL)."
  @spec get(String.t()) :: t()
  def get(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      [{_, %{at: at} = snap}] when now - at < @ttl_ms -> snap
      _ -> load_and_cache(env_id, now)
    end
  end

  defp lookup(env_id) do
    :ets.lookup(@table, env_id)
  rescue
    ArgumentError -> []
  end

  # an invalidation that lands while we load bumps the generation: that load is used once but not cached
  defp load_and_cache(env_id, now) do
    gen = generation()
    snap = load(env_id, now)
    if gen != nil and generation() == gen, do: :ets.insert(@table, {env_id, snap})
    snap
  end

  defp generation do
    :ets.lookup_element(@table, :gen, 2)
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, now) do
    direct =
      from(d in DirectModel,
        where: d.env_id == ^env_id,
        select: {{d.provider_id, d.upstream_model}, d.on_client_abort}
      )
      |> Repo.all()
      |> Map.new()

    env = Ket.Tenancy.get_environment(env_id)
    prj = env && Ket.Tenancy.get_project(env.project_id)
    ai = Settings.effective(env && env.settings)

    %{
      providers: Map.new(Providers.effective(env_id), &{&1.slug, &1}),
      direct: direct,
      env: %{
        org_id: prj && prj.org_id,
        project_id: env && env.project_id,
        retention_days: (env && env.retention_days) || 365,
        tz: if(prj && Window.valid_tz?(prj.timezone), do: prj.timezone, else: "UTC")
      },
      settings: %{
        log_level: Ket.AI.LogLevel.parse(ai["log_level"]),
        body_retention_days: ai["body_retention_days"],
        redact: Settings.compile(ai["redact_patterns"])
      },
      at: now
    }
  end

  @doc """
  Drops `env_id`'s entry (or every entry with `:all`) on this node and tells the other nodes. Called by
  `Ket.AI.Providers` after a change commits.
  """
  @spec flush(String.t() | :all, String.t() | nil) :: :ok
  def flush(:all, org_id) do
    flush_local(:all, :ok)
    Phoenix.PubSub.broadcast(Ket.PubSub, Providers.topic(), {:ai_providers_changed, org_id})
  end

  def flush(env_id, _org_id) do
    flush_local(env_id, :ok)
    Phoenix.PubSub.broadcast(Ket.PubSub, Providers.topic(), {:ai_direct_models_changed, env_id})
  end

  defp flush_local(which, ret) do
    :ets.update_counter(@table, :gen, 1)

    if which == :all,
      do: :ets.match_delete(@table, {:_, %{at: :_}}),
      else: :ets.delete(@table, which)

    ret
  rescue
    ArgumentError -> ret
  end

  @doc """
  Resolves a model name against `snap` (04 §2.2): `<provider_slug>/<upstream_model>` is direct access, allowed only
  when the model's toggle is on in this environment. Aliases arrive with #75; until then any other name is
  `unknown_model`. `vk` callers need `allow_raw_models` for direct names (§10.4), which arrives with #82.
  """
  @spec resolve(t(), String.t() | nil, atom()) :: {:ok, [target()]} | {:error, Error.t()}
  def resolve(_snap, model, _key_kind) when model in [nil, ""],
    do: {:error, Error.new(:unknown_model, "no model given and alias default is not configured")}

  # shortcut: vk keys get no direct access until #82 adds `allow_raw_models` to their settings
  def resolve(_snap, model, :vk),
    do: {:error, Error.new(:model_not_allowed, "this key may not use #{model} directly")}

  def resolve(snap, model, _key_kind) do
    with [slug, upstream] when upstream != "" <- String.split(model, "/", parts: 2),
         %Provider{} = p <- Map.get(snap.providers, slug) do
      case Map.fetch(snap.direct, {p.id, upstream}) do
        :error ->
          {:error,
           Error.new(
             :model_not_allowed,
             "direct access to #{model} is off in this environment (ai_direct_models.set)"
           )}

        {:ok, _} when not p.usable ->
          {:error,
           Error.new(
             :no_healthy_target,
             "provider #{slug} cannot serve this environment: #{p.unusable_reason}"
           )}

        {:ok, abort} ->
          {:ok, [%{provider: p, upstream_model: upstream, on_client_abort: abort}]}
      end
    else
      _ -> {:error, Error.new(:unknown_model, "unknown model #{inspect(model)}")}
    end
  end
end
