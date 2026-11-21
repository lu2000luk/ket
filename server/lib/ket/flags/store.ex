defmodule Ket.Flags.Store do
  @moduledoc """
  Flag storage (05 §2.1): project-level definitions (`flags`), per-environment state (`flag_env_states`) and the
  revision log (`flag_revisions`). Flags are addressed by `key` within their project.

  Every write is one transaction (the caller's, or a new IMMEDIATE one) that validates with `Ket.Flags.Check`
  (rules compiled to KIR), writes the row(s), inserts a revision, bumps `version` of every state it touches and
  `environments.config_version` of every environment it touches. A definition change (create, update_definition,
  archive, restore) touches every live environment of the project: each state is re-validated against the new
  definition and gets a new version. After the outermost commit each touched environment gets
  `{:cfg_changed, :flags, config_version}` on `Ket.PubSub` topic `"cfg:<env_id>"` (05 §2.1, 01 §5.5).

  An environment without a state row (created after the flag's last change) reads the default state at `version` 1;
  the first write there stores version 2, so a version never names two different states. Reads report the
  effective `locality`: `server` when the flag's own rules and settings need it or any prerequisite (transitively) is
  `server` (the same rule `Ket.Flags.Payload` applies).

  Not here yet: target sets over 1000 ids, scheduled changes, rollout plans, `value_schema` enforcement, branch
  flags (R-15), dry runs.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Error, Repo, Tenancy}
  alias Ket.Flags.{Check, EnvFlag, EnvState, Flag, Revision}

  # 05 §9: json flag values per project (every env sees all of them)
  @max_json_bytes 524_288
  @alphabet ~c"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

  @doc "The PubSub topic of an environment's config changes (01 §8)."
  @spec topic(String.t()) :: String.t()
  def topic(env_id), do: "cfg:" <> env_id

  # --- reads --------------------------------------------------------------------------------------------------

  @doc "The definition of `key` in the project, archived or not."
  @spec get_definition(String.t(), String.t()) :: {:ok, Flag.t()} | {:error, Error.t()}
  def get_definition(project_id, key) do
    case Repo.one(
           from f in Flag,
             where: f.project_id == ^project_id and f.key == ^key and is_nil(f.deleted_at)
         ) do
      nil -> not_found(key)
      flag -> {:ok, flag}
    end
  end

  @doc "Flag `key` as environment `env_id` sees it, archived or not."
  @spec get(String.t(), String.t()) :: {:ok, EnvFlag.t()} | {:error, Error.t()}
  def get(env_id, key) do
    with {:ok, _env} <- env(env_id) do
      case Enum.find(list(env_id, archived: true), &(&1.key == key)) do
        nil -> not_found(key)
        flag -> {:ok, flag}
      end
    end
  end

  @doc "The environment's flags by key; `archived: true` includes archived ones."
  @spec list(String.t(), keyword()) :: [EnvFlag.t()]
  def list(env_id, opts \\ []) do
    case env(env_id) do
      {:ok, env} ->
        env
        |> env_query(opts[:archived] == true)
        |> Repo.all()
        |> Enum.map(&env_flag(env.id, &1))
        |> effective_locality()

      _ ->
        []
    end
  end

  # a flag with a server-locality prerequisite is server locality (fixpoint; prerequisites are a DAG <= 5 deep)
  defp effective_locality(flags) do
    server = for f <- flags, f.locality == :server, into: MapSet.new(), do: f.key
    server = propagate(flags, server)
    for f <- flags, do: if(f.key in server, do: %{f | locality: :server}, else: f)
  end

  defp propagate(flags, set) do
    more =
      for f <- flags,
          not MapSet.member?(set, f.key),
          Enum.any?(f.prerequisites || [], &MapSet.member?(set, &1["flag"])),
          do: f.key

    if more == [], do: set, else: propagate(flags, MapSet.union(set, MapSet.new(more)))
  end

  @doc """
  Every non-archived flag of the environment with its state, for the snapshot / payload build (05 §4.3, §6.1),
  sorted by key: plain maps (`Ket.Flags.Payload` reads them with `f[:field]`) with the `Ket.Flags.EnvFlag` fields
  (= 05 §2.1 column names); `value_type` and `locality` are strings as in the payload.
  """
  @spec list_for_payload(String.t()) :: [map()]
  def list_for_payload(env_id) do
    for e <- list(env_id),
        do: %{
          Map.from_struct(e)
          | value_type: to_string(e.value_type),
            locality: to_string(e.locality)
        }
  end

  # --- definition writes --------------------------------------------------------------------------------------

  @doc "Creates a flag in the project (`attrs`: `Ket.Flags.Check.def_fields/0`, atom keys); state rows for every env."
  @spec create(String.t(), map(), Actor.t()) :: {:ok, Flag.t()} | {:error, Error.t()}
  def create(project_id, attrs, actor) do
    tx(fn ->
      with {:ok, d} <- Check.definition(attrs, nil),
           :ok <- json_budget(d, project_id, nil),
           do: save_definition(%Flag{project_id: project_id, salt: salt()}, d, actor, true)
    end)
  end

  @doc """
  Changes definition fields (not `value_type`). Refused while another flag's prerequisite needs the old key or a
  removed variant; every env state must stay valid (a removed variant may not be served anywhere).
  """
  @spec update_definition(String.t(), String.t(), map(), Actor.t()) ::
          {:ok, Flag.t()} | {:error, Error.t()}
  def update_definition(project_id, key, attrs, actor) do
    tx(fn ->
      with {:ok, flag} <- live_definition(project_id, key),
           {:ok, d} <- Check.definition(attrs, flag),
           :ok <- dependents_ok(flag, d),
           :ok <- json_budget(d, project_id, flag.id),
           do: save_definition(flag, d, actor)
    end)
  end

  @doc "Archives a flag: it leaves payloads (05 §7.2). Refused while it is another live flag's prerequisite."
  @spec archive(String.t(), String.t(), Actor.t()) :: {:ok, Flag.t()} | {:error, Error.t()}
  def archive(project_id, key, actor) do
    tx(fn ->
      with {:ok, flag} <- live_definition(project_id, key),
           :ok <- dependents_ok(flag, nil),
           do: save_definition(flag, %{archived_at: DateTime.utc_now()}, actor)
    end)
  end

  @doc "Restores an archived flag."
  @spec restore(String.t(), String.t(), Actor.t()) :: {:ok, Flag.t()} | {:error, Error.t()}
  def restore(project_id, key, actor) do
    tx(fn ->
      with {:ok, flag} <- get_definition(project_id, key),
           :ok <- check(flag.archived_at != nil, :conflict, "flag #{key} is not archived"),
           :ok <- json_budget(flag, project_id, flag.id),
           do: save_definition(flag, %{archived_at: nil}, actor)
    end)
  end

  # --- state writes -------------------------------------------------------------------------------------------

  @doc "Changes the env state of a live flag (`attrs`: `Ket.Flags.Check.state_fields/0` but `enabled`)."
  @spec update(String.t(), String.t(), map(), Actor.t()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def update(env_id, key, attrs, actor),
    do: write_state(env_id, key, Map.take(attrs, Check.state_fields() -- [:enabled]), actor)

  @doc "Kill switch (05 §4.4): sets only `enabled`; stored rules are not recompiled."
  @spec toggle(String.t(), String.t(), boolean(), Actor.t()) ::
          {:ok, EnvFlag.t()} | {:error, Error.t()}
  def toggle(env_id, key, enabled, actor),
    do: write_state(env_id, key, %{enabled: enabled}, actor)

  defp write_state(env_id, key, changes, actor) do
    tx(fn ->
      with {:ok, env} <- env(env_id),
           {:ok, flag} <- live_definition(env.project_id, key),
           {:ok, _row} <- put_state(flag, env.id, changes, actor, false),
           do: get(env.id, key)
    end)
  end

  # --- internals ----------------------------------------------------------------------------------------------

  defp save_definition(flag, d, actor, new? \\ false) do
    cs =
      flag
      |> Ecto.Changeset.cast(d, [:archived_at | Check.def_fields()])
      |> Ecto.Changeset.unique_constraint(:key, name: :flags_project_id_key_index)
      |> Ecto.Changeset.foreign_key_constraint(:owner_member_id)
      |> Ecto.Changeset.foreign_key_constraint(:project_id)

    with {:ok, flag} <- result(Repo.insert_or_update(cs)),
         {:ok, _} <- revision(flag.id, nil, def_version(flag.id), definition_json(flag), actor),
         :ok <- touch_envs(flag, actor, new?),
         do: {:ok, flag}
  end

  defp touch_envs(flag, actor, new?) do
    flag.project_id
    |> Tenancy.list_environments()
    |> Enum.reduce_while(:ok, fn env, :ok ->
      case put_state(flag, env.id, %{}, actor, new?) do
        {:ok, _} -> {:cont, :ok}
        {:error, e} -> {:halt, {:error, %{e | message: "environment #{env.slug}: #{e.message}"}}}
      end
    end)
  end

  # `new?`: the flag is being created, so a missing row is its first state (version 1), not the virtual default
  defp put_state(flag, env_id, changes, actor, new?) do
    existing = Repo.get_by(EnvState, flag_id: flag.id, env_id: env_id)
    base = Map.take(existing || default_state(flag, env_id), Check.state_fields())
    prereqs? = Map.get(changes, :prerequisites, base.prerequisites) not in [nil, []]
    graph = if prereqs?, do: graph(flag, env_id), else: %{}

    with {:ok, s} <- Check.state(changes, base, flag, graph),
         {:ok, row} <- write_row(existing, if(new?, do: 1, else: 2), flag, env_id, s, actor),
         {:ok, _} <- revision(flag.id, env_id, row.version, state_json(row), actor) do
      changed(env_id)
      {:ok, row}
    end
  end

  defp write_row(nil, version, flag, env_id, s, actor),
    do:
      %EnvState{flag_id: flag.id, env_id: env_id}
      |> Ecto.Changeset.change(Map.merge(s, %{version: version, updated_by: actor_id(actor)}))
      |> Repo.insert()
      |> result()

  defp write_row(existing, _version, _flag, _env_id, s, actor),
    do:
      existing
      |> Ecto.Changeset.change(
        Map.merge(s, %{version: existing.version + 1, updated_by: actor_id(actor)})
      )
      |> Repo.update()
      |> result()

  defp changed(env_id) do
    version = Tenancy.bump_config_version(env_id)

    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ket.PubSub, topic(env_id), {:cfg_changed, :flags, version})
    end)
  end

  defp default_state(flag, env_id) do
    [%{"key" => off} | _] = flag.variants

    %EnvState{
      flag_id: flag.id,
      env_id: env_id,
      version: 1,
      enabled: false,
      off_variant: off,
      default_serve: %{"variant" => off},
      rules: [],
      targets: %{},
      prerequisites: [],
      bucket_by: "user",
      # 05 §9: exposures are off by default for remote config
      track_exposures: flag.value_type != :json,
      hook_enabled: false,
      allow_user_overrides: false,
      allow_script_control: false,
      locality: :local
    }
  end

  defp revision(flag_id, env_id, version, state, actor) do
    %Revision{
      flag_id: flag_id,
      env_id: env_id,
      version: version,
      state: state,
      actor_kind: Atom.to_string(actor.kind),
      actor_id: actor_id(actor)
    }
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:version,
      name: :flag_revisions_flag_id_env_id_version_index
    )
    |> Repo.insert()
    |> result()
  end

  defp def_version(flag_id) do
    max =
      Repo.one(
        from r in Revision,
          where: r.flag_id == ^flag_id and is_nil(r.env_id),
          select: max(r.version)
      )

    (max || 0) + 1
  end

  defp definition_json(flag),
    do: json(Map.take(flag, [:salt, :archived_at, :value_type | Check.def_fields()]))

  defp state_json(row), do: json(Map.take(row, EnvFlag.state_fields()))
  defp json(map), do: map |> Jason.encode!() |> Jason.decode!()

  # the env's other live flags, for prerequisite checks
  defp graph(flag, env_id) do
    from(f in Flag,
      left_join: s in EnvState,
      on: s.flag_id == f.id and s.env_id == ^env_id,
      where:
        f.project_id == ^flag.project_id and f.id != ^flag.id and is_nil(f.archived_at) and
          is_nil(f.deleted_at),
      select: {f.key, f.variants, s.prerequisites}
    )
    |> Repo.all()
    |> Map.new(fn {k, vs, ps} ->
      {k, %{variants: Enum.map(vs, & &1["key"]), prerequisites: ps || []}}
    end)
  end

  # other live flags whose prerequisites name this flag: `d` nil = archive, else the new definition
  defp dependents_ok(flag, d) do
    uses =
      from(s in EnvState,
        join: f in Flag,
        on: f.id == s.flag_id,
        where:
          f.project_id == ^flag.project_id and f.id != ^flag.id and is_nil(f.archived_at) and
            is_nil(f.deleted_at),
        select: {f.key, s.prerequisites}
      )
      |> Repo.all()
      |> Enum.flat_map(fn {k, ps} ->
        for %{"flag" => f, "variants" => vs} <- ps, f == flag.key, do: {k, vs}
      end)

    case Enum.find(uses, &breaks?(&1, flag.key, d)) do
      nil -> :ok
      {k, _} -> {:error, Error.new(:conflict, "flag #{k} uses #{flag.key} as a prerequisite")}
    end
  end

  defp breaks?(_use, _key, nil), do: true

  defp breaks?({_, vs}, key, d),
    do: d.key != key or vs -- Enum.map(d.variants, & &1["key"]) != []

  defp json_budget(%{value_type: :json, variants: variants}, project_id, flag_id) do
    others =
      Repo.all(
        from f in Flag,
          where:
            f.project_id == ^project_id and f.value_type == ^:json and is_nil(f.archived_at) and
              is_nil(f.deleted_at),
          select: {f.id, f.variants}
      )

    total =
      Enum.sum(
        for {id, vs} <- [{nil, variants} | others],
            id == nil or id != flag_id,
            v <- vs,
            do: byte_size(Jason.encode!(v["value"]))
      )

    check(
      total <= @max_json_bytes,
      :invalid_input,
      "json flag values of a project are at most 512 KB in total"
    )
  end

  defp json_budget(_d, _project_id, _flag_id), do: :ok

  defp env_query(env, archived?) do
    q =
      from f in Flag,
        left_join: s in EnvState,
        on: s.flag_id == f.id and s.env_id == ^env.id,
        where: f.project_id == ^env.project_id and is_nil(f.deleted_at),
        order_by: f.key,
        select: {f, s}

    if archived?, do: q, else: where(q, [f], is_nil(f.archived_at))
  end

  defp env_flag(env_id, {flag, state}),
    do: EnvFlag.new(flag, state || default_state(flag, env_id))

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env}
    end
  end

  defp live_definition(project_id, key) do
    case get_definition(project_id, key) do
      {:ok, %Flag{archived_at: nil} = flag} -> {:ok, flag}
      {:ok, _} -> {:error, Error.new(:conflict, "flag #{key} is archived")}
      error -> error
    end
  end

  defp not_found(key), do: {:error, Error.new(:not_found, "flag #{inspect(key)} not found")}

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}

  defp check(true, _code, _msg), do: :ok
  defp check(false, code, msg), do: {:error, Error.new(code, msg)}

  defp actor_id(%Actor{id: id, kind: kind}), do: id || Atom.to_string(kind)

  # not a secret: it only decorrelates the buckets of different flags (05 §4.1)
  defp salt, do: for(_ <- 1..8, into: "", do: <<Enum.random(@alphabet)>>)
end
