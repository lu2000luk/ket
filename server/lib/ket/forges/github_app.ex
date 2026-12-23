defmodule Ket.Forges.GitHubApp do
  @moduledoc """
  Creating a GitHub App in one click (14 §4.1, the manifest flow): `manifest/4` returns the form to post to GitHub
  (`/settings/apps/new`, an org's `/organizations/<org>/settings/apps/new`, or the GHES host) with the manifest
  (name `Ket (<host>)`, the install's inbound endpoint as webhook URL, the permissions and events Ket uses) and a
  signed state; GitHub redirects back with `?code=` and `complete/3` exchanges it (valid 1 h) at
  `POST /app-manifests/{code}/conversions` for the app id, client id and secret, webhook secret and private key.
  They go to the vault, the webhook secret becomes the inbound endpoint's secret, and the install switches to
  `auth: app`. Then install the App on repositories (`install_url`); the installation id arrives with the
  `installation` webhook.
  """
  alias Ket.{Error, Integrations, Webhooks}
  alias Ket.Forges.HTTP

  @salt "ket github app manifest"
  @state_ttl_s 3600
  @permissions %{
    "contents" => "write",
    "metadata" => "read",
    "pull_requests" => "write",
    "checks" => "write",
    "statuses" => "write",
    "actions" => "read",
    "deployments" => "read"
  }
  @events ~w(push create release pull_request pull_request_review check_run workflow_run deployment_status)

  @doc """
  The manifest form for github install `ref` seen from `target`: `%{url, manifest, state, integration_id}`. `opts`:
  `redirect_url` (required: where GitHub sends the owner back), `owner` (a GitHub org login), `public` (false).
  """
  @spec manifest(map(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def manifest(target, ref, opts) do
    with {:ok, i} <- github(target, ref) do
      inst_base = HTTP.base(%{config: i.config}, "https://api.github.com")
      web = web_base(inst_base)
      inbound = Integrations.inbound(i)

      manifest = %{
        "name" => "Ket (#{host()})",
        "url" => public_url(),
        "hook_attributes" => %{
          "url" => inbound && Webhooks.incoming_url(inbound),
          "active" => inbound != nil
        },
        "redirect_url" => opts[:redirect_url],
        # GitHub brings the owner back after they chose the repositories too
        "setup_url" => opts[:redirect_url],
        "public" => opts[:public] == true,
        "default_permissions" => @permissions,
        "default_events" => @events
      }

      path =
        case opts[:owner] do
          o when is_binary(o) and o != "" -> "/organizations/#{URI.encode(o)}/settings/apps/new"
          _ -> "/settings/apps/new"
        end

      state = Plug.Crypto.sign(secret(), @salt, %{"int" => i.id, "org" => i.org_id})

      {:ok,
       %{
         url: web <> path <> "?state=" <> URI.encode_www_form(state),
         manifest: manifest,
         state: state,
         integration_id: i.id
       }}
    end
  end

  @doc """
  Finishes the flow: `state` from `manifest/3` and GitHub's `code`. Stores the App's credentials on the install and
  its webhook secret on the inbound endpoint. `{:ok, %{integration_id, app_id, app_slug, install_url}}`.
  """
  @spec complete(map(), String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def complete(target, state, code) do
    with {:ok, %{"int" => id}} <- verify(state),
         {:ok, i} <- github(target, id),
         {:ok, app} <- convert(i, code),
         {:ok, i, _} <-
           Integrations.update(scope(i), i.id, %{
             config: %{
               "auth" => "app",
               "app_id" => to_string(app["id"]),
               "client_id" => app["client_id"],
               "app_slug" => app["slug"]
             },
             credentials: %{"private_key" => app["pem"], "client_secret" => app["client_secret"]}
           }),
         {:ok, _} <- webhook_secret(i, app["webhook_secret"]) do
      {:ok,
       %{
         integration_id: i.id,
         app_id: to_string(app["id"]),
         app_slug: app["slug"],
         install_url:
           (app["html_url"] ||
              web_base(HTTP.base(i, "https://api.github.com")) <> "/apps/#{app["slug"]}") <>
             "/installations/new"
       }}
    end
  end

  defp github(target, ref) do
    case Integrations.get(target, ref) do
      {:ok, %{kind: "github"} = i} ->
        {:ok, i}

      {:ok, _} ->
        {:error, Error.new(:invalid_input, "the manifest flow is for github integrations")}

      error ->
        error
    end
  end

  defp verify(state) when is_binary(state) do
    case Plug.Crypto.verify(secret(), @salt, state, max_age: @state_ttl_s) do
      {:ok, %{} = claims} -> {:ok, claims}
      _ -> {:error, Error.new(:invalid_input, "the state is invalid or expired")}
    end
  end

  defp verify(_), do: {:error, Error.new(:invalid_input, "state is required")}

  defp convert(i, code) do
    base = HTTP.base(%{config: i.config}, "https://api.github.com")

    case HTTP.request("POST", base, "/app-manifests/#{URI.encode(code)}/conversions") do
      {:ok, %{body: %{"id" => _, "pem" => pem} = app}} when is_binary(pem) -> {:ok, app}
      {:ok, _} -> {:error, Error.new(:connector_error, "GitHub returned no App")}
      {:error, msg} -> {:error, Error.new(:connector_error, msg)}
    end
  end

  defp webhook_secret(_i, nil), do: {:ok, nil}

  defp webhook_secret(i, secret),
    do: Integrations.rotate_inbound_secret(scope(i), i.id, secret)

  defp scope(i), do: %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}

  @doc "The web host of a GitHub API base: `api.github.com` → `https://github.com`, GHES `/api/v3` stripped."
  @spec web_base(String.t()) :: String.t()
  def web_base("https://api.github.com" <> _), do: "https://github.com"
  def web_base(base), do: String.replace_suffix(base, "/api/v3", "")

  defp public_url, do: Application.get_env(:ket, :boot, [])[:public_url] || "http://localhost"
  defp host, do: URI.parse(public_url()).host || "ket"

  defp secret,
    do: Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-github-app-secret"

  @doc false
  def permissions, do: @permissions
  @doc false
  def events, do: @events
end
