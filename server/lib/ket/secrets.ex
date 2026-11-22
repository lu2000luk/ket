defmodule Ket.Secrets do
  @moduledoc """
  Project secrets (03 §11): a named secret per project with one value per environment, stored as `Ket.Vault`
  envelopes (`secrets`, `secret_values`). Values never leave this module except through `reveal/4` (Op
  `secrets.reveal`, audited) and `value/3` (the scripts bridge: `secrets.get`, secret-ref substitution in
  `net.fetch`); listings show versions and fingerprints only.

  Names: `[A-Za-z_][A-Za-z0-9_-]{0,63}`, unique per project among live secrets; a secret ref is
  `https://ket-secret.invalid/<name>` (ADR-22). Values: 1 byte to 64 KiB of UTF-8.

  Versions: `rotate/6` adds version n+1 for one environment; the previous version stays revealable for 24 h
  (`revoked_at` in the future), then it is revoked (`revoke_previous: true` revokes it at once, for a leaked
  value). Every reader gets the newest version. `delete/2` soft-deletes the secret and erases its values; the name
  can be reused. `purge_revoked/0` erases the ciphertext of revoked versions (the daily `Ket.Secrets.Jobs.Rewrap`).

  Keyring rotation (01 §13): `rewrap/1` re-wraps the data keys of values whose kid is a keyring key other than the
  active one (or any keyring key once `KET_KMS_URI` is set) under the active backend, in batches, payloads untouched;
  `kids/0` is the inventory per kid. A value whose kid is in neither backend cannot be read (`unavailable`).

  Plaintext cache: `value/3` keeps decrypted values for 60 s in `Ket.Secrets.Cache` (process memory, never a shared
  ETS table); every change clears the project's entries on every node after commit (PubSub `ket:secrets`).

  Org secrets (04 §4.1, §11): `org_id` set, `project_id` NULL, one value with `env_id` NULL that every project and
  environment shares; names unique per org. `create_org/4`, `get_org/2`, `rotate_org/5`, `delete_org/2` and
  `org_value/2` (cached like `value/3`, keyed by the org). No Op exposes them: the AI provider Ops own the org keys
  they create (`ai_provider_<slug>_key`), and project members never read or replace them.
  """
  use Boundary,
    deps: [Ket.Error, Ket.ID, Ket.Repo, Ket.Storage, Ket.Tenancy, Ket.Vault],
    exports: [Cache, Jobs.Rewrap, Secret, Value]

  import Ecto.Query

  alias Ket.{Error, Repo, Vault}
  alias Ket.Secrets.{Cache, Secret, Value}
  alias Ket.Secrets.Jobs.Rewrap

  @grace_s 86_400
  @max_value 65_536
  @topic "ket:secrets"

  @type project :: %{org_id: String.t(), project_id: String.t()}

  @doc "Oban crontab (`Ket.Jobs`): the daily purge of revoked versions and keyring rewrap, on the default queue."
  def jobs, do: [queues: [], crontab: [Rewrap.cron()]]

  @doc "The PubSub topic of change messages `{:secrets_changed, project_id}`."
  def topic, do: @topic

  @doc "How long a replaced version stays readable (s)."
  def grace_s, do: @grace_s

  @doc """
  Creates a secret of `project`. `attrs`: `name`, `description?`, `values?` (`%{env_id => value}`, each env of the
  project). `created_by` is recorded on each value (an actor id).
  """
  @spec create(project(), map(), String.t()) :: {:ok, Secret.t()} | {:error, term()}
  def create(%{org_id: org_id, project_id: project_id}, attrs, created_by) do
    values = attrs[:values] || attrs["values"] || %{}

    tx(fn ->
      with :ok <- valid_values(values),
           {:ok, s} <-
             %Secret{org_id: org_id, project_id: project_id}
             |> Secret.changeset(Map.drop(attrs, [:values, "values"]))
             |> Repo.insert(),
           :ok <- put_values(s, values, created_by) do
        changed(project_id)
        {:ok, s}
      end
    end)
  end

  defp put_values(s, values, created_by) do
    Enum.reduce_while(values, :ok, fn {env_id, v}, :ok ->
      case put_value(s, env_id, v, created_by) do
        {:ok, _} -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  @doc "A live secret of the project by name or `sec_` id."
  @spec get(String.t(), String.t()) :: {:ok, Secret.t()} | {:error, Error.t()}
  def get(project_id, ref) when is_binary(ref) do
    q = from(s in Secret, where: s.project_id == ^project_id and is_nil(s.deleted_at))

    q =
      case Ket.ID.decode(ref, "sec") do
        {:ok, _} -> where(q, [s], s.id == ^ref)
        :error -> where(q, [s], s.name == ^ref)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no secret #{inspect(ref)} in this project")}
      s -> {:ok, s}
    end
  end

  @doc "A page of the project's live secrets, by name (`Ket.Repo.Page`)."
  @spec page(String.t(), keyword()) ::
          {:ok, {[Secret.t()], String.t() | nil}} | {:error, Error.t()}
  def page(project_id, opts) do
    q = from(s in Secret, where: s.project_id == ^project_id and is_nil(s.deleted_at))
    Repo.Page.query(q, [asc: :name, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The names of the live secrets (project or org) with `ids`: `%{id => name}`."
  @spec names([String.t()]) :: %{String.t() => String.t()}
  def names([]), do: %{}

  def names(ids) do
    from(s in Secret, where: s.id in ^ids and is_nil(s.deleted_at), select: {s.id, s.name})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  The current version of each environment's value of the secrets with `ids`: `%{secret_id => [%{env_id, version,
  fingerprint, kid, created_by, updated_at}]}`, never the value.
  """
  @spec versions([String.t()]) :: %{String.t() => [map()]}
  def versions([]), do: %{}

  def versions(ids) do
    now = DateTime.utc_now()

    from(v in Value,
      where: v.secret_id in ^ids and (is_nil(v.revoked_at) or v.revoked_at > ^now),
      order_by: [asc: v.env_id, desc: v.version]
    )
    |> Repo.all()
    # the newest version per (secret, env)
    |> Enum.uniq_by(&{&1.secret_id, &1.env_id})
    |> Enum.group_by(& &1.secret_id, fn v ->
      %{
        env_id: v.env_id,
        version: v.version,
        fingerprint: v.fingerprint,
        kid: v.kid,
        created_by: v.created_by,
        updated_at: v.inserted_at
      }
    end)
  end

  @doc """
  Sets a new value of the secret for `env_id`: version n+1; the replaced version stays revealable for 24 h, or is
  revoked at once with `revoke_previous: true`. Returns the secret and `%{env_id, version, fingerprint,
  previous_version}`.
  """
  @spec rotate(String.t(), String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Secret.t(), map()} | {:error, Error.t()}
  def rotate(project_id, ref, env_id, value, created_by, opts \\ []) do
    tx(fn ->
      with {:ok, s} <- get(project_id, ref),
           :ok <- valid_value(value),
           {:ok, info} <- put_value(lock(s), env_id, value, created_by, opts) do
        Repo.update_all(from(x in Secret, where: x.id == ^s.id),
          set: [updated_at: DateTime.utc_now()]
        )

        changed(project_id)
        {:ok, {s, info}}
      end
    end)
    |> case do
      {:ok, {s, info}} -> {:ok, s, info}
      e -> e
    end
  end

  @doc "Soft-deletes the secret and erases every value of it."
  @spec delete(String.t(), String.t()) :: {:ok, Secret.t()} | {:error, Error.t()}
  def delete(project_id, ref) do
    tx(fn ->
      with {:ok, s} <- get(project_id, ref) do
        erase(s)
        changed(project_id)
        {:ok, s}
      end
    end)
  end

  @doc "Creates an org secret (`attrs`: `name`, `description?`) with its one value (nil: none yet)."
  @spec create_org(String.t(), map(), String.t() | nil, String.t()) ::
          {:ok, Secret.t()} | {:error, term()}
  def create_org(org_id, attrs, value, created_by) do
    tx(fn ->
      with {:ok, s} <-
             %Secret{org_id: org_id, project_id: nil}
             |> Secret.changeset(attrs)
             |> Repo.insert(),
           {:ok, _} <- first_org_value(s, value, created_by) do
        changed(org_id)
        {:ok, s}
      end
    end)
  end

  defp first_org_value(_s, nil, _by), do: {:ok, nil}
  defp first_org_value(s, value, created_by), do: put_value(s, nil, value, created_by)

  @doc "A live org secret of `org_id` by name or `sec_` id."
  @spec get_org(String.t(), String.t()) :: {:ok, Secret.t()} | {:error, Error.t()}
  def get_org(org_id, ref) when is_binary(ref) do
    q =
      from(s in Secret,
        where: s.org_id == ^org_id and is_nil(s.project_id) and is_nil(s.deleted_at)
      )

    q =
      case Ket.ID.decode(ref, "sec") do
        {:ok, _} -> where(q, [s], s.id == ^ref)
        :error -> where(q, [s], s.name == ^ref)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no org secret #{inspect(ref)}")}
      s -> {:ok, s}
    end
  end

  @doc "Sets a new value of an org secret (version n+1; `revoke_previous:` as `rotate/6`)."
  @spec rotate_org(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Secret.t(), map()} | {:error, Error.t()}
  def rotate_org(org_id, ref, value, created_by, opts \\ []) do
    tx(fn ->
      with {:ok, s} <- get_org(org_id, ref),
           :ok <- valid_value(value),
           {:ok, info} <- put_value(lock(s), nil, value, created_by, opts) do
        Repo.update_all(from(x in Secret, where: x.id == ^s.id),
          set: [updated_at: DateTime.utc_now()]
        )

        changed(org_id)
        {:ok, {s, info}}
      end
    end)
    |> case do
      {:ok, {s, info}} -> {:ok, s, info}
      e -> e
    end
  end

  @doc "Soft-deletes an org secret and erases its values."
  @spec delete_org(String.t(), String.t()) :: {:ok, Secret.t()} | {:error, Error.t()}
  def delete_org(org_id, ref) do
    tx(fn ->
      with {:ok, s} <- get_org(org_id, ref) do
        erase(s)
        changed(org_id)
        {:ok, s}
      end
    end)
  end

  @doc "The current value of org secret `name` (cached 60 s per node like `value/3`)."
  @spec org_value(String.t(), String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def org_value(org_id, name) do
    key = {org_id, nil, name}

    case Cache.fetch(key) do
      {:ok, v} ->
        {:ok, v}

      {:miss, gen} ->
        with true <- Secret.valid_name?(name),
             {:ok, s} <- get_org(org_id, name),
             {:ok, v} <- readable(s, nil, nil),
             {:ok, plain} <- open(v) do
          Cache.put(key, plain, gen)
          {:ok, plain}
        else
          false -> {:error, Error.new(:not_found, "no org secret #{inspect(name)}")}
          e -> e
        end
    end
  end

  @doc """
  The plaintext of the secret in `env_id`: the current version, or `version` while it is current or within its
  24 h grace. Returns `{:ok, value, version}`.
  """
  @spec reveal(String.t(), String.t(), String.t(), pos_integer() | nil) ::
          {:ok, String.t(), pos_integer()} | {:error, Error.t()}
  def reveal(project_id, ref, env_id, version \\ nil) do
    with {:ok, s} <- get(project_id, ref),
         {:ok, v} <- readable(s, env_id, version),
         {:ok, plain} <- open(v),
         do: {:ok, plain, v.version}
  end

  # the newest readable version (current, or replaced within its grace), or exactly `version`
  defp readable(s, env_id, version) do
    now = DateTime.utc_now()

    q =
      from(v in Value,
        where: v.secret_id == ^s.id and (is_nil(v.revoked_at) or v.revoked_at > ^now),
        where: ^env_match(env_id),
        order_by: [desc: v.version],
        limit: 1
      )

    q = if version, do: where(q, [v], v.version == ^version), else: q

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "#{s.name} has no such value in this environment")}
      v -> {:ok, v}
    end
  end

  @doc """
  The current value of secret `name` in `env_id` of `project_id`, for the scripts bridge: cached 60 s per node.
  `not_found` when the secret or its value in that environment does not exist.
  """
  @spec value(String.t(), String.t(), String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def value(project_id, env_id, name) do
    key = {project_id, env_id, name}

    case Cache.fetch(key) do
      {:ok, v} ->
        {:ok, v}

      {:miss, gen} ->
        with {:ok, v, _} <- reveal_by_name(project_id, env_id, name) do
          Cache.put(key, v, gen)
          {:ok, v}
        end
    end
  end

  # by name only: a `sec_` id is not a secret ref
  defp reveal_by_name(project_id, env_id, name) do
    if Secret.valid_name?(name),
      do: reveal(project_id, name, env_id),
      else: {:error, Error.new(:not_found, "no secret #{inspect(name)} in this project")}
  end

  @doc "After the outermost commit: drops the cached values of a project (or an org, for org secrets) on every node."
  @spec changed(String.t()) :: :ok
  def changed(project_id) do
    Repo.after_commit(fn ->
      Cache.drop(project_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:secrets_changed, project_id})
    end)
  end

  @doc """
  Re-wraps up to `limit` values whose data key is wrapped by a non-active keyring key under the active backend
  (`Ket.Vault.rewrap/1`; payloads untouched). Returns `%{rewrapped, failed, remaining}`; `remaining` counts what is
  still to do (a value that failed stays there).
  """
  @spec rewrap(pos_integer()) :: %{
          rewrapped: non_neg_integer(),
          failed: non_neg_integer(),
          remaining: non_neg_integer()
        }
  def rewrap(limit \\ 500) do
    stale = Vault.stale_kids()

    rows =
      if stale == [],
        do: [],
        else: Repo.all(from(v in Value, where: v.kid in ^stale, limit: ^limit))

    {ok, failed} =
      Enum.reduce(rows, {0, 0}, fn v, {ok, failed} ->
        case Vault.rewrap(v.ciphertext) do
          {:ok, ct, kid} ->
            # compare-and-set on the old kid: a concurrent rotation of the row wins
            {n, _} = Repo.update_all(row(v), set: [ciphertext: ct, kid: kid])
            {ok + n, failed}

          {:error, _} ->
            {ok, failed + 1}
        end
      end)

    %{rewrapped: ok, failed: failed, remaining: count_kids(stale)}
  end

  defp count_kids([]), do: 0

  defp count_kids(kids),
    do: Repo.one(from(v in Value, where: v.kid in ^kids, select: count()))

  defp row(v) do
    q =
      from(x in Value,
        where: x.secret_id == ^v.secret_id and x.version == ^v.version and x.kid == ^v.kid
      )

    if v.env_id, do: where(q, [x], x.env_id == ^v.env_id), else: where(q, [x], is_nil(x.env_id))
  end

  @doc """
  The stored values per kid: `[%{kid, values, current, known}]` (`current`: wrapped by the active backend; `known`:
  the configuration can unwrap it).
  """
  @spec kids() :: [map()]
  def kids do
    from(v in Value, group_by: v.kid, select: {v.kid, count()}, order_by: v.kid)
    |> Repo.all()
    |> Enum.map(fn {kid, n} ->
      %{kid: kid, values: n, current: Vault.current?(kid), known: Vault.known?(kid)}
    end)
  end

  @doc "Erases every value version whose revocation time has passed; returns how many."
  @spec purge_revoked() :: non_neg_integer()
  def purge_revoked do
    now = DateTime.utc_now()

    {n, _} =
      Repo.delete_all(from(v in Value, where: not is_nil(v.revoked_at) and v.revoked_at <= ^now))

    n
  end

  # --- internals ---------------------------------------------------------------------------------------------

  defp put_value(%Secret{} = s, env_id, value, created_by, opts \\ []) do
    with :ok <- valid_value(value),
         {:ok, env_id} <- env_of(s.project_id, env_id) do
      now = DateTime.utc_now()

      prev =
        Repo.one(
          from(v in Value,
            where: v.secret_id == ^s.id,
            where: ^env_match(env_id),
            select: max(v.version)
          )
        )

      version = (prev || 0) + 1
      # the replaced versions stay readable for in-flight work, then they are revoked (03 §11)
      revoke_at = if opts[:revoke_previous], do: now, else: DateTime.add(now, @grace_s)

      case Vault.encrypt(value, aad(s.id, env_id, version)) do
        {:ok, ct, kid} ->
          Repo.update_all(
            from(v in Value,
              where: v.secret_id == ^s.id and is_nil(v.revoked_at),
              where: ^env_match(env_id)
            ),
            set: [revoked_at: revoke_at]
          )

          Repo.insert!(%Value{
            secret_id: s.id,
            env_id: env_id,
            version: version,
            ciphertext: ct,
            kid: kid,
            fingerprint: Vault.fingerprint(value),
            created_by: created_by,
            inserted_at: now
          })

          {:ok,
           %{
             env_id: env_id,
             version: version,
             fingerprint: Vault.fingerprint(value),
             previous_version: prev
           }}

        {:error, :no_keys} ->
          {:error,
           Error.new(:unavailable, "no encryption keyring: set KET_ENCRYPTION_KEYS (01 §13)")}

        {:error, :kms_error} ->
          {:error, Error.new(:unavailable, "the KMS (KET_KMS_URI) could not wrap the data key")}
      end
    end
  end

  defp open(%Value{} = v) do
    case Vault.decrypt(v.ciphertext, aad(v.secret_id, v.env_id, v.version)) do
      {:ok, plain} ->
        {:ok, plain}

      {:error, :unknown_kid} ->
        {:error, Error.new(:unavailable, "the key #{v.kid} is not in KET_ENCRYPTION_KEYS")}

      {:error, :invalid} ->
        {:error, Error.new(:unavailable, "the stored value does not decrypt")}

      {:error, :kms_error} ->
        {:error, Error.new(:unavailable, "the KMS (KET_KMS_URI) could not unwrap the data key")}
    end
  end

  defp aad(secret_id, env_id, version), do: "sec:#{secret_id}:#{env_id}:#{version}"

  defp env_of(project_id, env_id) when is_binary(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      %{project_id: ^project_id, id: id} -> {:ok, id}
      _ -> {:error, Error.new(:not_found, "no environment #{inspect(env_id)} in this project")}
    end
  end

  # an org secret (no project) has one value for every environment
  defp env_of(nil, nil), do: {:ok, nil}

  defp env_of(_project_id, _env_id),
    do: {:error, Error.new(:invalid_input, "env_id must be an env_ id")}

  defp env_match(nil), do: dynamic([v], is_nil(v.env_id))
  defp env_match(env_id), do: dynamic([v], v.env_id == ^env_id)

  defp erase(%Secret{id: id}) do
    Repo.delete_all(from(v in Value, where: v.secret_id == ^id))

    {1, _} =
      Repo.update_all(from(x in Secret, where: x.id == ^id),
        set: [deleted_at: DateTime.utc_now()]
      )

    :ok
  end

  defp valid_values(values) when is_map(values) and map_size(values) <= 100 do
    Enum.reduce_while(values, :ok, fn {_env, v}, :ok ->
      case valid_value(v) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp valid_values(_),
    do: {:error, Error.new(:invalid_input, "values must map env ids to strings")}

  defp valid_value(v) when is_binary(v) and byte_size(v) in 1..@max_value do
    if String.valid?(v),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "a secret value must be UTF-8 text")}
  end

  defp valid_value(_),
    do:
      {:error,
       Error.new(:invalid_input, "a secret value is 1 byte to #{@max_value} bytes of text")}

  # inside a caller's transaction (every write Op) its rollback covers this work too
  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  # concurrent rotations of one secret serialize (SQLite: the IMMEDIATE write transaction already does)
  defp lock(%Secret{id: id} = s) do
    if Repo.dialect() == :postgres,
      do: Repo.one!(from(x in Secret, where: x.id == ^id, lock: "FOR UPDATE")),
      else: s
  end
end
