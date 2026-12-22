defmodule Ket.DataRequests.Tokens do
  @moduledoc """
  The secrets of a submission (14 §17, §18): a link token is `base64url(submission uuid ‖ 20 secret bytes)`, so it is
  looked up by id and compared in constant time; the row keeps SHA-256 hashes only. Verify and download tokens are
  random and replaced each time they are mailed. The status token is an HMAC of the id, so a later email can repeat
  the link without the token being stored. Codes are 6 random digits, stored as an HMAC under the environment's
  pepper (a plain hash of 6 digits could be searched).

  A form token proves a page or widget loaded this version of the form at a time: `<unix seconds>.<HMAC>`.
  """
  alias Ket.Compliance.Subject
  alias Ket.DataRequests.{Form, Submission}

  @doc "A new random link token of submission `id`: `{token, hash}`."
  @spec mint(String.t()) :: {String.t(), binary()}
  def mint(id), do: encode(id, :crypto.strong_rand_bytes(20))

  @doc "The status token of a submission: `{token, hash}`, the same every time."
  @spec status(String.t(), String.t()) :: {String.t(), binary()}
  def status(env_id, id) do
    <<secret::binary-20, _::binary>> = Subject.hash(env_id, "dss-status:", id)
    encode(id, secret)
  end

  defp encode(id, secret) do
    {:ok, uuid} = Ket.ID.decode(id, "dss")
    {Base.url_encode64(uuid <> secret, padding: false), :crypto.hash(:sha256, secret)}
  end

  @doc "The submission id and secret hash of a link token."
  @spec open(term()) :: {:ok, String.t(), binary()} | :error
  def open(token) when is_binary(token) and byte_size(token) == 48 do
    case Base.url_decode64(token, padding: false) do
      {:ok, <<uuid::binary-16, secret::binary-20>>} ->
        {:ok, Ket.ID.encode("dss", uuid), :crypto.hash(:sha256, secret)}

      _ ->
        :error
    end
  end

  def open(_token), do: :error

  @doc "A new code of a submission: `{code, hash}`."
  @spec code(Submission.t()) :: {String.t(), binary()}
  def code(%Submission{} = s) do
    # 2^32 is no multiple of 10^6: the bias is under 1 in 4000 per code, against 5 attempts
    <<n::32>> = :crypto.strong_rand_bytes(4)
    code = n |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
    {code, code_hash(s, code)}
  end

  @doc "The stored form of `code` for submission `s`."
  @spec code_hash(Submission.t(), String.t()) :: binary()
  def code_hash(%Submission{env_id: env, id: id}, code),
    do: Subject.hash(env, "dss-code:" <> id <> ":", code)

  @doc "Constant-time equality of two stored hashes (false when either is missing)."
  @spec same?(binary() | nil, binary() | nil) :: boolean()
  def same?(a, b) when is_binary(a) and is_binary(b), do: Plug.Crypto.secure_compare(a, b)
  def same?(_a, _b), do: false

  @doc "The form token of `f`'s published version, issued now."
  @spec form(Form.t()) :: String.t()
  def form(%Form{} = f) do
    at = Integer.to_string(System.os_time(:second))
    at <> "." <> form_mac(f, at)
  end

  @doc "`{:ok, seconds since the form was loaded}` or `:error` for a missing, altered or too old token (`form_ttl_s`)."
  @spec form_age(Form.t(), term()) :: {:ok, non_neg_integer()} | :error
  def form_age(%Form{} = f, token) when is_binary(token) do
    ttl = f.protection["form_ttl_s"]

    with [at, mac] <- String.split(token, ".", parts: 2),
         true <- Plug.Crypto.secure_compare(mac, form_mac(f, at)),
         {at, ""} <- Integer.parse(at),
         age when age in 0..ttl//1 <- System.os_time(:second) - at do
      {:ok, age}
    else
      _ -> :error
    end
  end

  def form_age(_f, _token), do: :error

  defp form_mac(f, at),
    do:
      f.env_id
      |> Subject.hash("dsf-token:", "#{f.id}:#{f.version}:#{at}")
      |> Base.url_encode64(padding: false)
end
