defmodule Ket.Secrets do
  @moduledoc """
  Project secrets (03 §11): a named secret per project with one value per environment, stored as `Ket.Vault`
  envelopes (`secrets`, `secret_values`). Values never leave this module except through `reveal/4` (Op
  `secrets.reveal`, audited) and `value/3` (the scripts bridge: `secrets.get`, secret-ref substitution in
  `net.fetch`); listings show versions and fingerprints only.

  Names: `[A-Za-z_][A-Za-z0-9_-]{0,63}`, unique per project among live secrets; a secret ref is
  `https://ket-secret.invalid/<name>` (ADR-22). Values: 1 byte to 64 KiB of UTF-8.

  Versions: `rotate/5` adds version n+1 for one environment; the previous version stays revealable for 24 h
  (`revoked_at` in the future), then it is revoked. Every reader gets the newest version. `delete/2` soft-deletes the
  secret and erases its values; the name can be reused.

  Plaintext cache: `value/3` keeps decrypted values for 60 s in `Ket.Secrets.Cache` (process memory, never a shared
  ETS table); every change clears the project's entries on every node after commit (PubSub `ket:secrets`).

  shortcut: org secrets (org_id set, no env, 04 §4.1) have their columns but no functions yet; they arrive with
  org-level AI providers (#73).
  """
  use Boundary,
    deps: [Ket.Error, Ket.ID, Ket.Repo, Ket.Tenancy, Ket.Vault],
    exports: [Cache, Secret, Value]

  import Ecto.Query

  alias Ket.{Error, Repo, Vault}
  alias Ket.Secrets.{Cache, Secret, Value}

  @grace_s 86_400
  @max_value 65_536
  @topic "ket:secrets"

  @type project :: %{org_id: String.t(), project_id: String.t()}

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
  Sets a new value of the secret for `env_id`: version n+1; the replaced version stays revealable for 24 h. Returns
  the secret and `%{env_id, version, fingerprint, previous_version}`.
  """
  @spec rotate(String.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, Secret.t(), map()} | {:error, Error.t()}
  def rotate(project_id, ref, env_id, value, created_by) do
    tx(fn ->
      with {:ok, s} <- get(project_id, ref),
           :ok <- valid_value(value),
           {:ok, info} <- put_value(lock(s), env_id, value, created_by) do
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
        Repo.delete_all(from(v in Value, where: v.secret_id == ^s.id))

        {1, _} =
          Repo.update_all(from(x in Secret, where: x.id == ^s.id),
            set: [deleted_at: DateTime.utc_now()]
          )

        changed(project_id)
        {:ok, s}
      end
    end)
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
        where:
          v.secret_id == ^s.id and v.env_id == ^env_id and
            (is_nil(v.revoked_at) or v.revoked_at > ^now),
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

      :miss ->
        with {:ok, v, _} <- reveal_by_name(project_id, env_id, name) do
          Cache.put(key, v)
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

  @doc "After the outermost commit: drops the project's cached values on every node."
  @spec changed(String.t()) :: :ok
  def changed(project_id) do
    Repo.after_commit(fn ->
      Cache.drop(project_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:secrets_changed, project_id})
    end)
  end

  # --- internals ---------------------------------------------------------------------------------------------

  defp put_value(%Secret{} = s, env_id, value, created_by) do
    with :ok <- valid_value(value),
         {:ok, env_id} <- env_of(s.project_id, env_id) do
      now = DateTime.utc_now()

      prev =
        Repo.one(
          from(v in Value,
            where: v.secret_id == ^s.id and v.env_id == ^env_id,
            select: max(v.version)
          )
        )

      version = (prev || 0) + 1

      case Vault.encrypt(value, aad(s.id, env_id, version)) do
        {:ok, ct, kid} ->
          # the replaced versions stay readable for in-flight work, then they are revoked (03 §11)
          Repo.update_all(
            from(v in Value,
              where: v.secret_id == ^s.id and v.env_id == ^env_id and is_nil(v.revoked_at)
            ),
            set: [revoked_at: DateTime.add(now, @grace_s)]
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
    end
  end

  defp aad(secret_id, env_id, version), do: "sec:#{secret_id}:#{env_id}:#{version}"

  defp env_of(project_id, env_id) when is_binary(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      %{project_id: ^project_id, id: id} -> {:ok, id}
      _ -> {:error, Error.new(:not_found, "no environment #{inspect(env_id)} in this project")}
    end
  end

  defp env_of(_project_id, _env_id),
    do: {:error, Error.new(:invalid_input, "env_id must be an env_ id")}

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
