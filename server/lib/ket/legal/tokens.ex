defmodule Ket.Legal.Tokens do
  @moduledoc """
  The links of notice mails (22 §13.2): `base64url(kind ‖ ids ‖ HMAC-SHA256/160)`, so nothing is stored for them and a
  guess is refused before a database read. Kinds: `confirm` and `unsubscribe` (a subscriber), `objection` (a document
  version and who was told: a subscriber, or a party and the hash of one contact's address). The key derives from `secret_key_base` on every node; a new one
  ends the links mailed before.
  """

  @kinds %{"confirm" => 1, "unsubscribe" => 2, "objection" => 3}
  @prefixes %{"lgp" => 1, "sps" => 2, "ldv" => 3}
  @names Map.new(@prefixes, fn {k, v} -> {v, k} end)
  # the first 16 bytes of an `email_hash/2`
  @email 4
  @mac 20

  @type part :: String.t() | {:email, binary()}

  @doc "The token of `kind` for the rows `ids`; `{:email, email_hash}` names one address."
  @spec sign(String.t(), [part()]) :: String.t()
  def sign(kind, ids) do
    body =
      for id <- ids, into: <<Map.fetch!(@kinds, kind)>>, do: pack(id)

    Base.url_encode64(body <> mac(body), padding: false)
  end

  defp pack({:email, <<hash::binary-16, _::binary>>}), do: <<@email, hash::binary>>

  defp pack(id) do
    prefix = id |> String.split("_") |> hd()
    {:ok, uuid} = Ket.ID.decode(id, prefix)
    <<Map.fetch!(@prefixes, prefix), uuid::binary>>
  end

  defp unpack(@email, hash), do: {:email, hash}
  defp unpack(p, uuid), do: Ket.ID.encode(@names[p], uuid)

  @doc "The ids of a token of `kind`, or `:error`; an address comes back as the first 16 bytes of its hash."
  @spec open(String.t(), term()) :: {:ok, [part()]} | :error
  def open(kind, token) when is_binary(token) and byte_size(token) < 200 do
    kind = Map.fetch!(@kinds, kind)

    with {:ok, bin} when byte_size(bin) > @mac <- Base.url_decode64(token, padding: false),
         size = byte_size(bin) - @mac,
         <<body::binary-size(^size), mac::binary>> = bin,
         true <- Plug.Crypto.secure_compare(mac, mac(body)),
         <<^kind, ids::binary>> <- body do
      {:ok, for(<<p, uuid::binary-16 <- ids>>, do: unpack(p, uuid))}
    else
      _ -> :error
    end
  end

  def open(_kind, _token), do: :error

  @doc "What finds `email` in the project again without storing it readable."
  @spec email_hash(String.t(), String.t()) :: binary()
  def email_hash(project_id, email),
    do: :crypto.mac(:hmac, :sha256, key(), "email:" <> project_id <> ":" <> normalize(email))

  @doc "An address as it is compared."
  @spec normalize(String.t()) :: String.t()
  def normalize(email), do: email |> String.trim() |> String.downcase()

  @doc "The stored form of a token."
  @spec hash(String.t()) :: binary()
  def hash(token), do: :crypto.hash(:sha256, token)

  defp mac(body), do: :crypto.mac(:hmac, :sha256, key(), body) |> binary_part(0, @mac)

  defp key do
    # a production boot refuses to start without one (`Ket.Config`)
    secret = Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-legal-links"
    :crypto.mac(:hmac, :sha256, secret, "ket:legal:links:v1")
  end
end
