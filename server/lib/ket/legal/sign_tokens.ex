defmodule Ket.Legal.SignTokens do
  @moduledoc """
  The secrets of a signer (22 §14.1, §14.2). A link token is `base64url(signer uuid ‖ 20 bytes of an HMAC of it)`, so a
  reminder repeats the link without the token being stored; the row keeps its SHA-256. Codes are 6 random digits; they
  and access codes are stored as HMACs under the install's secret (a plain hash of 6 digits could be searched). What a
  visitor has passed is a signed cookie value bound to the signer and a time.
  """

  @doc "The link token of signer `id`: `{token, hash}`, the same every time."
  @spec link(String.t()) :: {String.t(), binary()}
  def link(id) do
    {:ok, uuid} = Ket.ID.decode(id, "lgs")
    secret = binary_part(mac("legal-sign:" <> id), 0, 20)
    {Base.url_encode64(uuid <> secret, padding: false), :crypto.hash(:sha256, secret)}
  end

  @doc "The signer id and secret hash of a link token."
  @spec open(term()) :: {:ok, String.t(), binary()} | :error
  def open(token) when is_binary(token) and byte_size(token) == 48 do
    case Base.url_decode64(token, padding: false) do
      {:ok, <<uuid::binary-16, secret::binary-20>>} ->
        {:ok, Ket.ID.encode("lgs", uuid), :crypto.hash(:sha256, secret)}

      _ ->
        :error
    end
  end

  def open(_token), do: :error

  @doc "Six random digits."
  @spec code() :: String.t()
  def code do
    # 2^32 is no multiple of 10^6: the bias is under 1 in 4000 per code, against a handful of tries
    <<n::32>> = :crypto.strong_rand_bytes(4)
    n |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
  end

  @doc "The stored form of an emailed `code` or an `access` code of signer `id`."
  @spec hash(:code | :access, String.t(), String.t()) :: binary()
  def hash(kind, id, code), do: mac("legal-#{kind}:#{id}:" <> String.trim(code))

  @doc "Constant-time equality of two stored hashes (false when either is missing)."
  @spec same?(binary() | nil, binary() | nil) :: boolean()
  def same?(a, b) when is_binary(a) and is_binary(b), do: Plug.Crypto.secure_compare(a, b)
  def same?(_a, _b), do: false

  @doc "The cookie value that says signer `id` passed the checks `passed` (`access`, `code`), for `hours`."
  @spec session(String.t(), [String.t()], pos_integer()) :: String.t()
  def session(id, passed, hours) do
    value = "#{System.os_time(:second) + hours * 3600}.#{passed |> Enum.sort() |> Enum.join("-")}"
    value <> "." <> session_mac(id, value)
  end

  @doc "The checks a cookie value proves for signer `id`."
  @spec passed(String.t(), term()) :: [String.t()]
  def passed(id, cookie) when is_binary(cookie) do
    with [until, passed, mac] <- String.split(cookie, "."),
         true <- Plug.Crypto.secure_compare(mac, session_mac(id, until <> "." <> passed)),
         true <- String.to_integer(until) > System.os_time(:second) do
      String.split(passed, "-", trim: true)
    else
      _ -> []
    end
  end

  def passed(_id, _cookie), do: []

  defp session_mac(id, value),
    do: Base.url_encode64(mac("legal-session:#{id}:" <> value), padding: false)

  defp mac(text), do: :crypto.mac(:hmac, :sha256, key_base(), text)

  defp key_base,
    do:
      Application.get_env(:ket, :boot, [])[:secret_key_base] ||
        "ket-dev-legal-signing-key-base-not-for-production"
end
