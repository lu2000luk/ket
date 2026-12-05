defmodule Ket.Messaging.Suppressions do
  @moduledoc """
  The env's suppression list (05 §2.3, §11.3 step 5): `sha256` of the normalized address per channel. Provider
  callbacks add hard bounces and complaints; members add `manual`, `invalid` or `unsubscribe_all` entries. Lookups
  and removals take the address and hash it, so the list itself holds none.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Messaging, Repo}
  alias Ket.Messaging.Suppression

  @reasons ~w(hard_bounce complaint unsubscribe_all manual invalid)

  @doc "Reasons."
  def reasons, do: @reasons

  @doc "Adds `address` (or an already computed hash) on `channel`; an existing entry keeps its first reason."
  @spec add(String.t(), String.t(), String.t() | {:hash, binary()}, String.t()) ::
          :ok | {:error, Error.t()}
  def add(env_id, channel, address, reason) when reason in @reasons do
    Repo.insert_all(
      Suppression,
      [
        %{
          env_id: env_id,
          channel: channel,
          address_hash: hash(address),
          reason: reason,
          inserted_at: DateTime.utc_now()
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:env_id, :channel, :address_hash]
    )

    :ok
  end

  def add(_env_id, _channel, _address, _reason),
    do: {:error, Error.new(:invalid_input, "unknown reason", %{field: "reason"})}

  @doc "Removes `address` from the list of `channel`; `not_found` when it is not on it."
  @spec remove(String.t(), String.t(), String.t()) :: {:ok, Suppression.t()} | {:error, Error.t()}
  def remove(env_id, channel, address) do
    case lookup(env_id, channel, hash(address)) do
      nil ->
        {:error, Error.new(:not_found, "the address is not suppressed")}

      s ->
        Repo.delete_all(
          from(x in Suppression,
            where:
              x.env_id == ^env_id and x.channel == ^channel and x.address_hash == ^s.address_hash
          )
        )

        {:ok, s}
    end
  end

  @doc "The entry of a hashed address, or nil."
  @spec lookup(String.t(), String.t(), binary()) :: Suppression.t() | nil
  def lookup(env_id, channel, hash) do
    Repo.one(
      from(s in Suppression,
        where: s.env_id == ^env_id and s.channel == ^channel and s.address_hash == ^hash
      )
    )
  end

  @doc "A page of the list, newest first; `opts` `limit`, `after`, `channel`, `reason`, `address` (exact)."
  @spec page(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, opts) do
    q = from(s in Suppression, where: s.env_id == ^env_id)
    q = if opts[:channel], do: from(s in q, where: s.channel == ^opts[:channel]), else: q
    q = if opts[:reason], do: from(s in q, where: s.reason == ^opts[:reason]), else: q

    q =
      if opts[:address],
        do: from(s in q, where: s.address_hash == ^hash(opts[:address])),
        else: q

    limit = (opts[:limit] || 50) |> min(200) |> max(1)

    with {:ok, q} <- seek(q, opts[:after]) do
      rows =
        Repo.all(
          from(s in q, order_by: [desc: s.inserted_at, desc: s.address_hash], limit: ^(limit + 1))
        )

      {page, more} = Enum.split(rows, limit)
      {:ok, {page, if(more != [], do: cursor(List.last(page)))}}
    end
  end

  # keyset cursor over (inserted_at, address_hash): the hash is binary, so not a `Ket.Repo.Page` cursor
  defp seek(q, nil), do: {:ok, q}

  defp seek(q, cursor) do
    with {:ok, raw} <- Base.url_decode64(cursor, padding: false),
         [ts, hex] <- String.split(raw, "|"),
         {:ok, at, _} <- DateTime.from_iso8601(ts),
         {:ok, h} <- Base.decode16(hex, case: :lower) do
      {:ok,
       from(s in q,
         where: s.inserted_at < ^at or (s.inserted_at == ^at and s.address_hash < ^h)
       )}
    else
      _ -> {:error, Error.new(:invalid_input, "after is not a cursor from this list")}
    end
  end

  defp cursor(s),
    do:
      Base.url_encode64(
        DateTime.to_iso8601(s.inserted_at) <> "|" <> Base.encode16(s.address_hash, case: :lower),
        padding: false
      )

  defp hash({:hash, h}), do: h
  defp hash(address), do: Messaging.address_hash(address)
end
