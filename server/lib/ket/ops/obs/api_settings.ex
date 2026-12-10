defmodule Ket.Ops.Obs.ApiSettings do
  @moduledoc false
  # the query API settings shared by `obs_api.settings_get` and `obs_api.settings_update` (21 §5.3.1)

  require OpenApiSpex
  alias Ket.Obs.Settings, as: Stored
  alias OpenApiSpex.Schema

  @doc false
  # sobelow_skip ["DOS.StringToAtom"]
  # the fixed setting keys of Ket.Obs.Settings, at compile time (the input schema), never request data
  def schemas do
    switches =
      Map.new(Stored.apis(), fn k ->
        {String.to_atom(k), %Schema{type: :boolean, description: "the #{k} API is on"}}
      end)

    Map.merge(
      switches,
      Map.new(Stored.limits(), fn {k, d, lo, hi} ->
        {String.to_atom(k),
         %Schema{type: :integer, minimum: lo, maximum: hi, description: "default #{d}"}}
      end)
    )
  end

  OpenApiSpex.schema(%{
    title: "ObsApiSettings",
    type: :object,
    properties:
      Map.merge(
        %{
          env_id: %Schema{type: :string},
          base_path: %Schema{
            type: :string,
            description:
              "the APIs' base path: /obs/v1/e/<env_id>/{tempo,jaeger,loki,es,prometheus,metrics}"
          }
        },
        Map.new(Stored.keys(), fn k ->
          type = if k in Stored.apis(), do: :boolean, else: :integer
          {String.to_atom(k), %Schema{type: type}}
        end)
      )
  })

  @doc false
  def example(env_id, overrides \\ %{}) do
    Stored.defaults()
    |> Map.merge(overrides)
    |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
    |> Map.merge(%{env_id: env_id, base_path: "/obs/v1/e/#{env_id}"})
  end

  @doc false
  def view(env), do: example(env.id, Stored.of(env))
end

defmodule Ket.Ops.Obs.ApiSettingsGet do
  @moduledoc "Op `obs_api.settings_get` (21 §5.3.1): an environment's query API switches and limits."

  alias Ket.Ops.Obs.ApiSettings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsApiSettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "obs_api.settings_get",
    summary: "Read an environment's observability query API settings",
    description: """
    Reads the switches and limits of the read-only query APIs that Grafana, Jaeger UI, Prometheus and other tools
    use to read this environment's traces, logs, events and metrics: tempo, jaeger, loki, elasticsearch,
    prometheus and metrics (the product metrics scrape; on by default), max_range_days of a trace or log query (30),
    max_metrics_range_days of a metrics query (400), max_traces per search (5000), max_lines per log query (5000),
    max_series (500) and max_points per series (11000) of a metrics query, timeout_s per statement (30), concurrency
    (4 queries in flight per key), rate_per_minute per key (60) and product_series, the cap on the series of the
    enabled product metrics (20000). base_path is where the APIs answer for this environment.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: ApiSettings,
    http: {:get, "/api/v1/environments/:env_id/obs/api_settings"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: ApiSettings.example("env_01h455vb4pex5vsknk084sn02q"),
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, ApiSettings.view(opts[:target].env)}
end

defmodule Ket.Ops.Obs.ApiSettingsUpdate do
  @moduledoc "Op `obs_api.settings_update` (21 §5.3.1): change an environment's query API switches and limits."

  alias Ket.Obs.Settings, as: Stored
  alias Ket.Ops.Obs.ApiSettings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Obs.ApiSettings

    OpenApiSpex.schema(%{
      title: "ObsApiSettingsUpdateInput",
      type: :object,
      properties:
        Map.merge(
          %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
          ApiSettings.schemas()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "obs_api.settings_update",
    summary: "Change an environment's observability query API settings",
    description: """
    Changes the read-only query APIs of this environment; omitted fields are kept. tempo / jaeger / loki /
    elasticsearch / prometheus / metrics: false answers 403 on that API. product_series (1..200000) caps the series
    of enabled product metrics. Limits: max_range_days of trace and log queries (1..400), max_metrics_range_days of
    metrics queries and remote read (1..3650), max_traces per search (1..5000), max_lines per log query (1..5000),
    max_series (1..10000) and max_points per series (100..11000) of a metrics query, timeout_s per statement
    (1..300), concurrency per key (1..64) and rate_per_minute per key (1..6000; past it the API answers 429 with
    Retry-After). Applies to the next request.
    """,
    permission: "analytics:write",
    scope: :environment,
    input: Input,
    output: ApiSettings,
    http: {:patch, "/api/v1/environments/:env_id/obs/api_settings"},
    risk: :write,
    toolset: :events,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", jaeger: false, rate_per_minute: 120},
        output:
          ApiSettings.example("env_01h455vb4pex5vsknk084sn02q", %{
            "jaeger" => false,
            "rate_per_minute" => 120
          }),
        note: "turn the Jaeger API off and allow more queries"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    params = Ket.Op.params(input)
    stored = (env.settings || %{})["obs_api"] || %{}
    old = Stored.effective(stored)

    given =
      for k <- Stored.keys(), Map.has_key?(params, String.to_existing_atom(k)), into: %{} do
        {k, Map.fetch!(params, String.to_existing_atom(k))}
      end

    new = Stored.effective(Map.merge(stored, given))

    with {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "obs_api", new)
           }) do
      {:ok, ApiSettings.view(env), %{obs_api: [old, new]}}
    end
  end
end
