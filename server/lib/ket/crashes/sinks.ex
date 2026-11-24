defmodule Ket.Crashes.Sinks do
  @moduledoc """
  Crash alert sinks (06 §2.10): `Ket.Crashes.Sinks.PagerDuty` (Events API v2) and `Ket.Crashes.Sinks.Teams`
  (Microsoft Teams Workflows webhook). Each has `deliver(config, alert, opts)`: one HTTPS POST through
  `Ket.Egress` (the SSRF guard), `{:ok, %{status: n}}` or `{:error, %Ket.Error{code: :upstream_error}}` with
  `details.retryable` (429, 5xx and transport errors are, other 4xx and blocked targets are not), so the alert
  job (#88's `Ket.Crashes.Jobs.Notify`) knows whether to retry. Errors never carry the request body or secrets.

  Opts: `timeout` (ms, default 10 000) and `allow_hosts` (exact hosts that skip the address guard, tests), merged
  over `config :ket, Ket.Crashes.Sinks, allow_hosts: [...]`.
  """

  alias Ket.Error

  @typedoc """
  One alert: `action` (`:trigger`, or `:resolve` when the issue was resolved), `issue_id` (`iss_`), `short_id`
  (`SHOP-12`), `title`, `culprit`, `level`, `priority` (1..5), `release`, `environment` (its name), `url` (the
  issue in the dashboard), `occurrences` / `users` (counts), `rule` (the alert rule's name), `ts` (DateTime).
  Only `action`, `issue_id` and `title` are required.
  """
  @type alert :: %{
          required(:action) => :trigger | :resolve,
          required(:issue_id) => String.t(),
          required(:title) => String.t(),
          optional(atom()) => term()
        }

  @doc false
  @spec post(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def post(url, body, opts) do
    headers = [{"content-type", "application/json"}, {"user-agent", "Ket-Alerts/1"}]

    egress = [
      timeout: Keyword.get(opts, :timeout, 10_000),
      allow_hosts:
        Keyword.get(opts, :allow_hosts, []) ++
          Keyword.get(Application.get_env(:ket, __MODULE__, []), :allow_hosts, [])
    ]

    case Ket.Egress.request("POST", url, headers, Jason.encode!(body), egress) do
      {:ok, %{status: s, body: b}} when s in 200..299 -> {:ok, %{status: s, body: b}}
      {:ok, %{status: s}} -> {:error, failure("http #{s}", s, s == 429 or s >= 500)}
      {:error, {:blocked, reason}} -> {:error, failure("egress blocked: #{reason}", nil, false)}
      {:error, :invalid_url} -> {:error, failure("invalid url", nil, false)}
      {:error, reason} -> {:error, failure(reason_text(reason), nil, true)}
    end
  end

  defp failure(text, status, retryable?),
    do:
      Error.new(:upstream_error, "alert delivery failed: #{text}", %{
        status: status,
        retryable: retryable?
      })

  defp reason_text(r) when is_atom(r), do: Atom.to_string(r)
  defp reason_text(_), do: "transport error"

  @doc false
  # "SHOP-12 TypeError: x is undefined" (≤ 1024 chars: PagerDuty's summary limit)
  @spec summary(alert()) :: String.t()
  def summary(alert) do
    prefix = if alert[:short_id], do: "#{alert.short_id} ", else: ""
    String.slice(prefix <> alert.title, 0, 1024)
  end
end
