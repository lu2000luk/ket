defmodule Ket.Revenue.HTTP do
  @moduledoc """
  Outbound requests of `Ket.Revenue` (Stripe API, Google JWKS and OAuth, Play Developer API): `Ket.Egress` with
  the SSRF guard, or `config :ket, Ket.Revenue, http: Module` (a module with the same `request/5`; tests answer
  with fixtures). Provider bases are overridable for tests with `config :ket, Ket.Revenue, urls: %{...}`
  (`stripe`, `google_jwks`, `google_token`, `play`).
  """

  @urls %{
    "stripe" => "https://api.stripe.com",
    "google_jwks" => "https://www.googleapis.com/oauth2/v3/certs",
    "google_token" => "https://oauth2.googleapis.com/token",
    "play" => "https://androidpublisher.googleapis.com"
  }

  @doc "Sends one request; `opts` as `Ket.Egress.request/5` (`max_body` defaults to 4 MiB here)."
  @spec request(String.t(), String.t(), [{String.t(), String.t()}], iodata(), keyword()) ::
          {:ok, %{status: pos_integer(), body: binary()}} | {:error, term()}
  def request(method, url, headers, body, opts \\ []) do
    opts = Keyword.put_new(opts, :max_body, 4_194_304)
    impl().request(method, url, headers, body, opts)
  end

  @doc "A JSON GET or form POST: `{:ok, decoded}` on a 2xx, `{:error, {:status, n}}` or the transport error."
  @spec json(String.t(), String.t(), [{String.t(), String.t()}], iodata()) ::
          {:ok, map()} | {:error, term()}
  def json(method, url, headers, body \\ "") do
    case request(method, url, headers, body, timeout: 15_000) do
      {:ok, %{status: s, body: b}} when s in 200..299 ->
        case Jason.decode(b) do
          {:ok, %{} = m} -> {:ok, m}
          _ -> {:error, :bad_response}
        end

      {:ok, %{status: s}} ->
        {:error, {:status, s}}

      error ->
        error
    end
  end

  @doc "The base URL of `name`."
  @spec url(String.t()) :: String.t()
  def url(name) do
    overrides = Keyword.get(Application.get_env(:ket, Ket.Revenue, []), :urls, %{})
    Map.get(overrides, name) || Map.fetch!(@urls, name)
  end

  defp impl, do: Keyword.get(Application.get_env(:ket, Ket.Revenue, []), :http, Ket.Egress)
end
