defmodule Ket.Messaging.Connections do
  @moduledoc """
  Channel connections of an environment (05 §2.3, §11.4). `target` is the Op target (`org_id`, `env_id`). Secrets
  are write-only: sealed in `Ket.Vault` (AAD `"messaging-channel:" <> id`), never returned; `secret_keys/1` says
  which are set. The first connection of a channel becomes its default; setting `is_default` moves the default.
  A `webhook` connection names a `Ket.Webhooks` endpoint of the env (or org) that receives the messages. A
  `script:<slug>` connection needs that script provider deployed in the env (`Ket.Messaging.ScriptProviders`) and
  keeps no secrets: its `ket-secret` config fields name project secrets.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Messaging.{Connection, Providers}

  @max_name 100

  @doc "Creates a connection: `provider`, `name`, `config`, `secrets`, `is_default`."
  @spec connect(map(), map()) :: {:ok, Connection.t()} | {:error, Error.t()}
  def connect(target, attrs) do
    config = attrs[:config] || %{}
    secrets = attrs[:secrets] || %{}

    with {:ok, p} <- Providers.resolve(target.env_id, attrs[:provider]),
         :ok <- name(attrs[:name]),
         :ok <- Providers.validate(p, config, secrets),
         :ok <- endpoint(target, p.name, config),
         id = Ket.ID.generate("chn"),
         {:ok, ct} <- seal(id, secrets) do
      Repo.transact_write(fn -> insert(target, id, p, attrs, config, ct) end)
    end
  end

  defp insert(target, id, p, attrs, config, ct) do
    first? = default_of(target.env_id, p.channel) == nil
    if attrs[:is_default] && !first?, do: clear_default(target.env_id, p.channel)

    %Connection{id: id}
    |> Ecto.Changeset.change(%{
      env_id: target.env_id,
      channel: p.channel,
      provider: p.name,
      name: attrs[:name],
      config: config,
      secret_ct: ct,
      is_default: first? or attrs[:is_default] == true
    })
    |> Ecto.Changeset.unique_constraint(:name, name: :channel_connections_env_id_name_index)
    |> Repo.insert()
    |> changeset_error()
  end

  @doc """
  Updates `name`, `config` (merged; a `nil` value removes the field), `secrets` (merged; `nil` removes),
  `is_default`. The provider cannot change.
  """
  @spec update(map(), String.t(), map()) :: {:ok, Connection.t()} | {:error, Error.t()}
  def update(target, id, attrs), do: Repo.transact_write(fn -> do_update(target, id, attrs) end)

  defp do_update(target, id, attrs) do
    with {:ok, c} <- get(target, id),
         {:ok, p} <- Providers.resolve(c.env_id, c.provider),
         {:ok, old} <- secrets(c),
         config = merge(c.config, attrs[:config]),
         secrets = merge(old, attrs[:secrets]),
         :ok <- if(attrs[:name], do: name(attrs[:name]), else: :ok),
         :ok <- Providers.validate(p, config, secrets),
         :ok <- endpoint(target, p.name, config),
         {:ok, ct} <- if(attrs[:secrets], do: seal(c.id, secrets), else: {:ok, c.secret_ct}) do
      apply_update(c, attrs, config, ct)
    end
  end

  defp apply_update(c, attrs, config, ct) do
    if attrs[:is_default] == true, do: clear_default(c.env_id, c.channel)
    # new config or secrets: the last channels.test no longer vouches for it
    changed? = config != c.config or attrs[:secrets] != nil

    changes =
      %{config: config, secret_ct: ct}
      |> put_if(:name, attrs[:name])
      |> put_if(:is_default, attrs[:is_default])

    changes = if changed?, do: Map.put(changes, :verified_at, nil), else: changes

    c
    |> Ecto.Changeset.change(changes)
    |> Ecto.Changeset.unique_constraint(:name, name: :channel_connections_env_id_name_index)
    |> Repo.update()
    |> changeset_error()
  end

  @doc "Soft-deletes a connection; another live connection of the channel becomes the default."
  @spec remove(map(), String.t()) :: {:ok, Connection.t()} | {:error, Error.t()}
  def remove(target, id) do
    Repo.transact_write(fn ->
      with {:ok, c} <- get(target, id), do: soft_delete(c)
    end)
  end

  defp soft_delete(c) do
    now = DateTime.utc_now()
    {:ok, gone} = Repo.update(Ecto.Changeset.change(c, deleted_at: now, is_default: false))
    if c.is_default, do: next_default(c)
    {:ok, gone}
  end

  @doc "A page of the env's live connections, oldest first; `opts` `limit`, `after`, `channel`."
  @spec page(map(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(target, opts) do
    q = live(target.env_id)
    q = if opts[:channel], do: from(c in q, where: c.channel == ^opts[:channel]), else: q
    Repo.Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "A live connection of the target's env."
  @spec get(map(), String.t()) :: {:ok, Connection.t()} | {:error, Error.t()}
  def get(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Connection.__schema__(:type, :id), id),
         %Connection{} = c <- Repo.one(from(c in live(target.env_id), where: c.id == ^id)) do
      {:ok, c}
    else
      _ -> {:error, Error.new(:not_found, "channel connection not found")}
    end
  end

  @doc "A live connection by id alone (callbacks name it in the URL)."
  @spec fetch(String.t()) :: {:ok, Connection.t()} | {:error, Error.t()}
  def fetch(id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Connection.__schema__(:type, :id), id),
         %Connection{deleted_at: nil} = c <- Repo.get(Connection, id) do
      {:ok, c}
    else
      _ -> {:error, Error.new(:not_found, "channel connection not found")}
    end
  end

  @doc "The env's default connection of `channel`, or nil."
  @spec default_of(String.t(), String.t()) :: Connection.t() | nil
  def default_of(env_id, channel),
    do: Repo.one(from(c in live(env_id), where: c.channel == ^channel and c.is_default, limit: 1))

  @doc "The decrypted secrets of a connection (`%{}` without any)."
  @spec secrets(Connection.t()) :: {:ok, map()} | {:error, Error.t()}
  def secrets(%Connection{secret_ct: nil}), do: {:ok, %{}}

  def secrets(%Connection{id: id, secret_ct: ct}) do
    with {:ok, json} <- Ket.Vault.decrypt(ct, aad(id)),
         {:ok, map} <- Jason.decode(json) do
      {:ok, map}
    else
      _ -> {:error, Error.new(:unavailable, "the connection's credentials cannot be decrypted")}
    end
  end

  @doc "The names of the secret fields that are set."
  @spec secret_keys(Connection.t()) :: [String.t()]
  def secret_keys(c) do
    case secrets(c) do
      {:ok, s} -> s |> Map.keys() |> Enum.sort()
      _ -> []
    end
  end

  @doc "The `Ket.Webhooks` endpoint `id` of the env, else of its org."
  @spec webhook_endpoint(String.t(), String.t(), String.t()) ::
          {:ok, struct()} | {:error, Error.t()}
  def webhook_endpoint(org_id, env_id, id) do
    with {:error, _} <- Ket.Webhooks.get_endpoint(%{org_id: org_id, env_id: env_id}, id),
         do: Ket.Webhooks.get_endpoint(%{org_id: org_id, env_id: nil}, id)
  end

  @doc "Marks the connection verified now (a test send passed)."
  @spec verified!(Connection.t()) :: Connection.t()
  def verified!(c), do: Repo.update!(Ecto.Changeset.change(c, verified_at: DateTime.utc_now()))

  defp live(env_id),
    do: from(c in Connection, where: c.env_id == ^env_id and is_nil(c.deleted_at))

  defp next_default(c) do
    q =
      from(x in live(c.env_id),
        where: x.channel == ^c.channel,
        order_by: [asc: x.inserted_at],
        limit: 1
      )

    case Repo.one(q) do
      nil -> :ok
      next -> Repo.update!(Ecto.Changeset.change(next, is_default: true))
    end
  end

  defp clear_default(env_id, channel),
    do:
      Repo.update_all(from(c in live(env_id), where: c.channel == ^channel),
        set: [is_default: false]
      )

  defp seal(_id, s) when map_size(s) == 0, do: {:ok, nil}

  defp seal(id, s) do
    case Ket.Vault.encrypt(Jason.encode!(s), aad(id)) do
      {:ok, ct, _kid} -> {:ok, ct}
      {:error, _} -> {:error, Error.new(:unavailable, "no encryption key is configured")}
    end
  end

  defp aad(id), do: "messaging-channel:" <> id

  defp name(n) when is_binary(n) and byte_size(n) in 1..@max_name, do: :ok

  defp name(_),
    do:
      {:error, Error.new(:invalid_input, "name must be 1..#{@max_name} bytes", %{field: "name"})}

  # the endpoint must be one the env (or its org) owns
  defp endpoint(target, "webhook", %{"endpoint_id" => id}) do
    case webhook_endpoint(target.org_id, target.env_id, id) do
      {:ok, _} ->
        :ok

      _ ->
        {:error,
         Error.new(:invalid_input, "webhook endpoint not found", %{field: "config.endpoint_id"})}
    end
  end

  defp endpoint(_target, _provider, _config), do: :ok

  defp merge(old, nil), do: old || %{}

  defp merge(old, new),
    do: (old || %{}) |> Map.merge(new) |> Map.reject(fn {_, v} -> is_nil(v) end)

  defp put_if(m, _k, nil), do: m
  defp put_if(m, k, v), do: Map.put(m, k, v)

  defp changeset_error({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
  defp changeset_error(other), do: other
end
