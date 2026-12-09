defmodule Ket.Railway.Client do
  @moduledoc """
  The Railway public GraphQL API client (27 §3.2, §7.3, §22). One `POST` per call to `KET_RAILWAY_API_URL` and
  nowhere else (there is no URL argument), through `Ket.Egress`, with no redirect followed (a 3xx is an error).

  - **Auth**: a project token goes in `Project-Access-Token`, every other kind (workspace, account, OAuth) as
    `Authorization: Bearer`. The token leaves the vault only in that header: it is never logged, never in an error,
    and every error message has it masked.
  - **Budget** (`Ket.Railway.Budget`): every call takes from the token's per-second bucket (waiting up to 1 s) and,
    for `class: :background`, from its hourly share; the rate-limit headers of every answer are recorded, a 429
    pauses the token until `Retry-After`.
  - **Errors** (`%Ket.Error{}`): a GraphQL "Not Authorized" answer (or HTTP 401/403) is `forbidden` with
    `details.reason = "not_authorized"`; a 429 or a paused token `rate_limited` with `details.retry_after`; a
    background call over its share `rate_limited` with `reason: "budget"`; anything else `upstream_error`.

  Queries come from `Ket.Railway.Queries` by name; variables are sent as JSON, never pasted into the text.
  `config :ket, Ket.Railway, api_url: …, allow_hosts: […]` points it at a fake in tests.
  """
  require Logger

  alias Ket.Error
  alias Ket.Railway.{Budget, GQL, Queries}

  @default_url "https://backboard.railway.com/graphql/v2"
  @timeout 15_000
  @max_body 16 * 1024 * 1024
  @max_wait 1_000

  @type conn :: %{required(:token) => String.t(), required(:kind) => String.t()}

  @doc "The GraphQL endpoint (`KET_RAILWAY_API_URL`)."
  @spec url() :: String.t()
  def url, do: Application.get_env(:ket, Ket.Railway, [])[:api_url] || @default_url

  @doc """
  Runs operation `name` of `Ket.Railway.Queries` with `vars` for `conn` (`%{token, kind}`; kind `"project"` uses
  the project header). `opts`: `class` (`:on_demand` default, `:background`), `share`, `timeout`.
  `{:ok, data, rate}` with `rate` = `%{limit, remaining, reset_at}`, or `{:error, %Ket.Error{}}`.
  """
  @spec run(conn(), atom(), map(), keyword()) :: {:ok, map(), map()} | {:error, Error.t()}
  def run(conn, name, vars \\ %{}, opts \\ []) do
    q = Queries.get(name)
    request(conn, q.name, GQL.text(q), vars, opts)
  end

  @doc "Sends a raw document Ket built itself (the schema fingerprint introspection); same answer as `run/4`."
  @spec request(conn(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map(), map()} | {:error, Error.t()}
  def request(%{token: token} = conn, op_name, text, vars, opts \\ []) when is_binary(token) do
    key = Budget.key(token)
    started = System.monotonic_time(:millisecond)

    result =
      with :ok <- admit(key, Keyword.get(opts, :class, :on_demand), opts, 0),
           {:ok, resp} <- post(conn, op_name, text, vars, opts) do
        Budget.observe(key, resp.headers, status: resp.status)
        answer(resp, key)
      end

    :telemetry.execute(
      [:ket, :railway, :request],
      %{duration_ms: System.monotonic_time(:millisecond) - started},
      %{op: op_name, ok: match?({:ok, _, _}, result)}
    )

    mask(result, token)
  end

  defp admit(key, class, opts, waited) do
    case Budget.acquire(key, class, Keyword.take(opts, [:share])) do
      :ok ->
        :ok

      {:wait, ms} when waited + ms <= @max_wait ->
        Process.sleep(ms)
        admit(key, class, opts, waited + ms)

      {:wait, _ms} ->
        {:error,
         Error.new(:rate_limited, "Railway API: per-second limit", %{
           reason: "per_second",
           retry_after: 1
         })}

      {:error, {:paused, s}} ->
        {:error,
         Error.new(:rate_limited, "Railway API rate limit: paused", %{
           reason: "paused",
           retry_after: s
         })}

      {:error, :budget} ->
        {:error,
         Error.new(
           :rate_limited,
           "Railway API: the background share of the hourly limit is used",
           %{
             reason: "budget"
           }
         )}
    end
  end

  defp post(conn, op_name, text, vars, opts) do
    headers = [
      {"content-type", "application/json"},
      {"accept", "application/json"},
      {"user-agent", "ket"},
      auth(conn)
    ]

    body = Jason.encode!(%{query: text, variables: vars, operationName: op_name})

    egress = [
      timeout: Keyword.get(opts, :timeout, @timeout),
      max_body: @max_body,
      overflow: :error,
      allow_hosts: Application.get_env(:ket, Ket.Railway, [])[:allow_hosts] || []
    ]

    case Ket.Egress.request("POST", url(), headers, body, egress) do
      {:ok, resp} ->
        {:ok, resp}

      {:error, reason} ->
        Logger.warning("Railway API #{op_name}: #{inspect(reason)}")

        {:error,
         Error.new(:upstream_error, "Railway API unreachable: #{describe(reason)}", %{
           reason: "transport"
         })}
    end
  end

  defp auth(%{kind: "project", token: t}), do: {"project-access-token", t}
  defp auth(%{token: t}), do: {"authorization", "Bearer " <> t}

  defp describe({:blocked, r}), do: "blocked address (#{r})"
  defp describe(r) when is_atom(r), do: Atom.to_string(r)
  defp describe(_r), do: "transport error"

  defp answer(%{status: 429} = resp, key) do
    retry = Budget.state(key).paused_until

    {:error,
     Error.new(:rate_limited, "Railway API rate limit reached", %{
       reason: "rate_limited",
       retry_after: max(1, div(retry - System.system_time(:millisecond) + 999, 1000)),
       status: resp.status
     })}
  end

  defp answer(%{status: s}, _key) when s in 300..399,
    do:
      {:error,
       Error.new(:upstream_error, "Railway API answered a redirect; not followed", %{
         reason: "redirect"
       })}

  defp answer(%{status: s}, _key) when s in [401, 403], do: not_authorized()

  defp answer(%{status: status, body: body}, key) do
    case Jason.decode(body) do
      {:ok, %{"errors" => [_ | _] = errors}} ->
        errors(errors)

      {:ok, %{"data" => data}} when is_map(data) and status in 200..299 ->
        {:ok, data, rate(key)}

      _ ->
        {:error,
         Error.new(:upstream_error, "Railway API answered HTTP #{status}", %{
           reason: "http",
           status: status
         })}
    end
  end

  defp errors(errors) do
    messages = Enum.map(errors, &to_string(&1["message"]))

    if Enum.any?(messages, &(&1 =~ ~r/not authori[sz]ed/i)),
      do: not_authorized(),
      else:
        {:error,
         Error.new(
           :upstream_error,
           "Railway API: " <> String.slice(Enum.join(messages, "; "), 0, 300),
           %{
             reason: "graphql"
           }
         )}
  end

  defp not_authorized,
    do:
      {:error, Error.new(:forbidden, "Railway API: Not Authorized", %{reason: "not_authorized"})}

  defp rate(key) do
    s = Budget.state(key)
    %{limit: s.limit, remaining: s.remaining, reset_at: s.reset_at}
  end

  defp mask({:error, %Error{message: m} = e}, token) when byte_size(token) >= 6,
    do: {:error, %{e | message: String.replace(m, token, "[token]")}}

  defp mask(result, _token), do: result
end
