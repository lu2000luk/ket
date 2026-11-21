defmodule Ket.Fixtures.UserToken do
  @moduledoc "Mints Ket user tokens (01 §4.7) the way a customer backend would, plus broken variants for tests."
  use Boundary, deps: [], exports: []

  @doc """
  An HS256 token for `sub` in `env` (a `Ket.Tenancy.Environment`). Options: `:secret` (an identity secret map,
  default the newest), `:now`, `:ttl` (s, default 3600), `:claims` and `:header` (merged over the defaults),
  `:kid_in` (`:header` default, `:claims` or `:none`).
  """
  def mint(env, sub, opts \\ []) do
    %{"kid" => kid, "secret" => secret} = Keyword.get(opts, :secret, hd(env.identity_secrets))
    now = Keyword.get(opts, :now, System.os_time(:second))

    {hk, ck} =
      case Keyword.get(opts, :kid_in, :header) do
        :header -> {%{"kid" => kid}, %{}}
        :claims -> {%{}, %{"kid" => kid}}
        :none -> {%{}, %{}}
      end

    header = Map.merge(%{"alg" => "HS256", "typ" => "JWT"}, hk) |> Map.merge(opts[:header] || %{})

    claims =
      %{"sub" => sub, "env" => env.id, "iat" => now, "exp" => now + Keyword.get(opts, :ttl, 3600)}
      |> Map.merge(ck)
      |> Map.merge(opts[:claims] || %{})

    input = b64(Jason.encode!(header)) <> "." <> b64(Jason.encode!(claims))
    input <> "." <> b64(:crypto.mac(:hmac, :sha256, secret, input))
  end

  defp b64(bin), do: Base.url_encode64(bin, padding: false)
end
