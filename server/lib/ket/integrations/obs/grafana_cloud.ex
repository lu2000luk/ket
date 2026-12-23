defmodule Ket.Integrations.Obs.GrafanaCloud do
  @moduledoc """
  Kind `grafana_cloud` (21 §3.3–§3.4, #399): one install for a stack's Tempo, Loki and Mimir. The stack's slug and an
  access policy token give the addresses and instance ids (`GET https://grafana.com/api/instances/<slug>`); reads are
  those of the kinds `tempo`, `loki` and `prometheus` (`Ket.Integrations.Obs.{Tempo, Loki, Prometheus}`) with Basic
  auth `<instance id>:<token>`. Export is OTLP protobuf to the stack's gateway (from
  `/api/instances/<slug>/connections`) with a write token of its own.

  A node looks a stack up once in ten minutes (`Ket.Integrations.Obs.cache/0`), since a stack does not move. While
  grafana.com is unavailable the last answer counts on for up to a day; an export without one is retried.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.{Kinds, Obs}
  alias Ket.Integrations.Obs.{Common, Loki, Prometheus, Saas, Tempo}
  alias Ket.Obs.Query

  @all ~w(traces logs metrics)
  @ttl 600_000
  # how long the last answer is kept for when grafana.com is unavailable, and the pause before it is asked again
  @keep 86_400_000
  @pause 30_000
  # signal => {vendor, the fields of the instance reply, the path its API is under}
  @backends %{
    "traces" => {Tempo, "htInstanceUrl", "htInstanceId", "/tempo"},
    "logs" => {Loki, "hlInstanceUrl", "hlInstanceId", ""},
    "metrics" => {Prometheus, "hmInstancePromUrl", "hmInstancePromId", "/api/prom"}
  }

  @matrix %{
    "push" => Obs.row(@all),
    # each signal's own page size is the vendor module's
    "pull" => Obs.row(@all, %{"page_size" => 5000, "max_range_s" => 86_400}),
    "federated" => Obs.row(@all, %{"page_size" => 5000}),
    "backfill" => Obs.row(@all, %{"page_size" => 5000, "max_range_s" => 86_400}),
    "export" => Obs.row(@all, %{"format" => "otlp"}),
    "verify" => []
  }

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Grafana Cloud",
      category: :observability,
      description:
        "A stack's traces, logs and metrics pulled, backfilled and searched live; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/saas-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    Saas.config_schema(
      __MODULE__,
      ["stack"],
      Prometheus.config_properties()
      |> Map.merge(Loki.config_properties())
      |> Map.delete("export_api")
      |> Map.merge(%{
        "stack" =>
          Common.text_setting("Stack", "The <stack> of <stack>.grafana.net",
            pattern: "^[a-z0-9-]+$",
            maxLength: 128
          ),
        "read_token" =>
          Saas.secret_setting(
            "Read token",
            "Access policy token; scopes stacks:read, traces:read, logs:read and metrics:read"
          ),
        "write_token" =>
          Saas.secret_setting(
            "Write token",
            "For sending Ket's data; scopes stacks:read, traces:write, logs:write and metrics:write"
          )
      })
    )
  end

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(@matrix)

  @impl Ket.Integrations.Kind
  def test(inst, _opts) do
    with {:ok, token} <- token(inst, "read_token") do
      case lookup(inst, token, "") do
        {:ok, stack} ->
          {:ok, %{"cluster" => stack["clusterSlug"], "without" => without(stack)}}

        {:unavailable, _ms, answer} ->
          Saas.reachable(answer, %{})

        failure ->
          Saas.reachable(failure, %{})
      end
    end
  end

  # the signals the stack has no store for
  defp without(stack),
    do: for({signal, {_, url, _, _}} <- @backends, stack[url] in [nil, ""], do: signal)

  @impl Ket.Integrations.Kind
  def health(inst, opts), do: with({:ok, _} <- test(inst, opts), do: :ok)

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix, do: @matrix

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    Common.otlp_guide(
      "grafana_cloud",
      (inst && inst.config["export_endpoint"]) ||
        "https://otlp-gateway-<zone>.grafana.net/otlp",
      [{"Authorization", "Basic <base64 of the stack's instance id:access policy token>"}],
      [
        "The gateway's address and the instance id are on the stack's OpenTelemetry tile (grafana.com, your stack, Configure).",
        "The token needs traces:write, logs:write and metrics:write."
      ]
    )
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: page(inst, req)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: page(inst, req)

  # Tempo reads each trace of a page by itself, so its pages are smaller than the matrix says
  defp page(inst, %{signal: signal, limit: limit} = req) do
    with {:ok, vendor, backend} <- backend(inst, signal) do
      limit = min(limit, vendor.matrix()["pull"]["limits"]["page_size"])
      vendor.page(backend, %{req | limit: limit})
    end
  end

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    with {:ok, token} <- token(inst, "write_token"),
         {:ok, %{"id" => id}} <- stack(inst, token, ""),
         {:ok, url} <- gateway(inst, token) do
      auth = {"authorization", "Basic " <> Base.encode64("#{id}:#{token}")}
      Saas.otlp_wire(inst, signal, req, url, [auth])
    else
      {:ok, _} -> {:error, "the reply is not a Grafana Cloud stack: check the stack's name"}
      {:unavailable, ms, _answer} -> {:retry, ms}
      failure -> Common.query_failed(failure)
    end
  end

  defp gateway(%{config: %{"export_endpoint" => url}}, _token) when is_binary(url), do: {:ok, url}

  defp gateway(inst, token) do
    case stack(inst, token, "/connections") do
      {:ok, %{"otlpHttpUrl" => url}} when is_binary(url) ->
        {:ok, String.trim_trailing(url, "/") <> "/otlp"}

      {:ok, _} ->
        {:error,
         "Grafana Cloud names no OTLP gateway for this stack: set export_endpoint to the address on its OpenTelemetry tile"}

      failure ->
        failure
    end
  end

  # --- the stack ----------------------------------------------------------------------------------------------------

  defp backend(inst, signal) do
    {vendor, url, id, path} = @backends[signal]

    with {:ok, token} <- token(inst, "read_token"),
         {:ok, stack} <- stack(inst, token, "") do
      if is_binary(stack[url]) and stack[url] != "" do
        config = Map.put(inst.config, "base_url", String.trim_trailing(stack[url], "/") <> path)
        creds = %{"username" => to_string(stack[id]), "password" => token}
        {:ok, vendor, %{inst | config: config, credentials: creds}}
      else
        {:error, "the stack has no #{signal} store: take #{signal} out of the pulled signals"}
      end
    else
      {:unavailable, _ms, answer} -> Common.failed(answer)
      failure -> Common.failed(failure)
    end
  end

  defp token(inst, key),
    do: Saas.secret(inst, key, "grafana.com, your organization, Access Policies")

  # the token only as part of a hash: keys show up in crash reports
  defp stack(inst, token, path) do
    id = {inst[:id], inst.config["base_url"], inst.config["stack"], token, path}
    key = {__MODULE__, :crypto.hash(:sha256, :erlang.term_to_binary(id))}
    now = System.monotonic_time(:millisecond)
    ttl = Keyword.get(Application.get_env(:ket, __MODULE__, []), :ttl, @ttl)

    case Cachex.get(Obs.cache(), key) do
      {:ok, {at, stack}} when now - at < ttl -> {:ok, stack}
      {:ok, {_at, stack}} -> refresh(inst, token, path, {key, now, ttl}, stack)
      _ -> refresh(inst, token, path, {key, now, ttl}, nil)
    end
  end

  defp refresh(inst, token, path, {key, now, ttl}, last) do
    case lookup(inst, token, path) do
      {:ok, stack} ->
        Cachex.put(Obs.cache(), key, {now, stack}, expire: @keep)
        {:ok, stack}

      {:unavailable, ms, _answer} when last != nil ->
        Cachex.put(Obs.cache(), key, {now - ttl + (ms || @pause), last}, expire: @keep)
        {:ok, last}

      failure ->
        failure
    end
  end

  # `{:unavailable, ms | nil, answer}` for what may pass: a rate limit, a 5xx, no connection
  defp lookup(inst, token, path) do
    slug = to_string(inst.config["stack"])

    if slug =~ ~r/\A[a-z0-9-]+\z/ do
      inst
      |> Saas.at("https://grafana.com/api")
      |> Saas.as(%{"bearer_token" => token})
      |> Common.send_request("GET", "instances/#{slug}#{path}", unreachable: true)
      |> reply()
      |> found(slug)
    else
      {:error, "stack is not set: the <stack> of <stack>.grafana.net"}
    end
  end

  defp reply({:ok, %{status: s, headers: h} = reply}) when s == 429 or s >= 500,
    do: {:unavailable, Kinds.Otlp.retry_after(Map.to_list(h)), Common.decode(reply)}

  defp reply({:ok, reply}), do: Common.decode(reply)
  defp reply({:unreachable, m}), do: {:unavailable, nil, {:error, "grafana.com: " <> m}}
  defp reply(failure), do: failure

  defp found({:error, :not_found}, slug),
    do:
      {:error,
       "Grafana Cloud has no stack #{slug} for this token: check the name and the token's realm"}

  defp found({:ok, %{} = stack}, _slug), do: {:ok, stack}
  defp found({:ok, _}, _slug), do: {:error, "the reply is not a Grafana Cloud stack"}
  defp found(failure, _slug), do: failure

  # --- normalized queries -------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Kind
  def query(inst, q, opts) when is_struct(q) do
    case backend(inst, Query.signal(q)) do
      {:ok, vendor, backend} -> vendor.query(backend, q, opts)
      failure -> Common.query_failed(failure)
    end
  end

  def query(_inst, _q, _opts),
    do: {:error, "grafana_cloud answers normalized queries (Ket.Obs.Query)"}
end
