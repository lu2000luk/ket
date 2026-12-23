defmodule Ket.Legal.Trail do
  @moduledoc """
  The signing trail of an envelope (22 §14.4): one `legal_events` row per step, each with
  `hash = sha256(prev_hash ‖ canonical row)`, so a changed, removed or reordered row breaks every hash after it. The
  envelope row holds the head (`trail_seq`, `trail_hash`), which finds a cut off end, and completing an envelope writes
  the last hash into the main audit log.

  What identifies the person's device (IP, full user agent) is sealed; the chain covers its SHA-256 (with a random
  salt, an IP alone could be guessed), so it verifies without a key and stays valid when keys rotate.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Legal.{Envelope, Event, Render, Sealed}
  alias Ket.Repo.Page

  @doc """
  The client facts of a request ready for `append/2`: `client` has `ip`, `user_agent` (sealed), `browser`, `country`
  (kept plain). Slow (key service): call it before the transaction.
  """
  @spec client(String.t(), map() | nil) :: {:ok, map()} | {:error, Error.t()}
  def client(_envelope_id, nil), do: {:ok, %{}}

  def client(envelope_id, client) do
    facts = %{
      "ip" => client[:ip],
      "user_agent" => agent(client[:user_agent]),
      "salt" => Base.encode64(:crypto.strong_rand_bytes(16))
    }

    with {:ok, sealed} <- Sealed.seal(facts, aad(envelope_id)) do
      {:ok,
       Map.merge(sealed, %{
         client_sha256: digest(facts),
         browser: client[:browser],
         country: client[:country]
       })}
    end
  end

  @doc false
  # a header is any bytes, JSON is text
  def agent(nil), do: nil
  def agent(ua), do: ua |> String.replace_invalid("") |> String.slice(0, 500)

  @doc false
  # the row id a sealed event is bound to: its number is not known before the transaction
  def aad(envelope_id), do: envelope_id <> ":event"

  @doc """
  Adds an event to the chain of `e` inside the caller's transaction; `attrs`: `kind`, `actor` (a member, signer or
  `system`), `signer_id`, `doc_sha256`, `details` (no personal data) and `client` from `client/2`.
  """
  @spec append(Envelope.t(), map()) :: Event.t()
  def append(%Envelope{id: id}, attrs) do
    # the counter first: it locks the envelope, so two events never read the same head
    {1, _} = Repo.update_all(from(e in Envelope, where: e.id == ^id), inc: [trail_seq: 1])

    {seq, prev} =
      Repo.one!(from(e in Envelope, where: e.id == ^id, select: {e.trail_seq, e.trail_hash}))

    row =
      struct!(
        Event,
        attrs
        |> Map.get(:client, %{})
        |> Map.merge(Map.take(attrs, [:kind, :actor, :signer_id, :doc_sha256, :details]))
        |> Map.merge(%{
          envelope_id: id,
          seq: seq,
          prev_hash: prev,
          inserted_at: DateTime.utc_now()
        })
      )

    row = %{row | hash: hash(row)}
    row = Repo.insert!(row)

    {1, _} =
      Repo.update_all(from(e in Envelope, where: e.id == ^id), set: [trail_hash: row.hash])

    row
  end

  @doc "A page of the trail, oldest first."
  def list(envelope_id, page) do
    from(x in Event, where: x.envelope_id == ^envelope_id)
    |> Page.query([asc: :seq], page[:limit], page[:after])
  end

  @doc "The client facts of a row, opened."
  @spec open(Event.t()) :: {:ok, map()} | {:error, Error.t()}
  def open(%Event{} = x) do
    with {:ok, facts} <- Sealed.open(x), do: {:ok, Map.take(facts, ["ip", "user_agent"])}
  end

  @doc """
  Recomputes the chain of `e`. `{:ok, count}`, or `{:broken, seq, why}` for the first row that does not fit (`why`:
  `missing`, `changed`, `client` (its sealed facts are not the ones recorded), `end` (rows after `seq` were removed)).
  """
  @spec verify(Envelope.t()) ::
          {:ok, non_neg_integer()} | {:broken, pos_integer(), String.t()} | {:error, Error.t()}
  def verify(%Envelope{id: id}) do
    e = Repo.get!(Envelope, id)

    from(x in Event, where: x.envelope_id == ^id, order_by: x.seq)
    |> Repo.all()
    |> Enum.reduce_while({:ok, 0, nil}, fn x, {:ok, n, prev} ->
      case check(x, n + 1, prev) do
        :ok -> {:cont, {:ok, n + 1, x.hash}}
        bad -> {:halt, bad}
      end
    end)
    |> case do
      {:ok, n, hash} when n == e.trail_seq and hash == e.trail_hash -> {:ok, n}
      {:ok, n, _} -> {:broken, n + 1, "end"}
      other -> other
    end
  end

  defp check(x, seq, prev) do
    cond do
      x.seq != seq -> {:broken, seq, "missing"}
      x.prev_hash != prev or x.hash != hash(x) -> {:broken, seq, "changed"}
      x.client_sha256 == nil -> :ok
      true -> check_client(x)
    end
  end

  defp check_client(x) do
    with {:ok, facts} <- Sealed.open(x) do
      if digest(facts) == x.client_sha256, do: :ok, else: {:broken, x.seq, "client"}
    end
  end

  defp hash(x) do
    row = %{
      "envelope_id" => x.envelope_id,
      "seq" => x.seq,
      "kind" => x.kind,
      "actor" => x.actor,
      "signer_id" => x.signer_id,
      "at" => DateTime.to_unix(x.inserted_at, :microsecond),
      "doc_sha256" => x.doc_sha256,
      "browser" => x.browser,
      "country" => x.country,
      "client_sha256" => x.client_sha256,
      "details" => x.details
    }

    Render.sha256((x.prev_hash || "") <> canonical(row))
  end

  defp digest(facts), do: facts |> canonical() |> Render.sha256()

  # JSON with sorted keys: a map reads back in any order
  defp canonical(%{} = m) do
    pairs =
      m
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort()
      |> Enum.map_join(",", fn {k, v} -> Jason.encode!(k) <> ":" <> canonical(v) end)

    "{" <> pairs <> "}"
  end

  defp canonical(l) when is_list(l), do: "[" <> Enum.map_join(l, ",", &canonical/1) <> "]"
  defp canonical(v), do: Jason.encode!(v)
end
