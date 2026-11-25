defmodule Ket.OAuth.CIMD do
  @moduledoc """
  Client ID Metadata Documents (07 §4.10, SEP-991): a `client_id` that is an HTTPS URL with a path names a JSON
  document the AS fetches through `Ket.Egress` (SSRF guard, 5 s, at most 64 KiB, no redirects). It must carry the
  same `client_id`, a `client_name` and `redirect_uris` that are HTTPS or loopback HTTP (or a native app's own
  scheme). `config :ket, Ket.OAuth, cimd: [allow_http: true, allow_hosts: [...]]` lets tests serve fixtures from a
  local listener.
  """
  @max_body 65_536

  @doc "Whether `client_id` is a CIMD URL (HTTPS with a non-root path; HTTP too where `allow_http` is set)."
  @spec url?(String.t()) :: boolean()
  def url?(client_id) when is_binary(client_id) do
    case URI.new(client_id) do
      {:ok, %URI{scheme: s, host: h, path: p}} when is_binary(h) and h != "" ->
        (s == "https" or (s == "http" and opts()[:allow_http] == true)) and
          p not in [nil, "", "/"]

      _ ->
        false
    end
  end

  def url?(_client_id), do: false

  @doc "Fetches and validates the document at `url`: `{:ok, metadata}` or `{:error, reason}` (a sentence)."
  @spec fetch(String.t()) :: {:ok, map()} | {:error, String.t()}
  def fetch(url) do
    egress = [
      timeout: 5_000,
      max_body: @max_body,
      overflow: :error,
      allow_hosts: List.wrap(opts()[:allow_hosts])
    ]

    case Ket.Egress.request("GET", url, [{"accept", "application/json"}], "", egress) do
      {:ok, %{status: 200, body: body}} -> decode(url, body)
      {:ok, %{status: status}} -> {:error, "the client metadata document answered HTTP #{status}"}
      {:error, :too_large} -> {:error, "the client metadata document is over 64 KiB"}
      {:error, {:blocked, why}} -> {:error, "the client metadata URL is not reachable (#{why})"}
      {:error, _} -> {:error, "the client metadata document could not be fetched"}
    end
  end

  defp decode(url, body) do
    with {:ok, %{} = doc} <- Jason.decode(body),
         :ok <- check(doc["client_id"] == url, "its client_id is not the URL it was fetched from"),
         :ok <- check(is_binary(doc["client_name"]), "it has no client_name"),
         :ok <- redirects(doc["redirect_uris"]) do
      {:ok, doc}
    else
      {:error, msg} when is_binary(msg) -> {:error, "invalid client metadata document: " <> msg}
      _ -> {:error, "the client metadata document is not a JSON object"}
    end
  end

  defp check(true, _msg), do: :ok
  defp check(_false, msg), do: {:error, msg}

  defp redirects([_ | _] = uris) do
    if length(uris) <= 20 and Enum.all?(uris, &redirect_ok?/1),
      do: :ok,
      else: {:error, "redirect_uris must be HTTPS, loopback HTTP or an app scheme"}
  end

  defp redirects(_), do: {:error, "it has no redirect_uris"}

  @doc "A redirect URI a client may register: HTTPS, HTTP on a loopback host, or a private-use scheme (RFC 8252)."
  @spec redirect_ok?(term()) :: boolean()
  def redirect_ok?(uri) when is_binary(uri) and byte_size(uri) <= 2000 do
    case URI.new(uri) do
      {:ok, %URI{scheme: "https", host: h, fragment: nil}} when is_binary(h) and h != "" -> true
      {:ok, %URI{scheme: "http", host: h, fragment: nil}} -> loopback?(h)
      {:ok, %URI{scheme: s, fragment: nil}} when is_binary(s) -> String.contains?(s, ".")
      _ -> false
    end
  end

  def redirect_ok?(_uri), do: false

  @doc "Whether `host` is a loopback name or address."
  @spec loopback?(String.t() | nil) :: boolean()
  def loopback?(host), do: host in ["localhost", "127.0.0.1", "::1", "[::1]"]

  defp opts, do: Keyword.get(Application.get_env(:ket, Ket.OAuth, []), :cimd, [])
end
