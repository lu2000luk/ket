defmodule Ket.Legal.Sealed do
  @moduledoc """
  Encryption at rest of legal personal data (22 §14.5, §25). A row's JSON (`sealed` + `kid`: a party's people, a
  version's text, a signer, the client facts of a trail event, the seal key and stored signatures) is a `Ket.Vault` envelope bound to the row id. A version's PDF is AES-256-GCM under the random
  `file_key` inside its row's envelope, bound to its object key, so rotating the vault key (`rewrap/1`) never touches
  an object, and a document's files die with its row.

  Without a vault backend rows are stored as plain JSON (`kid` nil) and files as they are, like the objects of
  `Ket.Storage.Encrypted`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo, Vault}
  alias Ket.Legal.{DocumentVersion, Event, Party, Request, Settings, Signer, Subscriber, Trail}

  @schemas [Party, DocumentVersion, Signer, Event, Settings, Subscriber, Request]
  @magic "KLF1"

  @doc "`%{sealed:, kid:}` of `map` for the row `id`."
  @spec seal(map(), String.t()) ::
          {:ok, %{sealed: binary(), kid: String.t() | nil}} | {:error, Error.t()}
  def seal(map, id) do
    json = Jason.encode!(map)

    case Vault.backend() && Vault.encrypt(json, "legal:" <> id) do
      nil ->
        {:ok, %{sealed: json, kid: nil}}

      {:ok, envelope, kid} ->
        {:ok, %{sealed: envelope, kid: kid}}

      {:error, _} ->
        {:error,
         Error.new(
           :unavailable,
           "the key service (KMS) did not answer, nothing was saved: try again"
         )}
    end
  end

  @doc "The map `seal/2` stored on `row`."
  @spec open(struct()) :: {:ok, map()} | {:error, Error.t()}
  def open(%{sealed: nil}), do: {:ok, %{}}
  def open(%{sealed: json, kid: nil}), do: {:ok, Jason.decode!(json)}
  def open(%Event{} = x), do: decrypt(x.sealed, Trail.aad(x.envelope_id))
  def open(%{sealed: envelope, id: id}), do: decrypt(envelope, id)

  defp decrypt(envelope, id) do
    case Vault.decrypt(envelope, "legal:" <> id) do
      {:ok, json} -> {:ok, Jason.decode!(json)}
      {:error, _} -> {:error, unreadable(id)}
    end
  end

  defp unreadable(id),
    do:
      Error.new(
        :unavailable,
        "#{id} cannot be decrypted: the key that sealed it is missing from KET_ENCRYPTION_KEYS (or the KMS does " <>
          "not answer); put the old key back behind the active one"
      )

  @doc "A new file key (base64) when a vault backend protects it, else nil."
  @spec file_key() :: String.t() | nil
  def file_key, do: if(Vault.backend(), do: Base.encode64(:crypto.strong_rand_bytes(32)))

  @doc "`bin` as stored at `object_key` under a `file_key/0`."
  @spec seal_file(binary(), String.t() | nil, String.t()) :: binary()
  def seal_file(bin, nil, _object_key), do: bin

  def seal_file(bin, file_key, object_key) do
    iv = :crypto.strong_rand_bytes(12)

    {ct, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        Base.decode64!(file_key),
        iv,
        bin,
        object_key,
        true
      )

    <<@magic, iv::binary, tag::binary, ct::binary>>
  end

  @doc "The file `seal_file/3` stored."
  @spec open_file(binary(), String.t() | nil, String.t()) :: {:ok, binary()} | {:error, :invalid}
  def open_file(bin, nil, _object_key), do: {:ok, bin}

  def open_file(<<@magic, iv::binary-12, tag::binary-16, ct::binary>>, file_key, object_key) do
    case :crypto.crypto_one_time_aead(
           :aes_256_gcm,
           Base.decode64!(file_key),
           iv,
           ct,
           object_key,
           tag,
           false
         ) do
      bin when is_binary(bin) -> {:ok, bin}
      :error -> {:error, :invalid}
    end
  end

  def open_file(_bin, _file_key, _object_key), do: {:error, :invalid}

  @doc """
  Moves up to `limit` rows per table from a non-active keyring key to the active backend (`vault.rewrap`, 01 §13).
  Rows stored before a vault backend existed stay plain: their files are too.
  """
  @spec rewrap(pos_integer()) :: %{
          rewrapped: non_neg_integer(),
          failed: non_neg_integer(),
          remaining: non_neg_integer()
        }
  def rewrap(limit \\ 500) do
    case Vault.stale_kids() do
      [] ->
        %{rewrapped: 0, failed: 0, remaining: 0}

      stale ->
        done = Enum.flat_map(@schemas, &rewrap_table(&1, stale, limit))
        ok = Enum.count(done, & &1)

        %{
          rewrapped: ok,
          failed: length(done) - ok,
          remaining:
            Enum.sum_by(
              @schemas,
              &Repo.aggregate(from(r in &1, where: r.kid in ^stale), :count)
            )
        }
    end
  end

  defp rewrap_table(schema, stale, limit) do
    for r <- Repo.all(from(r in schema, where: r.kid in ^stale, limit: ^limit)) do
      case Vault.rewrap(r.sealed) do
        {:ok, envelope, kid} ->
          # compare-and-set: an edit meanwhile already sealed the row anew
          Repo.update_all(
            from(x in schema, where: ^key(r), where: x.sealed == ^r.sealed),
            set: [sealed: envelope, kid: kid]
          )

          true

        _ ->
          false
      end
    end
  end

  defp key(%Event{} = x), do: [envelope_id: x.envelope_id, seq: x.seq]
  defp key(r), do: [id: r.id]

  @doc "Sealed rows per kid, like `Ket.Secrets.kids/0`."
  @spec kids() :: [map()]
  def kids do
    for schema <- @schemas,
        {kid, n} <-
          Repo.all(
            from(r in schema,
              where: not is_nil(r.kid),
              group_by: r.kid,
              select: {r.kid, count()}
            )
          ),
        do: %{kid: kid, values: n, current: Vault.current?(kid), known: Vault.known?(kid)}
  end
end
