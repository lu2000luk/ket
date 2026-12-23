defmodule Ket.DataRequests.Captcha do
  @moduledoc """
  The Cap check of a data request form (14 §19, 12 §8): `protection.captcha` names a `cap` integration of the project
  and when it applies: `always`, `suspicious` (an automated or datacenter client, or an address past half of its hourly
  submissions), `off`. The token is checked against the install's Cap server,
  `POST <url>/<site_key>/siteverify {secret, response}`, before anything is stored; a server that does not answer
  refuses the submission (the requester can retry).

  Legal request pages (`Ket.Legal.RequestForm`) use it with a map of `protection`, `org_id`, `project_id`, `env_id`.

  The `cap` kind is #242's: its install must have `config.url`, `config.site_key` and the credential `secret`.
  """
  alias Ket.DataRequests.Form
  alias Ket.{Egress, Error, Integrations}
  alias Ket.Ingest.Bots

  @doc "Checks `token` for a client `%{ip, user_agent, recent}`: `passed`, `skipped` or an error."
  @spec check(Form.t() | map(), String.t() | nil, map()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def check(f, token, client) do
    c = f.protection["captcha"]

    cond do
      not needed?(c["mode"], f, client) -> {:ok, "skipped"}
      token in [nil, ""] -> {:error, refused("captcha_required", "confirm the captcha first")}
      true -> verify(f, c["integration"], token)
    end
  end

  defp needed?("always", _f, _client), do: true

  defp needed?("suspicious", f, client),
    do:
      client.recent * 2 >= f.protection["rate"]["ip_per_hour"] or
        Bots.classify(client.user_agent, client.ip) != nil

  defp needed?(_off, _f, _client), do: false

  defp verify(f, name, token) do
    with {:ok, i} <- install(f, name),
         {:ok, ok?} <- siteverify(i, token) do
      if ok?,
        do: {:ok, "passed"},
        else: {:error, refused("captcha_failed", "the captcha token is wrong or was used")}
    else
      _ -> {:error, Error.new(:unavailable, "the captcha could not be checked; try again")}
    end
  end

  defp refused(reason, message), do: Error.new(:forbidden, message, %{reason: reason})

  @doc "The usable `cap` install `name` of the form's environment."
  @spec install(Form.t() | map(), String.t()) :: {:ok, map()} | :error
  def install(f, name) do
    target = %{org_id: f.org_id, project_id: f.project_id, env_id: f.env_id}

    case Integrations.resolve(target, name) do
      {:ok, %{kind: "cap", config: %{"url" => _, "site_key" => _}} = i} -> {:ok, i}
      _ -> :error
    end
  end

  @doc "What the page and the widget need to show the Cap widget, nil when the form has none."
  @spec public(Form.t() | map()) :: map() | nil
  def public(f) do
    c = f.protection["captcha"]

    with true <- c["mode"] != "off" and is_binary(c["integration"]),
         {:ok, i} <- install(f, c["integration"]) do
      %{
        mode: c["mode"],
        endpoint: endpoint(i) <> "/",
        script: String.trim_trailing(i.config["url"], "/") <> "/assets/widget.js"
      }
    else
      _ -> nil
    end
  end

  defp endpoint(i), do: String.trim_trailing(i.config["url"], "/") <> "/" <> i.config["site_key"]

  # the Cap server is the install owner's own and may be on a private network; loopback only via
  # `config :ket, Ket.DataRequests, allow_hosts:` (tests)
  defp siteverify(i, token) do
    body = Jason.encode!(%{secret: i.credentials["secret"], response: token})
    headers = [{"content-type", "application/json"}]
    allow = Application.get_env(:ket, Ket.DataRequests, [])[:allow_hosts] || []
    opts = [timeout: 5_000, allow_private: true, allow_hosts: allow]

    with {:ok, %{body: body}} <-
           Egress.request("POST", endpoint(i) <> "/siteverify", headers, body, opts),
         {:ok, %{"success" => ok?}} when is_boolean(ok?) <- Jason.decode(body) do
      {:ok, ok?}
    else
      _ -> :error
    end
  end
end
