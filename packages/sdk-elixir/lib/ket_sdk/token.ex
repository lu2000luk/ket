defmodule KetSdk.Token do
  @moduledoc """
  Ket user tokens (01 §4.7): a compact JWS, HS256 over the secret's bytes, `kid` in the header and the claims. The
  token `Ket.Keys.UserToken.verify/4` accepts; byte-identical to `@ket/js`'s `users.mintToken`.
  """

  @max_ttl 7 * 86_400

  @type secret :: %{env: String.t(), kid: String.t(), secret: String.t()}

  @doc """
  Mints a token for `app_user_id` with the env identity `secret` (`%{env: "env_…", kid: …, secret: …}`, as revealed
  in the dashboard). Opts: `:ttl_s` (1 s to 7 days, default 24 h), `:now` (issue time, unix seconds).
  """
  @spec mint(secret(), String.t(), keyword()) :: String.t()
  def mint(%{env: env, kid: kid, secret: secret}, app_user_id, opts \\ []) do
    ttl = Keyword.get(opts, :ttl_s, 86_400)

    if not (is_integer(ttl) and ttl > 0 and ttl <= @max_ttl),
      do: raise(ArgumentError, "ttl_s must be an integer from 1 to 604800 (7 days)")

    if not (is_binary(app_user_id) and app_user_id != "" and byte_size(app_user_id) <= 200),
      do: raise(ArgumentError, "app_user_id must be a string of 1 to 200 bytes")

    iat = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)
    header = part(alg: "HS256", typ: "JWT", kid: kid)
    claims = part(sub: app_user_id, env: env, iat: iat, exp: iat + ttl, kid: kid)
    input = header <> "." <> claims
    input <> "." <> b64u(:crypto.mac(:hmac, :sha256, secret, input))
  end

  defp part(kv), do: kv |> KetSdk.JSON.encode!() |> b64u()
  defp b64u(b), do: Base.url_encode64(b, padding: false)
end
