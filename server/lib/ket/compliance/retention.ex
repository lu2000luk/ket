defmodule Ket.Compliance.Retention do
  @moduledoc """
  Retention policies (06 §5.5): `retention_policies (env_id, data_kind, days, updated_at)`, one row per kind whose
  retention differs from its default (no row = the default). `kinds/0` is the table of 06 §5.5.1 with each kind's
  default and bounds; `events` defaults to the environment's `retention_days`, `user_kv` and `computed` are off
  (kept until the user is erased) unless `days` (inactive days) is set.

  Writers stamp `retention_days` per kind at ingest (`effective/1`, cached in `Ket.Ingest.EnvConfig` as
  `retention`), so ClickHouse TTLs follow the policy for new rows. Shortening a kind with ClickHouse tables or
  objects schedules `Ket.Compliance.Jobs.ApplyRetention` for that env and kind (one per day, coalesced) to delete
  the existing rows past the new cutoff; lengthening applies to new rows only ("existing data keeps its old
  expiry"). The daily `PurgeObjects` and `PurgeAppData` jobs remove expired objects and app-DB rows
  (`Ket.Compliance.Retention.Stores`).

  A change bumps the env's config version and broadcasts `{:cfg_changed, :retention, version}` on `cfg:<env_id>`,
  so every node reloads its env snapshot.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.Jobs.ApplyRetention
  alias Ket.Compliance.Retention.Stores
  alias Ket.{Error, Repo}

  defmodule Policy do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "retention_policies" do
      field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
      field :data_kind, :string, primary_key: true
      field :days, :integer
      field :updated_at, :utc_datetime_usec
    end
  end

  # {kind, default days (:env = environments.retention_days, nil = off), min, max, stores}
  @kinds [
    {"events", :env, 1, 3650,
     "ClickHouse events, sessions, heatmap points, per-user event counts"},
    {"sessions_release", 90, 7, 3650, "ClickHouse release sessions"},
    {"crash_occurrences", 90, 7, 3650, "ClickHouse crash occurrences"},
    {"attachments", 30, 1, 365, "object storage: crash attachments and minidumps"},
    {"debug_artifacts", 180, 7, 3650, "object storage: debug artifacts, after last use"},
    {"feedback", 730, 30, 3650, "app DB feedback and its ClickHouse mirror"},
    {"feedback_media", 365, 1, 3650, "object storage: feedback screenshots"},
    {"replay", 30, 1, 365, "object storage and ClickHouse: session replay"},
    {"ai_requests", 90, 1, 3650, "ClickHouse AI request metadata"},
    # shortcut: the table keeps a fixed 30-day TTL, so the policy can only shorten it (enforced daily by DELETE);
    # add a per-row retention_days column to script_invocations to allow longer
    {"script_invocations", 30, 1, 30, "ClickHouse script invocations"},
    {"flag_exposures", 90, 7, 3650, "ClickHouse flag exposures"},
    {"deliveries", 180, 7, 3650, "ClickHouse message deliveries"},
    {"consent_records", 1825, 365, 3650, "ClickHouse consent records (5-year proof period)"},
    {"otel", 14, 1, 3650, "ClickHouse OpenTelemetry spans, traces and logs"},
    {"otel_metrics", 90, 1, 3650, "ClickHouse OpenTelemetry metric points"},
    {"audit_entries", 365, 90, 3650, "app DB audit log"},
    {"agent_transcripts", 90, 7, 3650, "agent transcripts"},
    {"user_kv", nil, 1, 3650,
     "app DB User Store keys and per-user shard state, by days without a write (off by default)"},
    {"computed", nil, 1, 3650,
     "app DB per-user computed values, by days without a write (off by default)"},
    {"dsr_records", 1095, 365, 3650,
     "app DB data subject requests; the identity and answers of accepted form submissions"},
    {"dsr_submissions", 90, 1, 3650, "app DB expired and rejected data request form submissions"},
    {"dsr_submissions_spam", 7, 1, 365, "app DB data request form submissions held as spam"}
  ]

  @names Enum.map(@kinds, &elem(&1, 0))

  @type kind :: %{
          kind: String.t(),
          default: pos_integer() | :env | nil,
          min: pos_integer(),
          max: pos_integer(),
          stores: String.t()
        }

  @doc "The data kinds of 06 §5.5.1 in table order."
  @spec kinds() :: [kind()]
  def kinds,
    do:
      for(
        {k, d, min, max, s} <- @kinds,
        do: %{kind: k, default: d, min: min, max: max, stores: s}
      )

  @doc "The kind names."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "Every kind's default days for an env whose `retention_days` is `env_days` (nil = off)."
  @spec defaults(pos_integer()) :: %{String.t() => pos_integer() | nil}
  def defaults(env_days \\ 365),
    do: Map.new(@kinds, fn {k, d, _, _, _} -> {k, if(d == :env, do: env_days, else: d)} end)

  @doc "The effective days per kind of `env` (an environment with `id` and `retention_days`); nil = off."
  @spec effective(map()) :: %{String.t() => pos_integer() | nil}
  def effective(env) do
    rows = Repo.all(from p in Policy, where: p.env_id == ^env.id, select: {p.data_kind, p.days})
    Map.merge(defaults(env.retention_days || 365), Map.new(rows))
  end

  @doc "The effective days of one kind of `env`."
  @spec days(map(), String.t()) :: pos_integer() | nil
  def days(env, kind) when kind in @names do
    case Repo.get_by(Policy, env_id: env.id, data_kind: kind) do
      %Policy{days: d} -> d
      nil -> defaults(env.retention_days || 365)[kind]
    end
  end

  @doc "Every policy row of the kinds across environments, as `{env_id, data_kind, days}`."
  @spec rows(String.t() | [String.t()]) :: [{String.t(), String.t(), pos_integer()}]
  def rows(kinds) do
    kinds = List.wrap(kinds)

    Repo.all(
      from p in Policy,
        where: p.data_kind in ^kinds,
        select: {p.env_id, p.data_kind, p.days},
        order_by: [p.env_id, p.data_kind]
    )
  end

  @doc "The policy view of every kind of `env` (see `view/3`)."
  @spec list(map()) :: [map()]
  def list(env) do
    rows =
      Map.new(
        Repo.all(from p in Policy, where: p.env_id == ^env.id),
        &{&1.data_kind, &1}
      )

    for k <- kinds(), do: view(env, k, rows[k.kind])
  end

  defp view(env, k, row) do
    default = if k.default == :env, do: env.retention_days || 365, else: k.default

    %{
      env_id: env.id,
      data_kind: k.kind,
      days: if(row, do: row.days, else: default),
      default_days: default,
      min_days: k.min,
      max_days: k.max,
      custom: row != nil,
      stores: k.stores,
      updated_at: row && row.updated_at
    }
  end

  @doc """
  Sets `kind`'s retention of `env` to `days` (within the kind's bounds), or back to its default with `nil`. Call
  inside the caller's write transaction. Returns the new view and `{old_days, new_days}`; a shorter retention
  schedules `ApplyRetention` for the kind's existing data.
  """
  @spec put(map(), String.t(), pos_integer() | nil) ::
          {:ok, map(), {pos_integer() | nil, pos_integer() | nil}} | {:error, Error.t()}
  def put(env, kind, days) do
    with {:ok, k} <- kind(kind),
         :ok <- bounds(k, days) do
      old = days(env, kind)

      if days == nil,
        do:
          Repo.delete_all(from p in Policy, where: p.env_id == ^env.id and p.data_kind == ^kind),
        else: upsert(env.id, kind, days)

      new = days(env, kind)
      changed(env.id)
      if shorter?(old, new), do: schedule_apply(env.id, kind)
      [view] = for k <- kinds(), k.kind == kind, do: view(env, k, policy(env.id, kind))
      {:ok, view, {old, new}}
    end
  end

  defp policy(env_id, kind), do: Repo.get_by(Policy, env_id: env_id, data_kind: kind)

  defp upsert(env_id, kind, days) do
    Repo.insert_all(
      Policy,
      [%{env_id: env_id, data_kind: kind, days: days, updated_at: DateTime.utc_now()}],
      on_conflict: {:replace, [:days, :updated_at]},
      conflict_target: [:env_id, :data_kind]
    )
  end

  @doc "Whether going from `old` to `new` days (nil = off/forever) shortens the retention."
  @spec shorter?(pos_integer() | nil, pos_integer() | nil) :: boolean()
  def shorter?(_old, nil), do: false
  def shorter?(nil, _new), do: true
  def shorter?(old, new), do: new < old

  defp kind(kind) do
    case Enum.find(kinds(), &(&1.kind == kind)) do
      nil -> {:error, Error.new(:invalid_input, "unknown data_kind #{inspect(kind)}")}
      k -> {:ok, k}
    end
  end

  defp bounds(_k, nil), do: :ok

  defp bounds(k, days) when is_integer(days) and days >= k.min and days <= k.max, do: :ok

  defp bounds(k, _days),
    do:
      {:error,
       Error.new(:invalid_input, "days for #{k.kind} must be between #{k.min} and #{k.max}", %{
         errors: [%{path: "/days", message: "must be between #{k.min} and #{k.max}"}]
       })}

  @doc """
  After an env's environment-level `retention_days` changed from `old` to `new` (`environments.update`): when the
  env has no `events` policy row and the retention got shorter, schedules `ApplyRetention` for its events.
  """
  @spec env_retention_changed(map(), pos_integer() | nil, pos_integer() | nil) :: :ok
  def env_retention_changed(env, old, new) do
    if shorter?(old, new) and policy(env.id, "events") == nil,
      do: schedule_apply(env.id, "events")

    changed(env.id)
  end

  @doc """
  Schedules `ApplyRetention` for `kind` of `env_id` at the next daily window (02:30 UTC), at most one pending
  job per env and kind. Kinds without ClickHouse tables or objects need none (`PurgeAppData` runs daily).
  """
  @spec schedule_apply(String.t(), String.t()) :: :ok
  def schedule_apply(env_id, kind) do
    # every node with an app DB runs Oban (`Ket.Jobs`); only tests run without one
    if Stores.applies?(kind) and Oban.whereis(Oban) != nil do
      {:ok, _} =
        %{"env_id" => env_id, "kind" => kind}
        |> ApplyRetention.new(scheduled_at: next_window(DateTime.utc_now()))
        |> Oban.insert()
    end

    :ok
  end

  @doc false
  def next_window(now) do
    today = DateTime.new!(DateTime.to_date(now), ~T[02:30:00], "Etc/UTC")
    if DateTime.compare(today, now) == :gt, do: today, else: DateTime.add(today, 86_400)
  end

  @doc "After the outermost commit: every node reloads `env_id`'s snapshot (`cfg:<env_id>`)."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    version = Ket.Tenancy.bump_config_version(env_id)

    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ket.PubSub, "cfg:" <> env_id, {:cfg_changed, :retention, version})
    end)

    :ok
  end
end
